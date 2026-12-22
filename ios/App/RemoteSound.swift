import AVFoundation

/// Where the Mac's sound plays during live control.
enum SoundMode: String, CaseIterable, Identifiable {
    case phone, both, mac

    var id: Self { self }
    var title: String {
        switch self {
        case .phone: "This device only"
        case .both: "This device and the Mac"
        case .mac: "The Mac only"
        }
    }
}

/// Plays the Mac's sound: Opus packets in, with a short buffer to ride out network jitter.
/// `play` and `stop` are called on the connection's queue.
final class RemoteSound: @unchecked Sendable {
    private static let packetFrames = 960  // 20 ms at 48 kHz

    private let buffer = SoundBuffer()
    private let pcm = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private let opus: AVAudioFormat
    private let decoder: AVAudioConverter
    private var engine: AVAudioEngine?
    private var observers: [NSObjectProtocol] = []
    private let queue: DispatchQueue
    private var retryAt = Date.distantPast

    init?(queue: DispatchQueue) {
        var description = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.packetFrames), mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard let opus = AVAudioFormat(streamDescription: &description),
              let decoder = AVAudioConverter(from: opus, to: pcm) else { return nil }
        self.opus = opus
        self.decoder = decoder
        self.queue = queue
    }

    /// Every packet has to come through here, even when it isn't heard: each one builds on the last,
    /// and a decoder that missed some makes a loud pop.
    func play(_ packet: Data, audible: Bool) {
        guard !packet.isEmpty else { return }
        // Started by the first sound, so a silent Mac never touches the phone's audio.
        if audible, engine?.isRunning != true { start() }
        var pending: AVAudioCompressedBuffer? = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.withUnsafeBytes { pending!.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
        pending!.byteLength = UInt32(packet.count)
        pending!.packetCount = 1
        pending!.packetDescriptions![0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        guard let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(Self.packetFrames * 2)) else { return }
        decoder.convert(to: output, error: nil) { _, status in
            defer { pending = nil }
            status.pointee = pending == nil ? .noDataNow : .haveData
            return pending
        }
        if audible, engine != nil, output.frameLength > 0, let channels = output.floatChannelData {
            buffer.write(channels[0], channels[1], count: Int(output.frameLength))
        }
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        buffer.clear()
        guard let engine else { return }
        engine.stop()
        self.engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func start() {
        guard Date() >= retryAt else { return }  // not possible during a phone call, for one
        retryAt = Date().addingTimeInterval(1)
        stop()
        let session = AVAudioSession.sharedInstance()
        // Plays with the silent switch on, and next to the phone's own music instead of stopping it.
        try? session.setCategory(.playback, options: .mixWithOthers)
        try? session.setPreferredIOBufferDuration(0.01)
        do {
            try session.setActive(true)
            let engine = AVAudioEngine()
            let source = AVAudioSourceNode(format: pcm) { [buffer] _, _, frames, list in
                buffer.read(into: UnsafeMutableAudioBufferListPointer(list), count: Int(frames))
                return noErr
            }
            engine.attach(source)
            engine.connect(source, to: engine.mainMixerNode, format: pcm)
            try engine.start()
            self.engine = engine
        } catch { return }
        // Headphones connecting or a call ending: the next packet starts it again.
        for name in [Notification.Name.AVAudioEngineConfigurationChange, AVAudioSession.interruptionNotification,
                     AVAudioSession.mediaServicesWereResetNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    self.engine?.stop()
                    self.retryAt = .distantPast
                }
            })
        }
    }
}

/// Decoded sound waiting to be played. Grows a little after each dropout and skips ahead when it falls behind.
private final class SoundBuffer: @unchecked Sendable {
    private static let capacity = 48000
    private let lock = NSLock()
    private var left = [Float](repeating: 0, count: capacity)
    private var right = [Float](repeating: 0, count: capacity)
    private var start = 0
    private var count = 0
    private var playing = false
    private var target = 48 * 60  // 60 ms

    func write(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, count frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        for index in 0..<min(frames, Self.capacity) {
            let at = (start + count) % Self.capacity
            left[at] = l[index]
            right[at] = r[index]
            if count < Self.capacity { count += 1 } else { start = (start + 1) % Self.capacity }
        }
        // More than 150 ms over: the network stalled and caught up. Stay close to the picture.
        if count > target + 48 * 150 {
            let skipped = count - target
            start = (start + skipped) % Self.capacity
            count = target
        }
    }

    func read(into list: UnsafeMutableAudioBufferListPointer, count frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        if !playing, count >= target { playing = true }
        let available = playing ? min(frames, count) : 0
        for (channel, part) in list.enumerated() {
            guard let output = part.mData?.assumingMemoryBound(to: Float.self) else { continue }
            for index in 0..<frames {
                let at = (start + index) % Self.capacity
                output[index] = index < available ? (channel == 0 ? left[at] : right[at]) : 0
            }
        }
        start = (start + available) % Self.capacity
        count -= available
        if playing, available < frames {
            playing = false
            target = min(target + 48 * 20, 48 * 240)
        }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        count = 0
        playing = false
    }
}
