import AVFoundation
import Foundation
import Network

/// The live-control connection: H.265/H.264 video in, input out, over one TCP connection.
/// The message format is documented on `RemoteSession` in the Mac agent.
final class RemoteLink: @unchecked Sendable {
    enum Event {
        case connected
        case format(CGSize, hasSound: Bool)
        case firstFrame
        case pointer(CGPoint)
        case displayAsleep(Bool)
        case notice(type: String, message: String)
        /// The Mac answered, but not with a live session. 404 means an agent from before live sessions.
        case refused(code: Int, message: String)
        case closed(String?)
    }

    private let connection: NWConnection
    private let request: Data
    private let renderer: AVSampleBufferVideoRenderer
    private let onEvent: (Event) -> Void
    private let queue = DispatchQueue(label: "macremote.link", qos: .userInteractive)

    // Used on `queue` only.
    private var buffer = Data()
    private var upgraded = false
    private var finished = false
    private var format: CMVideoFormatDescription?
    private var needsKeyframe = true
    private var shownFirstFrame = false
    private var lastHeard = Date()
    private var timer: DispatchSourceTimer?
    private lazy var sound = RemoteSound(queue: queue)
    private var playsSound = true

    init?(request: URLRequest, renderer: AVSampleBufferVideoRenderer, onEvent: @escaping (Event) -> Void) {
        guard let url = request.url, let host = url.host(), let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? 80)) else { return nil }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: NWParameters(tls: nil, tcp: tcp))
        let target = url.path + (url.query.map { "?" + $0 } ?? "")
        self.request = Data(("GET \(target) HTTP/1.1\r\nHost: \(host)\r\nConnection: Upgrade\r\nUpgrade: macremote\r\n"
            + "Authorization: \(request.value(forHTTPHeaderField: "Authorization") ?? "")\r\n\r\n").utf8)
        self.renderer = renderer
        self.onEvent = onEvent
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.lastHeard = Date()
                self.connection.send(content: self.request, completion: .contentProcessed { _ in })
                self.receive()
            case .failed, .waiting:
                self.finish(.closed("Can't reach Mac. Is Tailscale on and the Mac awake?"))
            default:
                break
            }
        }
        connection.start(queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 3, repeating: 3)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        queue.async { self.timer = timer }
    }

    func stop() {
        queue.async { self.finish(nil) }
    }

    func send(_ input: [String: Any]) {
        guard let payload = try? JSONSerialization.data(withJSONObject: input) else { return }
        queue.async { self.write(10, payload) }
    }

    func setSound(_ mode: SoundMode) {
        queue.async {
            self.playsSound = mode != .mac
            if !self.playsSound { self.sound?.stop() }
            self.write(14, Data(mode.rawValue.utf8))
        }
    }

    // MARK: Connection

    private func finish(_ event: Event?) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        timer = nil
        connection.cancel()
        sound?.stop()
        if let event { onEvent(event) }
    }

    private func tick() {
        guard upgraded else {
            if Date().timeIntervalSince(lastHeard) > 10 { finish(.closed("The Mac didn't answer.")) }
            return
        }
        // A still screen sends no video, but the Mac answers every ping.
        if Date().timeIntervalSince(lastHeard) > 10 { return finish(.closed("The connection to the Mac was lost.")) }
        write(12)
    }

    private func write(_ type: UInt8, _ payload: Data = Data()) {
        guard upgraded, !finished else { return }
        var message = Data([type])
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { message.append(contentsOf: $0) }
        message.append(payload)
        connection.send(content: message, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.finish(.closed("The connection to the Mac was lost.")) }
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { [weak self] data, _, done, error in
            guard let self, !self.finished else { return }
            if let data {
                self.buffer.append(data)
                self.lastHeard = Date()
            }
            if !self.upgraded { self.readHead(isComplete: done || error != nil) }
            if self.upgraded { self.readMessages() }
            guard !self.finished else { return }
            guard !done, error == nil else { return self.finish(.closed("The connection to the Mac was lost.")) }
            self.receive()
        }
    }

    private func readHead(isComplete: Bool) {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return }
        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        let code = head.split(separator: " ", maxSplits: 2).dropFirst().first.flatMap { Int($0) } ?? 0
        if code == 101 {
            buffer = Data(buffer[end.upperBound...])
            upgraded = true
            onEvent(.connected)
        } else if isComplete {
            let body = (try? JSONSerialization.jsonObject(with: buffer[end.upperBound...])) as? [String: Any]
            finish(.refused(code: code, message: body?["error"] as? String ?? "The Mac refused the connection (\(code))."))
        }
    }

    private func readMessages() {
        var offset = buffer.startIndex
        while buffer.endIndex - offset >= 5, !finished {
            let length = Int(buffer.bigEndianUInt32(at: offset + 1))
            guard length < 32_000_000 else { return finish(.closed("The Mac sent something unexpected.")) }
            guard buffer.endIndex - offset >= 5 + length else { break }
            handle(buffer[offset], buffer[(offset + 5)..<(offset + 5 + length)])
            offset += 5 + length
        }
        buffer = Data(buffer[offset...])
    }

    private func handle(_ type: UInt8, _ payload: Data) {
        let start = payload.startIndex
        switch type {
        case 1:
            readFormat(payload)
        case 2 where payload.count > 5:
            write(13, Data(payload[(start + 1)..<(start + 5)]))
            show(units: payload[(start + 5)...], isKeyframe: payload[start] & 1 == 1)
        case 3:
            let json = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
            onEvent(.notice(type: json?["type"] as? String ?? "", message: json?["message"] as? String ?? ""))
        case 4 where payload.count == 4:
            let both = payload.bigEndianUInt32(at: start)
            onEvent(.pointer(CGPoint(x: Double(both >> 16) / 65535, y: Double(both & 0xffff) / 65535)))
        case 5:
            sound?.play(payload, audible: playsSound)
        case 6:
            let json = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
            onEvent(.displayAsleep(json?["asleep"] as? Bool == true))
        default:
            break
        }
    }

    // MARK: Video

    private func readFormat(_ payload: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let codec = json["codec"] as? String,
              let sets = (json["params"] as? [String])?.compactMap({ Data(base64Encoded: $0) }), !sets.isEmpty
        else { return }
        // The pointers only need to live through the call below.
        let copies = sets.map { set -> UnsafeMutableBufferPointer<UInt8> in
            let copy = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: set.count)
            _ = copy.initialize(from: set)
            return copy
        }
        defer { copies.forEach { $0.deallocate() } }
        let pointers = copies.map { UnsafePointer($0.baseAddress!) }
        let sizes = copies.map(\.count)
        var description: CMFormatDescription?
        if codec == "hevc" {
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
        } else {
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        }
        guard let description else { return }
        format = description
        let size = CMVideoFormatDescriptionGetDimensions(description)
        onEvent(.format(CGSize(width: Int(size.width), height: Int(size.height)), hasSound: json["sound"] as? Bool == true))
    }

    private func show(units: Data, isKeyframe: Bool) {
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            needsKeyframe = true
        }
        if needsKeyframe, !isKeyframe { return write(11) }
        guard let format, let sample = makeSample(units, format: format, isKeyframe: isKeyframe) else { return }
        needsKeyframe = false
        renderer.enqueue(sample)
        if !shownFirstFrame {
            shownFirstFrame = true
            onEvent(.firstFrame)
        }
    }

    private func makeSample(_ units: Data, format: CMFormatDescription, isKeyframe: Bool) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: units.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: units.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              units.withUnsafeBytes({
                  CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: units.count)
              }) == noErr
        else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var size = units.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample
        else { return nil }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(list) > 0 {
            let attachments = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            func set(_ key: CFString, _ value: CFBoolean) {
                CFDictionarySetValue(attachments, Unmanaged.passUnretained(key).toOpaque(), Unmanaged.passUnretained(value).toOpaque())
            }
            set(kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue)
            if !isKeyframe { set(kCMSampleAttachmentKey_NotSync, kCFBooleanTrue) }
        }
        return sample
    }
}

private extension Data {
    func bigEndianUInt32(at index: Index) -> UInt32 {
        self[index..<(index + 4)].reduce(0) { $0 << 8 | UInt32($1) }
    }
}
