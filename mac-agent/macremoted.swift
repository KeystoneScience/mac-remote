// macremoted — authenticated control API for this Mac, reachable only from the owner's iPhone.
//
// Listens on 127.0.0.1 and on this Mac's Tailscale IP (from config.json), and drops any
// connection whose source IP isn't in config.json's allowedPeers (the iPhone's Tailscale IP).
// A pf anchor (firewall.sh) also blocks all other inbound tailnet traffic to this Mac.
// Every request except GET /health must carry `Authorization: Bearer <token>`,
// where the token lives in ~/Library/Application Support/MacRemote/token.
//
//   GET  /health                 "ok" (no auth, no data)
//   GET  /status                 JSON status (battery, volume, idle, front app, Wi-Fi, disk, permissions…)
//   POST /lock                   lock the screen
//   POST /volume/up|down         ±1/16 volume (unmutes)
//   POST /volume/set?level=N     set volume 0-100
//   POST /mute                   toggle mute
//   POST /brightness/up|down     ±1/16 built-in display brightness
//   POST /brightness/set?level=N set built-in display brightness 0-100
//   POST /brightness/watch {"on","attachPhoto","lockOnChange","level","restore"}  ("level" sets brightness first; 0 also blacks out external monitors; "restore" with on=false brings the screen back)  alert the phone if someone at the Mac changes brightness
//   POST /alerts/battery?on=1|0  low-battery / finished-charging alerts to the phone
//   POST /alerts/test            send a test alert to the phone
//   GET  /nowplaying             {"title","artist","album","app","playing","duration","elapsed","artwork"(base64)}
//   POST /power/sleep|restart|shutdown   (restart/shutdown let apps ask to save first)
//   POST /push/register {"token"} the phone's APNs device token (the app sends it on launch)
//   GET  /alerts/photo?id=       JPEG of a brightness alert (kept on this Mac, last 100 alerts / 30 days)
//   GET  /alerts/history         {"events": [...]} brightness alerts, newest first
//   POST /alerts/clear {"id"?}   delete one alert (with its photo), or all of them
//   Phone alerts go straight to the app via APNs (apns.json + apns.p8 in the support folder).
//   POST /media/playpause|next|previous   media keys (needs Accessibility)
//   POST /keepawake[?on=1|0]     prevent idle sleep (toggle without ?on)
//   POST /display/off            turn the display off now
//   POST /display/on             wake the display without unlocking the Mac
//   POST /sound                  play an alert sound 3x (find my Mac)
//   POST /say        {"text"}    speak text aloud
//   GET  /capabilities            authenticated feature and limitation metadata
//   GET  /clipboard              {"text","revision","changed"}
//   POST /clipboard  {"text"}    set the clipboard
//   POST /open       {"url"}     open an http(s) URL in the default browser
//   GET  /shortcuts              {"shortcuts": [names]}
//   POST /shortcuts/run {"name"} run a macOS Shortcut
//   GET  /screenshot             JPEG of the main display (needs Screen Recording)
//   GET  /camera/stream          JPEG stream (--frame / Content-Length parts) of the built-in camera
//   GET  /remote/session?maxWidth=&sound= live control: upgrades to one two-way stream (H.265 video and sound out, input in; see RemoteSession)
//   GET  /remote/stream           JPEG stream of the main display (needs Screen Recording)
//   POST /remote/input            mouse, scroll, keyboard, or text input (needs Accessibility)
//   POST /permissions/request    trigger the macOS permission prompts on the Mac
// Actions return the JSON status unless noted.

import AppKit
import AVFoundation
import CoreAudio
import CoreImage
import CoreLocation
import CoreWLAN
import CryptoKit
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import Network
import ScreenCaptureKit
import VideoToolbox

let listenPort: UInt16 = ProcessInfo.processInfo.environment["MACREMOTE_PORT"].flatMap(UInt16.init) ?? 47821
/// The name macOS shows for this app in System Settings.
let agentName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "macremoted"
let volumeStep = 100.0 / 16.0
let maxBodyBytes = 1_000_000

func log(_ message: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    FileHandle.standardError.write(Data(line.utf8))
}

struct AgentError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Token & config

/// MACREMOTE_SUPPORT_DIR and MACREMOTE_PORT let a test copy run beside the real one.
let supportDir = ProcessInfo.processInfo.environment["MACREMOTE_SUPPORT_DIR"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MacRemote")

func loadToken() -> String {
    let url = supportDir.appendingPathComponent("token")
    guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
        log("FATAL: token file missing at \(url.path)")
        exit(1)
    }
    let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard token.count >= 32 else {
        log("FATAL: token too short")
        exit(1)
    }
    return token
}

struct AgentConfig: Decodable {
    var bindAddresses: [String]
    var allowedPeers: [String]
}

func loadConfig() -> AgentConfig {
    let url = supportDir.appendingPathComponent("config.json")
    guard let data = try? Data(contentsOf: url),
          let config = try? JSONDecoder().decode(AgentConfig.self, from: data)
    else {
        log("no/invalid config.json; loopback only")
        return AgentConfig(bindAddresses: ["127.0.0.1"], allowedPeers: ["127.0.0.1"])
    }
    return config
}

func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    guard x.count == y.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<x.count { diff |= x[i] ^ y[i] }
    return diff == 0
}

// MARK: - Power, volume, lock

func batteryInfo() -> [String: Any]? {
    guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
    else { return nil }

    let providing = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?
    for source in list {
        guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
              (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType
        else { continue }

        let current = desc[kIOPSCurrentCapacityKey] as? Int ?? 0
        let maximum = max(desc[kIOPSMaxCapacityKey] as? Int ?? 100, 1)
        let charging = desc[kIOPSIsChargingKey] as? Bool ?? false
        let charged = desc["Is Charged"] as? Bool ?? false
        let onAC = (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            || providing == kIOPSACPowerValue
        let minutesKey = charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey
        let minutes = desc[minutesKey] as? Int ?? -1

        var info: [String: Any] = [
            "percent": Int((Double(current) / Double(maximum) * 100).rounded()),
            "charging": charging,
            "charged": charged,
            "onAC": onAC,
        ]
        if minutes > 0, !(onAC && !charging) { info["minutesRemaining"] = minutes }
        return info
    }
    return nil
}

func isScreenLocked() -> Bool {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    if let b = dict["CGSSessionScreenIsLocked"] as? Bool { return b }
    return (dict["CGSSessionScreenIsLocked"] as? Int) == 1
}

@discardableResult
func appleScript(_ source: String) -> String? {
    var error: NSDictionary?
    let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
    if let error { log("AppleScript error: \(error)") }
    return result?.stringValue
}

func volumeState() -> (volume: Int?, muted: Bool) {
    let raw = appleScript("""
        set s to get volume settings
        return ((output volume of s) as text) & "," & ((output muted of s) as text)
        """) ?? ""
    let parts = raw.split(separator: ",").map(String.init)
    let volume = parts.first.flatMap { Int($0) }
    let muted = parts.count > 1 && parts[1] == "true"
    return (volume, muted)
}

func setVolume(_ level: Double) {
    let clamped = Int(min(max(level, 0), 100).rounded())
    appleScript("set volume output volume \(clamped) without output muted")
}

func toggleMute() {
    let state = volumeState()
    appleScript("set volume \(state.muted ? "without" : "with") output muted")
}

typealias LockFunction = @convention(c) () -> Int32

func resolveLockFunction() -> LockFunction? {
    let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
    guard let handle = dlopen(path, RTLD_LAZY),
          let symbol = dlsym(handle, "SACLockScreenImmediate")
    else { return nil }
    return unsafeBitCast(symbol, to: LockFunction.self)
}

func lockScreen() -> Bool {
    guard let lock = resolveLockFunction() else {
        log("lock: SACLockScreenImmediate unavailable")
        return false
    }
    _ = lock()
    return true
}

func wakeDisplay(completion: @escaping (Bool) -> Void) {
    runProcess("/usr/bin/caffeinate", ["-u", "-t", "2"], timeout: 5) { code, _ in
        completion(code == 0)
    }
}

var keepAwakeAssertion: IOPMAssertionID?

func setKeepAwake(_ on: Bool) {
    if on, keepAwakeAssertion == nil {
        var id = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Mac Remote: keep awake" as CFString, &id)
        if result == kIOReturnSuccess { keepAwakeAssertion = id }
    } else if !on, let id = keepAwakeAssertion {
        IOPMAssertionRelease(id)
        keepAwakeAssertion = nil
    }
}

// MARK: - Display brightness (built-in display, via private DisplayServices)

typealias BrightnessGetter = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
typealias BrightnessSetter = @convention(c) (CGDirectDisplayID, Float) -> Int32

let displayServices = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
let brightnessGetter = displayServices.flatMap { dlsym($0, "DisplayServicesGetBrightness") }
    .map { unsafeBitCast($0, to: BrightnessGetter.self) }
let brightnessSetter = displayServices.flatMap { dlsym($0, "DisplayServicesSetBrightness") }
    .map { unsafeBitCast($0, to: BrightnessSetter.self) }

/// The built-in panel, if it's online (lid open).
func builtInDisplay() -> CGDirectDisplayID? {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetOnlineDisplayList(16, &ids, &count)
    return ids.prefix(Int(count)).first(where: { CGDisplayIsBuiltin($0) != 0 })
}

/// The built-in panel if it's online (lid open), else the main display.
func brightnessDisplay() -> CGDirectDisplayID {
    builtInDisplay() ?? CGMainDisplayID()
}

/// Built-in panel brightness only; nil when the lid is closed (or, with requireAwake, the panel is asleep).
func builtInBrightness(requireAwake: Bool = true) -> Int? {
    guard let get = brightnessGetter, let display = builtInDisplay() else { return nil }
    if requireAwake, CGDisplayIsAsleep(display) != 0 { return nil }
    var value: Float = -1
    guard get(display, &value) == 0, value >= 0, value <= 1 else { return nil }
    return Int((value * 100).rounded())
}

/// Brightness 0-100, or nil when the display doesn't support it (most external monitors).
func brightness() -> Int? {
    guard let get = brightnessGetter else { return nil }
    var value: Float = -1
    guard get(brightnessDisplay(), &value) == 0, value >= 0, value <= 1 else { return nil }
    return Int((value * 100).rounded())
}

func setBrightness(_ level: Double) -> Bool {
    guard let set = brightnessSetter, brightness() != nil else { return false }
    let clamped = Float(min(max(level, 0), 100) / 100)
    return set(brightnessDisplay(), clamped) == 0
}

// MARK: - Activity, network, disk

func idleSeconds() -> Int? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    guard let value = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? NSNumber
    else { return nil }
    return Int(value.uint64Value / 1_000_000_000)
}

func wifiName() -> String? {
    guard let interface = CWWiFiClient.shared().interface(), interface.powerOn() else { return nil }
    if let ssid = interface.ssid(), !ssid.isEmpty { return ssid }
    return interface.serviceActive() ? "Wi-Fi" : nil  // name hidden without Location permission
}

func diskSpace() -> (free: Int64, total: Int64)? {
    let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
    guard let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
          let free = values.volumeAvailableCapacityForImportantUsage,
          let total = values.volumeTotalCapacity
    else { return nil }
    return (free, Int64(total))
}

// MARK: - Permissions

final class LocationAuthorizer: NSObject, CLLocationManagerDelegate {
    let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
    }

    var state: String {
        switch manager.authorizationStatus {
        case .notDetermined: return "notDetermined"
        case .denied, .restricted: return "denied"
        default: return "granted"
        }
    }

    func request() {
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
    }
}

let location = LocationAuthorizer()

func permissions() -> [String: Any] {
    let camera: String
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized: camera = "granted"
    case .notDetermined: camera = "notDetermined"
    default: camera = "denied"
    }
    return [
        "camera": camera,
        "screen": CGPreflightScreenCaptureAccess(),
        "accessibility": CGPreflightPostEventAccess(),
        "location": location.state,
    ]
}

func requestPermissions() {
    if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
        AVCaptureDevice.requestAccess(for: .video) { granted in log("camera permission: \(granted)") }
    }
    if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
    if !CGPreflightPostEventAccess() { _ = CGRequestPostEventAccess() }
    location.request()
}

// MARK: - Media keys

enum MediaKey: Int32 {
    case playPause = 16  // NX_KEYTYPE_PLAY
    case next = 17       // NX_KEYTYPE_NEXT
    case previous = 18   // NX_KEYTYPE_PREVIOUS
}

func press(_ key: MediaKey) -> Bool {
    guard CGPreflightPostEventAccess() else { return false }
    for down in [true, false] {
        let state: Int32 = down ? 0xa : 0xb
        let event = NSEvent.otherEvent(
            with: .systemDefined, location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state) << 8),
            timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
            data1: Int((key.rawValue << 16) | (state << 8)), data2: -1)
        event?.cgEvent?.post(tap: .cghidEventTap)
    }
    return true
}

// MARK: - Processes, sounds

func runProcess(_ path: String, _ arguments: [String], timeout: TimeInterval = 20,
                completion: @escaping (Int32?, String) -> Void) {
    DispatchQueue.global().async {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            DispatchQueue.main.async { completion(nil, error.localizedDescription) }
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
            if process.isRunning { process.terminate() }
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let code: Int32? = process.terminationReason == .exit ? process.terminationStatus : nil
        DispatchQueue.main.async { completion(code, output) }
    }
}

func playFindSound(times: Int = 3) {
    let candidates = ["Glass", "Ping", "Hero", "Funk"].map { "/System/Library/Sounds/\($0).aiff" }
    guard times > 0, let file = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else { return }
    runProcess("/usr/bin/afplay", [file]) { _, _ in playFindSound(times: times - 1) }
}

// MARK: - Screenshot

func captureScreenshot() async throws -> Data {
    guard CGPreflightScreenCaptureAccess() else {
        throw AgentError("Screen Recording is off for \(agentName). On the Mac: System Settings → Privacy & Security → Screen & System Audio Recording.")
    }
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    let mainID = CGMainDisplayID()
    guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
        throw AgentError("No display found.")
    }
    let filter = SCContentFilter(display: display, excludingWindows: [])
    let config = SCStreamConfiguration()
    let pixelWidth = Double(display.width) * Double(filter.pointPixelScale)
    let width = min(pixelWidth, 2000)
    config.width = Int(width)
    config.height = Int(width * Double(display.height) / Double(display.width))
    config.showsCursor = true
    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    guard let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7]) else {
        throw AgentError("Couldn't encode screenshot.")
    }
    return jpeg
}

// MARK: - Remote desktop stream

final class ScreenStream: NSObject, SCStreamOutput, SCStreamDelegate {
    private let queue = DispatchQueue(label: "macremote.screen", qos: .userInteractive)
    private let context = CIContext()
    private var stream: SCStream?
    private var display: SCDisplay?
    private var lastEncode = Date.distantPast
    private var lastFrameFingerprint: UInt64?
    private var subscribers: [UUID: (Data) -> Void] = [:]
    private var idleSince = Date()
    private var idleTimer: Timer?
    private var starting = false

    var isActive: Bool { stream != nil }

    func ensureRunning(_ completion: @escaping (String?) -> Void) {
        guard CGPreflightScreenCaptureAccess() else {
            return completion("Screen Recording is off for \(agentName). On the Mac: System Settings → Privacy & Security → Screen & System Audio Recording.")
        }
        if stream != nil {
            idleSince = Date()
            return completion(nil)
        }
        if starting {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.ensureRunning(completion) }
            return
        }
        starting = true
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let mainID = CGMainDisplayID()
                guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                    throw AgentError("No display found.")
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let scale = Double(filter.pointPixelScale)
                let width = min(Double(display.width) * scale, 1600)
                let configuration = SCStreamConfiguration()
                configuration.width = Int(width)
                configuration.height = Int(width * Double(display.height) / Double(display.width))
                configuration.minimumFrameInterval = CMTime(value: 1, timescale: 15)
                configuration.queueDepth = 3
                configuration.showsCursor = true
                configuration.capturesAudio = false
                let newStream = SCStream(filter: filter, configuration: configuration, delegate: self)
                try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                try await newStream.startCapture()
                self.stream = newStream
                self.display = display
                self.lastFrameFingerprint = nil
                self.idleSince = Date()
                self.starting = false
                log("remote screen on (\(display.width)x\(display.height))")
                DispatchQueue.main.async { completion(nil) }
            } catch {
                self.starting = false
                DispatchQueue.main.async { completion(error.localizedDescription) }
            }
        }
    }

    func subscribe(_ id: UUID, _ handler: @escaping (Data) -> Void) {
        subscribers[id] = handler
        idleSince = Date()
        if idleTimer == nil {
            idleTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.stopIfIdle() }
        }
    }

    func unsubscribe(_ id: UUID) {
        subscribers[id] = nil
        if subscribers.isEmpty { idleSince = Date() }
    }

    private func stopIfIdle() {
        guard subscribers.isEmpty, Date().timeIntervalSince(idleSince) > 3 else { return }
        idleTimer?.invalidate()
        idleTimer = nil
        guard let stream else { return }
        self.stream = nil
        self.display = nil
        self.lastFrameFingerprint = nil
        Task {
            try? await stream.stopCapture()
            log("remote screen off")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("remote screen stopped: \(error.localizedDescription)")
        DispatchQueue.main.async {
            if self.stream === stream {
                self.stream = nil
                self.display = nil
                self.lastFrameFingerprint = nil
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              Date().timeIntervalSince(lastEncode) >= 0.065,
              let pixels = sampleBuffer.imageBuffer else { return }
        lastEncode = Date()
        let fingerprint = frameFingerprint(pixels)
        guard fingerprint != lastFrameFingerprint else { return }
        lastFrameFingerprint = fingerprint
        let image = CIImage(cvPixelBuffer: pixels)
        guard let jpeg = context.jpegRepresentation(
            of: image,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.52])
        else { return }
        DispatchQueue.main.async {
            for handler in self.subscribers.values { handler(jpeg) }
        }
    }

    private func frameFingerprint(_ pixelBuffer: CVPixelBuffer) -> UInt64 {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        var hasher = Hasher()
        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        if planeCount == 0 {
            if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) {
                hasher.combine(bytes: UnsafeRawBufferPointer(
                    start: baseAddress,
                    count: CVPixelBufferGetDataSize(pixelBuffer)))
            }
        } else {
            for planeIndex in 0..<planeCount {
                guard let baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, planeIndex) else { continue }
                let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, planeIndex)
                let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, planeIndex)
                hasher.combine(bytes: UnsafeRawBufferPointer(
                    start: baseAddress,
                    count: bytesPerRow * height))
            }
        }
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }
}

let screenStream = ScreenStream()

// MARK: - Live control session (video out, input in, one connection)

/// `GET /remote/session` upgrades to a two-way binary stream so input doesn't need a request per event.
/// Every message is [type: UInt8][length: UInt32 BE][payload].
///   Mac → phone  1 format  JSON {"codec","width","height","params":[base64 parameter sets]}
///                2 video   [flags: UInt8, 1 = keyframe][sequence: UInt32 BE][length-prefixed NAL units]
///                3 notice  JSON {"type":"inputError"|"error"|"replaced","message"}
///                4 pointer [x: UInt16 BE][y: UInt16 BE], normalized to 0...65535
///                5 sound   one Opus packet: 48 kHz stereo, 20 ms. Nothing is sent while the Mac is silent.
///                6 display JSON {"asleep"}, first and whenever it changes. No video until the display is awake.
///   phone → Mac 10 input   JSON, same as POST /remote/input
///               11 keyframe request (empty)   12 ping (empty, answered with 12)   13 ack [sequence: UInt32 BE]
///               14 where sound plays: "phone", "both" or "mac" (UTF-8)
/// Phones that can play sound add `sound=` with one of those to the request.
final class RemoteSession: NSObject, SCStreamOutput, SCStreamDelegate {
    private static let maxBitrate = 30_000_000.0
    private static let minBitrate = 1_200_000.0

    private let connection: NWConnection
    private let maxWidth: Double
    private let onEnd: () -> Void
    /// Nil when the phone's app is from before sound.
    private let initialSound: SoundMode?
    private let queue = DispatchQueue(label: "macremote.session", qos: .userInteractive)

    // Everything below is touched on `queue` only, except `inbox` and `ended` (main).
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var codec = "hevc"
    private var displayID = CGMainDisplayID()
    private var displayBounds = CGRect.zero
    private var latestFrame: CVPixelBuffer?
    private var frameWaiting = false
    private var forceKeyframe = true
    private var lastTimestamp = CMTime.zero
    private var frameGeneration = 0
    private var sequence: UInt32 = 0
    private var unacked: [(sequence: UInt32, sent: Date)] = []
    private var baseLatency = 0.25
    private var bitrate = 12_000_000.0
    private var lastBitrateChange = Date()
    private var lastHeard = Date()
    private var lastPointer: (UInt16, UInt16)?
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var displayAsleep: Bool?
    private var soundMode = SoundMode.mac
    private var soundEncoder: SoundEncoder?
    private var silentBuffers = 0
    private var soundGain: Float = 1
    private var inbox = Data()
    private var ended = false

    init(connection: NWConnection, maxWidth: Double, sound: SoundMode?, onEnd: @escaping () -> Void) {
        self.connection = connection
        self.maxWidth = maxWidth
        initialSound = sound
        self.onEnd = onEnd
    }

    func start() {
        let head = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: macremote\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        receive()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        queue.async { self.timer = timer }
        if let initialSound { setSound(initialSound) }
        Task {
            do {
                let wasAsleep = await waitForDisplay()
                do { try await startCapture() } catch where wasAsleep {
                    try await Task.sleep(for: .seconds(2))  // a display that just woke can take a moment to appear
                    try await startCapture()
                }
            } catch {
                finish(notice: "error", message: error.localizedDescription)
            }
        }
    }

    /// Main thread. Safe to call more than once.
    func end() {
        guard !ended else { return }
        ended = true
        releaseHeldMouseButtons()
        outputSilencer.release(self)
        connection.cancel()
        queue.async {
            self.stopped = true
            self.timer?.cancel()
            self.timer = nil
            if let encoder = self.encoder { VTCompressionSessionInvalidate(encoder) }
            self.encoder = nil
            self.latestFrame = nil
            if let stream = self.stream { Task { try? await stream.stopCapture() } }
            self.stream = nil
        }
        log("live control ended")
        onEnd()
    }

    /// Tells the phone why, then ends.
    func finish(notice: String, message: String) {
        send(3, json: ["type": notice, "message": message]) { DispatchQueue.main.async { self.end() } }
    }

    // MARK: Messages

    private func send(_ type: UInt8, _ payload: Data, completion: (() -> Void)? = nil) {
        var message = Data(capacity: payload.count + 5)
        message.append(type)
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { message.append(contentsOf: $0) }
        message.append(payload)
        connection.send(content: message, completion: .contentProcessed { [weak self] error in
            if error != nil { DispatchQueue.main.async { self?.end() } }
            completion?()
        })
    }

    private func send(_ type: UInt8, json: [String: Any], completion: (() -> Void)? = nil) {
        send(type, (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8), completion: completion)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, !self.ended else { return }
            if let data { self.inbox.append(data) }
            guard self.drainInbox(), !done, error == nil else { return self.end() }
            self.receive()
        }
    }

    /// Returns false if the phone sent something malformed.
    private func drainInbox() -> Bool {
        while inbox.count >= 5 {
            let header = [UInt8](inbox.prefix(5))
            let length = header[1...4].reduce(0) { $0 << 8 | Int($1) }
            guard length <= 65536 else { return false }
            guard inbox.count >= 5 + length else { break }
            let payload = Data(inbox.dropFirst(5).prefix(length))
            inbox = Data(inbox.dropFirst(5 + length))
            handle(header[0], payload)
        }
        return true
    }

    private func handle(_ type: UInt8, _ payload: Data) {
        queue.async { self.lastHeard = Date() }
        switch type {
        case 10:
            guard let json = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { return }
            if let error = postRemoteInput(json) {
                send(3, json: ["type": "inputError", "message": error])
            } else if ["move", "moveRelative"].contains(json["type"] as? String) {
                let point = currentPointer()
                queue.async { self.sendPointer(point) }
            }
        case 11:
            queue.async {
                self.forceKeyframe = true
                self.encodeLatest()
            }
        case 12:
            send(12, Data())
        case 13 where payload.count == 4:
            let sequence = payload.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            queue.async { self.acknowledge(sequence) }
        case 14:
            if initialSound != nil, let mode = SoundMode(rawValue: String(decoding: payload, as: UTF8.self)) { setSound(mode) }
        default:
            break
        }
    }

    // MARK: Sound

    /// Main thread.
    private func setSound(_ mode: SoundMode) {
        queue.async {
            self.soundMode = mode
            self.soundGain = outputSilencer.captureGain()
        }
        if mode == .phone {
            if !outputSilencer.hold(self) {
                send(3, json: ["type": "soundError", "message": "This Mac's sound output can't be muted, so it plays there too."])
            }
        } else {
            outputSilencer.release(self, now: true)
        }
    }

    private func sendSound(_ sample: CMSampleBuffer) {
        guard soundMode != .mac else { return }
        try? sample.withAudioBufferList { list, _ in
            guard let format = sample.formatDescription.map(AVAudioFormat.init(cmAudioFormatDescription:)),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer) else { return }
            // After half a second of silence, stop sending until there is sound again.
            let isSilent = list.allSatisfy { part in
                guard let data = part.mData else { return true }
                return UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(part.mDataByteSize) / 4)
                    .allSatisfy { abs($0) < 0.00002 }
            }
            silentBuffers = isSilent ? silentBuffers + 1 : 0
            guard silentBuffers < 25 else { return }
            if soundEncoder?.input != format { soundEncoder = SoundEncoder(input: format) }
            guard let boosted = soundGain == 1 ? buffer : buffer.amplified(by: soundGain) else { return }
            soundEncoder?.encode(boosted).forEach { send(5, $0) }
        }
    }

    private func sendPointer(_ point: CGPoint) {
        guard displayBounds.width > 0, displayBounds.height > 0 else { return }
        func scaled(_ value: CGFloat) -> UInt16 { UInt16(min(max(value, 0), 1) * 65535) }
        let x = scaled((point.x - displayBounds.minX) / displayBounds.width)
        let y = scaled((point.y - displayBounds.minY) / displayBounds.height)
        if let last = lastPointer, last == (x, y) { return }
        lastPointer = (x, y)
        send(4, Data([UInt8(x >> 8), UInt8(x & 255), UInt8(y >> 8), UInt8(y & 255)]))
    }

    // MARK: Capture

    /// Returns once the display is awake (or the phone is gone); true if it had to wait.
    private func waitForDisplay() async -> Bool {
        var waited = false
        while queue.sync(execute: { !stopped && checkDisplay() }) {
            waited = true
            try? await Task.sleep(for: .milliseconds(300))
        }
        if waited { try? await Task.sleep(for: .milliseconds(700)) }
        return waited
    }

    /// Tells the phone when the display goes to sleep or wakes. Returns true while it's asleep.
    @discardableResult
    private func checkDisplay() -> Bool {
        let asleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        if asleep != displayAsleep {
            let wokeDuringCapture = displayAsleep == true && !asleep && stream != nil
            displayAsleep = asleep
            send(6, json: ["asleep": asleep])
            // Capture doesn't reliably survive display sleep. The phone reconnects by itself.
            if wokeDuringCapture { DispatchQueue.main.async { self.end() } }
        }
        return asleep
    }

    private func startCapture() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw AgentError("The Mac's display is asleep or unavailable.")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let width = min(Double(display.width) * Double(filter.pointPixelScale), maxWidth)
        let height = width * Double(display.height) / Double(display.width)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(width / 2) * 2
        configuration.height = Int(height / 2) * 2
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        configuration.queueDepth = 5
        configuration.showsCursor = true
        if initialSound != nil {
            configuration.capturesAudio = true
            configuration.sampleRate = 48000
            configuration.channelCount = 2
        }
        let newStream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if initialSound != nil { try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        let ready: Bool = queue.sync {
            guard !stopped else { return false }
            displayID = display.displayID
            displayBounds = CGDisplayBounds(display.displayID)
            stream = newStream
            return makeEncoder(width: configuration.width, height: configuration.height)
        }
        guard ready else { throw AgentError("Couldn't start the video encoder.") }
        try await newStream.startCapture()
        log("live control on (\(configuration.width)x\(configuration.height) \(codec))")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio, !stopped { return sendSound(sampleBuffer) }
        guard type == .screen, !stopped, let pixels = sampleBuffer.imageBuffer,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete
        else { return }
        latestFrame = pixels
        encodeLatest()
        sendPointer(currentPointer())
        // The screen only sends frames when it changes. Once it settles, encode the last frame again
        // so text left soft by fast motion sharpens up.
        frameGeneration += 1
        let generation = frameGeneration
        for delay in [0.12, 0.4] {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.frameGeneration == generation else { return }
                self.encodeLatest()
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        finish(notice: "error", message: "The Mac stopped sharing its screen: \(error.localizedDescription)")
    }

    // MARK: Encoding

    private func makeEncoder(width: Int, height: Int) -> Bool {
        let lowLatency = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        let choices: [(String, CMVideoCodecType, CFDictionary?)] = [
            ("hevc", kCMVideoCodecType_HEVC, lowLatency), ("h264", kCMVideoCodecType_H264, lowLatency),
            ("hevc", kCMVideoCodecType_HEVC, nil), ("h264", kCMVideoCodecType_H264, nil),
        ]
        for (name, type, specification) in choices {
            var session: VTCompressionSession?
            let result = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: type,
                encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
            guard result == noErr, let session else { continue }
            let properties: [CFString: Any] = [
                kVTCompressionPropertyKey_RealTime: true,
                kVTCompressionPropertyKey_AllowFrameReordering: false,
                kVTCompressionPropertyKey_ExpectedFrameRate: 60,
                kVTCompressionPropertyKey_MaxKeyFrameInterval: 3600,
                kVTCompressionPropertyKey_AverageBitRate: Int(bitrate),
                kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
                kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
                kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            ]
            for (key, value) in properties { VTSessionSetProperty(session, key: key, value: value as CFTypeRef) }
            guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
                VTCompressionSessionInvalidate(session)
                continue
            }
            codec = name
            encoder = session
            return true
        }
        return false
    }

    /// The network is behind when the oldest unacknowledged frame has waited well past the usual round trip.
    private var isCongested: Bool {
        guard let oldest = unacked.first else { return false }
        return Date().timeIntervalSince(oldest.sent) > baseLatency + 0.15
    }

    private func encodeLatest() {
        guard !stopped, let encoder, let frame = latestFrame else { return }
        // Skip before encoding, never after: dropping an encoded frame would corrupt the ones that follow.
        if isCongested {
            frameWaiting = true
            return setBitrate(bitrate * 0.6, after: 0.5)
        }
        frameWaiting = false
        var timestamp = CMClockGetTime(CMClockGetHostTimeClock())
        if timestamp <= lastTimestamp { timestamp = lastTimestamp + CMTime(value: 1, timescale: 1000) }
        lastTimestamp = timestamp
        let options = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        forceKeyframe = false
        VTCompressionSessionEncodeFrame(encoder, imageBuffer: frame, presentationTimeStamp: timestamp,
                                        duration: .invalid, frameProperties: options, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample else { return }
            self?.queue.async { self?.sendVideo(sample) }
        }
    }

    private func sendVideo(_ sample: CMSampleBuffer) {
        guard !stopped, let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sample) { sendFormat(format) }
        let length = CMBlockBufferGetDataLength(block)
        var units = Data(count: length)
        let copied = units.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        guard copied == noErr else { return }
        sequence &+= 1
        unacked.append((sequence, Date()))
        var payload = Data([isKeyframe ? 1 : 0])
        withUnsafeBytes(of: sequence.bigEndian) { payload.append(contentsOf: $0) }
        payload.append(units)
        send(2, payload)
    }

    private func sendFormat(_ format: CMFormatDescription) {
        let read = codec == "hevc" ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
        var count = 0
        guard read(format, 0, nil, nil, &count, nil) == noErr else { return }
        var sets: [String] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard read(format, index, &pointer, &size, nil, nil) == noErr, let pointer else { return }
            sets.append(Data(bytes: pointer, count: size).base64EncodedString())
        }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        send(1, json: ["codec": codec, "width": dimensions.width, "height": dimensions.height, "params": sets, "sound": initialSound != nil])
    }

    // MARK: Pacing

    private func acknowledge(_ acknowledged: UInt32) {
        while let first = unacked.first, first.sequence <= acknowledged {
            let latency = Date().timeIntervalSince(first.sent)
            // Follow the best round trip closely, and drift up slowly if the route changes.
            baseLatency = latency < baseLatency ? latency : min(baseLatency * 1.002, 1)
            unacked.removeFirst()
        }
        if frameWaiting { encodeLatest() }
    }

    private func setBitrate(_ value: Double, after interval: TimeInterval) {
        guard let encoder, Date().timeIntervalSince(lastBitrateChange) > interval else { return }
        let clamped = min(max(value, Self.minBitrate), Self.maxBitrate)
        lastBitrateChange = Date()
        guard clamped != bitrate else { return }
        bitrate = clamped
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: Int(clamped) as CFTypeRef)
    }

    private func tick() {
        let stalled = unacked.first.map { Date().timeIntervalSince($0.sent) > 12 } ?? false
        let resized = stream != nil && CGDisplayBounds(displayID).size != displayBounds.size
        if stalled || resized || Date().timeIntervalSince(lastHeard) > 12 {
            // The phone reconnects by itself, which picks up a new display size.
            return DispatchQueue.main.async { self.end() }
        }
        checkDisplay()
        if !isCongested { setBitrate(bitrate * 1.25, after: 2) }
        if soundMode != .mac { soundGain = outputSilencer.captureGain() }
    }
}

// MARK: - Live control sound

enum SoundMode: String { case phone, both, mac }

/// Opus, one packet per 20 ms.
final class SoundEncoder {
    let input: AVAudioFormat
    private let output: AVAudioFormat
    private let converter: AVAudioConverter

    init?(input: AVAudioFormat) {
        var description = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 960,
            mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard let output = AVAudioFormat(streamDescription: &description),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        converter.bitRate = 128_000
        self.input = input
        self.output = output
        self.converter = converter
    }

    func encode(_ buffer: AVAudioPCMBuffer) -> [Data] {
        var pending: AVAudioPCMBuffer? = buffer
        var packets: [Data] = []
        while true {
            let packet = AVAudioCompressedBuffer(format: output, packetCapacity: 1, maximumPacketSize: max(converter.maximumOutputPacketSize, 1500))
            let status = converter.convert(to: packet, error: nil) { _, status in
                defer { pending = nil }
                status.pointee = pending == nil ? .noDataNow : .haveData
                return pending
            }
            guard status == .haveData, packet.packetCount > 0 else { return packets }
            packets.append(Data(bytes: packet.data, count: Int(packet.byteLength)))
        }
    }
}

extension AVAudioPCMBuffer {
    /// A louder copy, limited to full scale.
    func amplified(by gain: Float) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength),
              let from = floatChannelData, let to = copy.floatChannelData else { return nil }
        copy.frameLength = frameLength
        for channel in 0..<(format.isInterleaved ? 1 : Int(format.channelCount)) {
            for index in 0..<Int(frameLength) * stride { to[channel][index] = min(max(from[channel][index] * gain, -1), 1) }
        }
        return copy
    }
}

/// Mutes the Mac's sound output while it plays on the phone only, and always gives it back: what was
/// muted is saved, so a restart of the agent can undo it too. Main thread only.
final class OutputSilencer {
    private weak var holder: RemoteSession?
    private var restoreAt = Date.distantPast
    private var timer: Timer?

    /// Call at launch.
    func resume() { if !settings.silencedOutputs.isEmpty { startTimer() } }

    /// Returns false if the current output has no mute.
    func hold(_ session: RemoteSession) -> Bool {
        holder = session
        startTimer()
        return silence()
    }

    /// Waits a few seconds unless `now`: the phone may just be reconnecting, and the Mac shouldn't blare in between.
    func release(_ session: RemoteSession, now: Bool = false) {
        guard holder === session else { return }
        holder = nil
        restoreAt = Date().addingTimeInterval(now ? 0 : 6)
        tick()
    }

    /// The Mac's own mute setting, not counting ours.
    var isSilencingOutput: Bool { defaultOutput().flatMap(uid).map(settings.silencedOutputs.contains) ?? false }

    /// Someone asked for mute while we were muting: it stays muted afterwards.
    func keepMuted() {
        settings.silencedOutputs = []
        saveSettings()
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func tick() {
        // Follow the sound to another output, such as headphones that were just connected.
        if holder != nil { silence() } else if Date() >= restoreAt { restore() }
    }

    @discardableResult
    private func silence() -> Bool {
        guard let device = defaultOutput(), let id = uid(device), let muted = isMuted(device) else { return false }
        if muted { return true }
        guard setMuted(device, true) else { return false }
        if !settings.silencedOutputs.contains(id) {
            settings.silencedOutputs.append(id)
            saveSettings()
            log("sound plays on the phone only")
        }
        return true
    }

    /// Outputs that are unplugged keep their entry until they're back.
    private func restore() {
        let before = settings.silencedOutputs
        settings.silencedOutputs.removeAll { id in device(id).map { setMuted($0, false) } ?? false }
        if settings.silencedOutputs != before {
            saveSettings()
            log("sound plays on the Mac again")
        }
        if settings.silencedOutputs.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    /// Capturing from a 16-channel output (such as BlackHole 16ch) mixes it down to stereo about 7 times
    /// quieter than the original stereo sound; measured on macOS 26. Safe on any thread.
    func captureGain() -> Float {
        guard let device = defaultOutput() else { return 1 }
        var key = address(kAudioDevicePropertyStreamConfiguration, output: true), size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(device, &key, 0, nil, &size) == noErr, size > 0 else { return 1 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &key, 0, nil, &size, raw) == noErr else { return 1 }
        let buffers = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + $1.mNumberChannels } == 16 ? 7 : 1
    }

    // MARK: Core Audio

    private func address(_ selector: AudioObjectPropertySelector, output: Bool = false) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private func defaultOutput() -> AudioDeviceID? {
        var key = address(kAudioHardwarePropertyDefaultOutputDevice), device = AudioDeviceID(0), size = UInt32(4)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &key, 0, nil, &size, &device) == noErr,
              device != 0 else { return nil }
        return device
    }

    private func uid(_ device: AudioDeviceID) -> String? {
        var key = address(kAudioDevicePropertyDeviceUID), value: Unmanaged<CFString>?, size = UInt32(MemoryLayout<CFString>.size)
        guard AudioObjectGetPropertyData(device, &key, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private func device(_ uid: String) -> AudioDeviceID? {
        var key = address(kAudioHardwarePropertyTranslateUIDToDevice), device = AudioDeviceID(0), size = UInt32(4)
        var id = uid as CFString
        let result = withUnsafeMutablePointer(to: &id) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &key, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        return result == noErr && device != 0 ? device : nil
    }

    private func isMuted(_ device: AudioDeviceID) -> Bool? {
        var key = address(kAudioDevicePropertyMute, output: true), value = UInt32(0), size = UInt32(4)
        return AudioObjectGetPropertyData(device, &key, 0, nil, &size, &value) == noErr ? value != 0 : nil
    }

    private func setMuted(_ device: AudioDeviceID, _ muted: Bool) -> Bool {
        var key = address(kAudioDevicePropertyMute, output: true), value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(device, &key, 0, nil, 4, &value) == noErr
    }
}

let outputSilencer = OutputSilencer()

// MARK: - Remote input

var remoteHeldMouseButtons: Set<CGMouseButton> = []
private var lastPostedPointer: (point: CGPoint, at: Date)?

/// Where the pointer is. A move we just posted takes a moment to show up in the system's answer,
/// so trust our own position briefly; otherwise fast relative moves would lose distance.
func currentPointer() -> CGPoint {
    if let last = lastPostedPointer, Date().timeIntervalSince(last.at) < 0.1 { return last.point }
    return CGEvent(source: nil)?.location ?? .zero
}

/// If the phone disappears mid-drag, don't leave the Mac with a button held down.
func releaseHeldMouseButtons() {
    for button in remoteHeldMouseButtons {
        CGEvent(mouseEventSource: nil, mouseType: button == .right ? .rightMouseUp : .leftMouseUp,
                mouseCursorPosition: currentPointer(), mouseButton: button)?.post(tap: .cghidEventTap)
    }
    remoteHeldMouseButtons.removeAll()
    if !remoteHeldModifiers.isEmpty { releaseModifiers(remoteHeldModifiers, source: CGEventSource(stateID: .hidSystemState)) }
    remoteHeldModifiers = []
}

/// Modifiers held for the drag in progress.
private var remoteHeldModifiers: CGEventFlags = []

private let modifierKeys: [(flag: CGEventFlags, keyCode: CGKeyCode)] = [
    (.maskControl, 59), (.maskAlternate, 58), (.maskShift, 56), (.maskCommand, 55),
]

/// macOS remembers the flags of the last keyboard event as "held". Without a real press and release around a
/// shortcut, ⌃ from ⌃→ stays on and turns every later click into a Control-click, which is a right-click.
func pressModifiers(_ flags: CGEventFlags, source: CGEventSource?) {
    var held: CGEventFlags = []
    for key in modifierKeys where flags.contains(key.flag) {
        held.insert(key.flag)
        _ = postKeyboardEvent(source: source, keyCode: key.keyCode, keyDown: true, flags: held)
    }
}

func releaseModifiers(_ flags: CGEventFlags, source: CGEventSource?) {
    var held = flags.intersection([.maskControl, .maskAlternate, .maskShift, .maskCommand])
    for key in modifierKeys.reversed() where flags.contains(key.flag) {
        held.remove(key.flag)
        _ = postKeyboardEvent(source: source, keyCode: key.keyCode, keyDown: false, flags: held)
    }
}

func inputFlags(_ value: Any?) -> CGEventFlags {
    let names: [String]
    if let values = value as? [String] {
        names = values
    } else if let value = value as? String {
        names = [value]
    } else {
        names = []
    }

    var flags: CGEventFlags = []
    for name in names {
        switch name.lowercased() {
        case "shift": flags.insert(.maskShift)
        case "control", "ctrl": flags.insert(.maskControl)
        case "option", "alt": flags.insert(.maskAlternate)
        case "command", "cmd", "meta": flags.insert(.maskCommand)
        case "capslock", "caps-lock": flags.insert(.maskAlphaShift)
        case "fn", "function": flags.insert(.maskSecondaryFn)
        case "numericpad", "numeric-pad": flags.insert(.maskNumericPad)
        case "help": flags.insert(.maskHelp)
        default: break
        }
    }
    return flags
}

func normalizedInputCoordinate(_ value: Any?) -> CGFloat? {
    guard let number = value as? NSNumber else { return nil }
    let coordinate = CGFloat(truncating: number)
    guard coordinate.isFinite else { return nil }
    return min(max(coordinate, 0), 1)
}

func inputDisplayBounds(_ json: [String: Any]) -> CGRect? {
    let displayID: CGDirectDisplayID
    if let number = json["displayID"] as? NSNumber {
        displayID = CGDirectDisplayID(number.uint32Value)
    } else {
        displayID = CGMainDisplayID()
    }
    guard CGDisplayIsOnline(displayID) != 0 else { return nil }
    return CGDisplayBounds(displayID)
}

func postKeyboardEvent(
    source: CGEventSource?,
    keyCode: CGKeyCode,
    keyDown: Bool,
    flags: CGEventFlags
) -> Bool {
    guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else {
        return false
    }
    event.flags = flags
    event.post(tap: .cghidEventTap)
    return true
}

func postTextInput(_ text: String, source: CGEventSource?, flags: CGEventFlags) -> Bool {
    let utf16 = Array(text.utf16)
    let chunkSize = 1024
    for start in stride(from: 0, to: utf16.count, by: chunkSize) {
        let end = min(start + chunkSize, utf16.count)
        var chunk = Array(utf16[start..<end])
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        else { return false }
        down.flags = flags
        up.flags = flags
        down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
        up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
    return true
}

/// When the phone last clicked, moved or typed.
var lastRemoteInputAt = Date.distantPast

func postRemoteInput(_ json: [String: Any]) -> String? {
    lastRemoteInputAt = Date()
    guard CGPreflightPostEventAccess() else { return "Input control needs Accessibility for \(agentName). On the Mac: System Settings → Privacy & Security → Accessibility." }
    guard let type = json["type"] as? String else { return "input type required" }
    let source = CGEventSource(stateID: .hidSystemState)
    let pointerTypes: Set = ["move", "down", "up", "click", "doubleClick"]

    if pointerTypes.contains(type) {
        let point: CGPoint
        if json["x"] == nil, json["y"] == nil, type != "move" {
            point = currentPointer()  // trackpad clicks happen wherever the pointer already is
        } else {
            guard let bounds = inputDisplayBounds(json),
                  let normalizedX = normalizedInputCoordinate(json["x"]),
                  let normalizedY = normalizedInputCoordinate(json["y"])
            else { return "x and y must be normalized numbers in 0...1" }
            point = CGPoint(x: bounds.minX + normalizedX * bounds.width,
                            y: bounds.minY + normalizedY * bounds.height)
            lastPostedPointer = (point, Date())
        }
        let flags = inputFlags(json["modifiers"])
        let clickCount = Int64(min(max((json["clickCount"] as? NSNumber)?.intValue ?? 1, 1), 3))

        switch type {
        case "move":
            let dragButton = remoteHeldMouseButtons.contains(.right) ? CGMouseButton.right : remoteHeldMouseButtons.contains(.left) ? .left : nil
            let mouseType: CGEventType = dragButton == .right ? .rightMouseDragged : dragButton == .left ? .leftMouseDragged : .mouseMoved
            guard let event = CGEvent(mouseEventSource: source, mouseType: mouseType, mouseCursorPosition: point, mouseButton: dragButton ?? .left) else { return "Couldn't create mouse event." }
            event.flags = remoteHeldModifiers
            event.post(tap: .cghidEventTap)
        case "down", "up", "click":
            let button: CGMouseButton = (json["button"] as? String)?.lowercased() == "right" ? .right : .left
            let mouseType: CGEventType
            switch (type, button) {
            case ("down", .right): mouseType = .rightMouseDown
            case ("up", .right): mouseType = .rightMouseUp
            case ("down", _): mouseType = .leftMouseDown
            case ("up", _): mouseType = .leftMouseUp
            case ("click", .right): mouseType = .rightMouseDown
            default: mouseType = .leftMouseDown
            }
            guard let event = CGEvent(mouseEventSource: source, mouseType: mouseType, mouseCursorPosition: point, mouseButton: button) else { return "Couldn't create mouse event." }
            event.setIntegerValueField(.mouseEventClickState, value: clickCount)
            if type != "up" { pressModifiers(flags, source: source) }
            // Always explicit: a new event otherwise starts with whatever modifiers macOS thinks are held.
            event.flags = flags
            event.post(tap: .cghidEventTap)
            if type == "down" {
                remoteHeldMouseButtons.insert(button)
                remoteHeldModifiers = flags
            }
            if type == "up" {
                remoteHeldMouseButtons.remove(button)
                releaseModifiers(flags.union(remoteHeldModifiers), source: source)
                remoteHeldModifiers = []
            }
            if type == "click" {
                let upType: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
                guard let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: button) else { return "Couldn't create mouse event." }
                up.setIntegerValueField(.mouseEventClickState, value: clickCount)
                up.flags = flags
                up.post(tap: .cghidEventTap)
                releaseModifiers(flags, source: source)
            }
        case "doubleClick":
            let button: CGMouseButton = (json["button"] as? String)?.lowercased() == "right" ? .right : .left
            let downType: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
            let upType: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
            for clickState in [1, 2] {
                let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: button)
                down?.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                down?.flags = flags
                down?.post(tap: .cghidEventTap)
                let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: button)
                up?.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                up?.flags = flags
                up?.post(tap: .cghidEventTap)
            }
        default:
            break
        }
        return nil
    }

    switch type {
    case "moveRelative":
        guard let dx = (json["dx"] as? NSNumber)?.doubleValue,
              let dy = (json["dy"] as? NSNumber)?.doubleValue,
              dx.isFinite, dy.isFinite,
              abs(dx) <= 10000, abs(dy) <= 10000
        else { return "dx and dy must be finite numbers" }
        let currentPoint = currentPointer()
        let bounds = CGDisplayBounds(CGMainDisplayID())  // the display the phone is showing
        let point = CGPoint(x: min(max(currentPoint.x + dx, bounds.minX), bounds.maxX - 1),
                            y: min(max(currentPoint.y + dy, bounds.minY), bounds.maxY - 1))
        lastPostedPointer = (point, Date())
        let dragButton = remoteHeldMouseButtons.contains(.right) ? CGMouseButton.right
            : remoteHeldMouseButtons.contains(.left) ? .left : nil
        let mouseType: CGEventType = dragButton == .right ? .rightMouseDragged
            : dragButton == .left ? .leftMouseDragged : .mouseMoved
        guard let event = CGEvent(mouseEventSource: source, mouseType: mouseType,
                                  mouseCursorPosition: point, mouseButton: dragButton ?? .left)
        else { return "Couldn't create mouse event." }
        event.flags = remoteHeldModifiers
        event.post(tap: .cghidEventTap)
    case "scroll":
        let dx = Int64((json["dx"] as? NSNumber)?.intValue ?? 0)
        let dy = Int64((json["dy"] as? NSNumber)?.intValue ?? 0)
        let clampedDX = Int32(max(Int64(Int32.min), min(Int64(Int32.max), dx)))
        let clampedDY = Int32(max(Int64(Int32.min), min(Int64(Int32.max), dy)))
        let unit: CGScrollEventUnit = (json["unit"] as? String)?.lowercased() == "line" ? .line : .pixel
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: unit, wheelCount: 2, wheel1: clampedDY, wheel2: clampedDX, wheel3: 0) else { return "Couldn't create scroll event." }
        event.flags = inputFlags(json["modifiers"])
        event.post(tap: .cghidEventTap)
    case "keyDown", "keyUp", "keyPress":
        guard let code = (json["keyCode"] as? NSNumber)?.uint16Value else { return "keyCode required" }
        let flags = inputFlags(json["modifiers"])
        if type != "keyUp" { pressModifiers(flags, source: source) }
        defer { if type != "keyDown" { releaseModifiers(flags, source: source) } }
        if type == "keyPress" {
            guard postKeyboardEvent(source: source, keyCode: code, keyDown: true, flags: flags),
                  postKeyboardEvent(source: source, keyCode: code, keyDown: false, flags: flags)
            else { return "Couldn't create keyboard event." }
        } else if !postKeyboardEvent(source: source, keyCode: code, keyDown: type == "keyDown", flags: flags) {
            return "Couldn't create keyboard event."
        }
    case "text":
        guard let text = json["text"] as? String, !text.isEmpty else { return "text required" }
        guard text.utf16.count <= 4096 else { return "text is limited to 4096 UTF-16 code units" }
        guard postTextInput(text, source: source, flags: inputFlags(json["modifiers"])) else {
            return "Couldn't create text input event."
        }
    default:
        return "unknown input type"
    }
    return nil
}

// MARK: - Camera

/// Runs the built-in camera only while someone is watching; stops a few seconds after the last viewer.
final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "macremote.camera")
    private let context = CIContext()
    private var lastEncode = Date.distantPast  // camera queue only
    private var configured = false
    private var subscribers: [UUID: (Data) -> Void] = [:]
    private var idleSince = Date()
    private var idleTimer: Timer?
    private(set) var deviceName: String?

    var isActive: Bool { session.isRunning }

    func ensureRunning(_ completion: @escaping (String?) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    granted ? self.ensureRunning(completion)
                        : completion("Camera access was denied on the Mac.")
                }
            }
            return
        default:
            return completion("Camera access is off for \(agentName). On the Mac: System Settings → Privacy & Security → Camera.")
        }
        if !configured, let error = configure() { return completion(error) }
        if !session.isRunning {
            log("camera on (\(deviceName ?? "?"))")
            queue.async { self.session.startRunning() }
        }
        idleSince = Date()
        if idleTimer == nil {
            idleTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.stopIfIdle() }
        }
        completion(nil)
    }

    private func configure() -> String? {
        let builtIn = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera], mediaType: .video, position: .unspecified).devices
        guard let device = builtIn.first ?? AVCaptureDevice.default(for: .video) else { return "No camera found." }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.setSampleBufferDelegate(self, queue: queue)
            session.beginConfiguration()
            if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
            guard session.canAddInput(input), session.canAddOutput(output) else {
                session.commitConfiguration()
                return "Camera is busy or unavailable."
            }
            session.addInput(input)
            session.addOutput(output)
            session.commitConfiguration()
            configured = true
            deviceName = device.localizedName
            return nil
        } catch {
            return "Camera unavailable: \(error.localizedDescription)"
        }
    }

    func subscribe(_ id: UUID, _ handler: @escaping (Data) -> Void) { subscribers[id] = handler }

    func unsubscribe(_ id: UUID) {
        subscribers[id] = nil
        if subscribers.isEmpty { idleSince = Date() }
    }

    private func stopIfIdle() {
        guard subscribers.isEmpty, Date().timeIntervalSince(idleSince) > 3 else { return }
        idleTimer?.invalidate()
        idleTimer = nil
        if session.isRunning {
            log("camera off")
            queue.async { self.session.stopRunning() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = Date()
        guard now.timeIntervalSince(lastEncode) >= 0.08,  // ~12 fps max
              let pixels = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }
        lastEncode = now
        var image = CIImage(cvPixelBuffer: pixels)
        let scale = min(1, 960 / image.extent.width)
        if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        guard let jpeg = context.jpegRepresentation(
            of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.6])
        else { return }
        DispatchQueue.main.async {
            for handler in self.subscribers.values { handler(jpeg) }
        }
    }
}

let camera = Camera()

// MARK: - Phone alerts (Apple Push Notifications, straight to the Mac Remote app)

/// apns.json: {"keyID","teamID","topic","environment":"sandbox"|"production"}, plus the APNs auth key apns.p8.
struct APNsConfig: Decodable {
    let keyID: String
    let teamID: String
    let topic: String
    let environment: String?
}

final class PushSender {
    let config: APNsConfig?
    private let key: P256.Signing.PrivateKey?
    private var cachedJWT: (token: String, issued: Date)?
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    init() {
        let configData = try? Data(contentsOf: supportDir.appendingPathComponent("apns.json"))
        let pem = try? String(contentsOf: supportDir.appendingPathComponent("apns.p8"), encoding: .utf8)
        config = configData.flatMap { try? JSONDecoder().decode(APNsConfig.self, from: $0) }
        key = pem.flatMap { try? P256.Signing.PrivateKey(pemRepresentation: $0) }
        if config != nil, key == nil { log("apns.p8 missing or unreadable") }
    }

    var isConfigured: Bool { config != nil && key != nil }

    private var host: String {
        config?.environment == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
    }

    /// Provider token (ES256 JWT). APNs accepts one for up to an hour; refresh every 40 minutes.
    private func jwt() -> String? {
        if let cached = cachedJWT, Date().timeIntervalSince(cached.issued) < 40 * 60 { return cached.token }
        guard let config, let key else { return nil }
        func b64(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let now = Date()
        let header = b64(Data(#"{"alg":"ES256","kid":"\#(config.keyID)"}"#.utf8))
        let claims = b64(Data(#"{"iss":"\#(config.teamID)","iat":\#(Int(now.timeIntervalSince1970))}"#.utf8))
        let input = "\(header).\(claims)"
        guard let signature = try? key.signature(for: Data(input.utf8)) else { return nil }
        let token = "\(input).\(b64(signature.rawRepresentation))"
        cachedJWT = (token, now)
        return token
    }

    /// Sends to every registered phone. Returns nil if at least one accepted it, else an error.
    func send(title: String, body: String, extra: [String: Any] = [:], mutable: Bool = false) async -> String? {
        guard let config else { return "Phone alerts aren't set up on the Mac (apns.json missing)." }
        let tokens = await MainActor.run { settings.pushTokens }
        guard !tokens.isEmpty else { return "No phone has registered for alerts yet. Open Mac Remote on the phone and allow notifications." }
        guard let jwt = await MainActor.run(body: { self.jwt() }) else { return "Couldn't sign the push request (check apns.p8)." }

        var aps: [String: Any] = ["alert": ["title": title, "body": body], "sound": "default"]
        if mutable { aps["mutable-content"] = 1 }
        var payload = extra
        payload["aps"] = aps
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return "Couldn't encode the alert." }

        var accepted = false
        var lastError = "Apple didn't accept the alert."
        for token in tokens {
            var request = URLRequest(url: URL(string: "https://\(host)/3/device/\(token)")!)
            request.httpMethod = "POST"
            request.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
            request.setValue(config.topic, forHTTPHeaderField: "apns-topic")
            request.setValue("alert", forHTTPHeaderField: "apns-push-type")
            request.setValue("10", forHTTPHeaderField: "apns-priority")
            request.httpBody = data
            do {
                let (responseData, response) = try await session.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if code == 200 {
                    accepted = true
                    continue
                }
                let reason = ((try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any])?["reason"] as? String ?? "HTTP \(code)"
                lastError = "Apple rejected the alert: \(reason)."
                log("push to …\(token.suffix(6)) failed: \(reason)")
                if code == 410 || reason == "BadDeviceToken" || reason == "Unregistered" {
                    await MainActor.run {
                        settings.pushTokens.removeAll { $0 == token }
                        saveSettings()
                    }
                }
                if code == 403 { await MainActor.run { self.cachedJWT = nil } }
            } catch {
                lastError = "Couldn't reach Apple: \(error.localizedDescription)"
            }
        }
        return accepted ? nil : lastError
    }
}

let push = PushSender()

// MARK: - Alert history (brightness alerts + their webcam photos, kept on this Mac)

struct AlertEvent: Codable {
    var id: String
    var at: Date
    var from: Int
    var to: Int
    var frontApp: String?
    /// The Mac was already locked when brightness changed.
    var macWasLocked: Bool
    /// "Lock when it changes" locked the Mac for this alert.
    var lockedByWatch: Bool
    var hasPhoto: Bool
}

let alertsDir = supportDir.appendingPathComponent("alerts", isDirectory: true)
let alertsFile = alertsDir.appendingPathComponent("alerts.json")

func isSafeAlertID(_ id: String) -> Bool {
    !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isHexDigit || $0 == "-" }
}

func alertPhotoURL(_ id: String) -> URL { alertsDir.appendingPathComponent("\(id).jpg") }

var alertEvents: [AlertEvent] = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let data = try? Data(contentsOf: alertsFile),
          let events = try? decoder.decode([AlertEvent].self, from: data)
    else { return [] }
    return events
}()

func saveAlertEvents() {
    try? FileManager.default.createDirectory(at: alertsDir, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(alertEvents) else { return }
    try? data.write(to: alertsFile, options: [.atomic])
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: alertsFile.path)
}

/// Keeps the newest 100 alerts from the last 30 days; deletes the photos of the rest.
func pruneAlertEvents() {
    let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
    alertEvents.sort { $0.at > $1.at }
    let keep = alertEvents.enumerated().filter { $0.offset < 100 && $0.element.at > cutoff }.map(\.element)
    for event in alertEvents where !keep.contains(where: { $0.id == event.id }) {
        try? FileManager.default.removeItem(at: alertPhotoURL(event.id))
    }
    alertEvents = keep
}

func recordAlertEvent(_ event: AlertEvent, photo: Data?) {
    var event = event
    try? FileManager.default.createDirectory(at: alertsDir, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    if let photo, (try? photo.write(to: alertPhotoURL(event.id), options: [.atomic])) != nil {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: alertPhotoURL(event.id).path)
        event.hasPhoto = true
    }
    alertEvents.insert(event, at: 0)
    pruneAlertEvents()
    saveAlertEvents()
}

func deleteAlertEvents(id: String?) {
    let doomed = alertEvents.filter { id == nil || $0.id == id }
    for event in doomed { try? FileManager.default.removeItem(at: alertPhotoURL(event.id)) }
    alertEvents.removeAll { id == nil || $0.id == id }
    saveAlertEvents()
}

func alertEventJSON(_ event: AlertEvent) -> [String: Any] {
    var json: [String: Any] = [
        "id": event.id, "at": isoString(event.at), "from": event.from, "to": event.to,
        "macWasLocked": event.macWasLocked, "lockedByWatch": event.lockedByWatch, "hasPhoto": event.hasPhoto,
    ]
    if let app = event.frontApp { json["frontApp"] = app }
    return json
}

/// This Mac's Tailscale address, so the phone knows which Mac to fetch a photo from.
var tailnetAddress: String { loadConfig().bindAddresses.first(where: { $0 != "127.0.0.1" }) ?? "" }

/// Sends a notification to the phone(s). eventID links it to the alert history (and its photo,
/// which the phone's notification extension fetches). completion gets an error message or nil.
func sendPhoneAlert(title: String, body: String, eventID: String? = nil, hasPhoto: Bool = false,
                    completion: ((String?) -> Void)? = nil) {
    var extra: [String: Any] = ["host": tailnetAddress]
    if let eventID {
        extra["eventID"] = eventID
        if hasPhoto { extra["photoID"] = eventID }
    }
    Task {
        let failure = await push.send(title: title, body: body, extra: extra, mutable: hasPhoto)
        log(failure.map { "alert failed (\(title)): \($0)" } ?? "alert sent: \(title)")
        DispatchQueue.main.async { completion?(failure) }
    }
}

/// One webcam still (after a moment for exposure), or nil without Camera permission.
func cameraSnapshot(completion: @escaping (Data?) -> Void) {
    guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return completion(nil) }
    camera.ensureRunning { error in
        if error != nil { return completion(nil) }
        let id = UUID()
        let start = Date()
        var finished = false
        let finish: (Data?) -> Void = { jpeg in
            guard !finished else { return }
            finished = true
            camera.unsubscribe(id)
            completion(jpeg)
        }
        camera.subscribe(id) { jpeg in
            if Date().timeIntervalSince(start) > 1.5 { finish(jpeg) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { finish(nil) }
    }
}

// MARK: - Settings (persisted)

struct BrightnessAlert: Codable {
    var from: Int
    var to: Int
    var at: Date
}

struct BrightnessWatch: Codable {
    var armed = false
    var baseline = 0
    var since: Date?
    var attachPhoto = true
    var lastAlert: BrightnessAlert?
    /// Lock the Mac the moment a change is detected (nil = off; added later, so optional).
    var lockOnChange: Bool?
}

struct AgentSettings: Codable {
    var brightnessWatch = BrightnessWatch()
    var batteryAlerts = true
    var pushTokens: [String] = []
    /// External monitors are blacked out along with the built-in screen.
    var monitorsDark = false
    /// Brightness (0-1) to give back to monitors that were dimmed, by display UUID.
    var monitorLevels: [String: Float] = [:]
    /// The Mac's own brightness (0-100) before going dark, to give back on Stop.
    var levelBeforeDark: Int?
    /// Sound outputs muted while live control plays on the phone, by device UID.
    var silencedOutputs: [String] = []

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        brightnessWatch = (try? container.decodeIfPresent(BrightnessWatch.self, forKey: .brightnessWatch)) ?? BrightnessWatch()
        batteryAlerts = (try? container.decodeIfPresent(Bool.self, forKey: .batteryAlerts)) ?? true
        pushTokens = (try? container.decodeIfPresent([String].self, forKey: .pushTokens)) ?? []
        monitorsDark = (try? container.decodeIfPresent(Bool.self, forKey: .monitorsDark)) ?? false
        monitorLevels = (try? container.decodeIfPresent([String: Float].self, forKey: .monitorLevels)) ?? [:]
        levelBeforeDark = try? container.decodeIfPresent(Int.self, forKey: .levelBeforeDark)
        silencedOutputs = (try? container.decodeIfPresent([String].self, forKey: .silencedOutputs)) ?? []
    }
}

let settingsURL = supportDir.appendingPathComponent("settings.json")

var settings: AgentSettings = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let data = try? Data(contentsOf: settingsURL),
          let saved = try? decoder.decode(AgentSettings.self, from: data)
    else { return AgentSettings() }
    return saved
}()

func saveSettings() {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(settings) else { return }
    try? data.write(to: settingsURL, options: [.atomic])
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settingsURL.path)
}

func isoString(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

func durationText(minutes: Int) -> String {
    minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
}

// MARK: - Monitor blackout

/// "Go dark" for external monitors, most of which macOS can't dim. Their color table is set to all
/// black, which happens after the picture is composed: the Mac stays awake and unlocked, and apps,
/// screenshots and live control still see the normal screen. Monitors macOS can dim (Apple, some LG)
/// are also turned down to 0. If the agent quits, macOS puts the color tables back by itself.
final class MonitorBlackout {
    private var timer: Timer?
    /// Until then, readings may still be settling after a change or a display waking up.
    private var settlingUntil = Date.distantPast
    private let canDim = displayServices.flatMap { dlsym($0, "DisplayServicesCanChangeBrightness") }
        .map { unsafeBitCast($0, to: (@convention(c) (CGDirectDisplayID) -> Bool).self) }

    /// Call at launch. Carries on with a blackout that was active when the agent last stopped.
    func resume() {
        settlingUntil = Date().addingTimeInterval(4)
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    func start() {
        settings.monitorsDark = true
        settlingUntil = Date().addingTimeInterval(4)
        apply()
        saveSettings()
        log("monitors dark: \(monitors().count)")
    }

    func end() {
        guard settings.monitorsDark else { return }
        settings.monitorsDark = false
        CGDisplayRestoreColorSyncSettings()
        restoreLevels()
        saveSettings()
        log("monitors back on")
    }

    /// The new level (0-100) if someone turned a dimmed monitor back up.
    func raisedLevel() -> Int? {
        guard settings.monitorsDark, Date() > settlingUntil else { return nil }
        return monitors().filter { settings.monitorLevels[uuid($0)] != nil && CGDisplayIsAsleep($0) == 0 }
            .compactMap(level).map { Int(($0 * 100).rounded()) }.filter { $0 >= 2 }.max()
    }

    private func tick() {
        guard settings.monitorsDark else {
            if !settings.monitorLevels.isEmpty, restoreLevels() { saveSettings() }  // one was unplugged; it's back
            return
        }
        if monitors().contains(where: { CGDisplayIsAsleep($0) != 0 }) { settlingUntil = Date().addingTimeInterval(6) }
        let builtInRaised = Date() > settlingUntil && (builtInBrightness() ?? 0) >= 2
        if !settings.brightnessWatch.armed || builtInRaised || raisedLevel() != nil {
            brightnessWatcher.check()  // alert before the evidence is gone
            return end()
        }
        apply()  // waking, reconnecting or Night Shift can bring the picture back
    }

    private func apply() {
        for display in monitors() where CGDisplayIsAsleep(display) == 0 {
            if peakOutput(display) > 0.001 {
                var black: [CGGammaValue] = [0, 0]
                CGSetDisplayTransferByTable(display, 2, &black, &black, &black)
            }
            guard canDim?(display) == true, let current = level(display), current > 0.005 else { continue }
            let id = uuid(display)
            if settings.monitorLevels[id] == nil {
                settings.monitorLevels[id] = current
                saveSettings()
            }
            _ = brightnessSetter?(display, 0)
        }
    }

    /// Returns true if anything was restored. Unplugged monitors keep their entry for later.
    @discardableResult
    private func restoreLevels() -> Bool {
        var restored = false
        for display in monitors() {
            guard let saved = settings.monitorLevels[uuid(display)], brightnessSetter?(display, saved) == 0 else { continue }
            settings.monitorLevels[uuid(display)] = nil
            restored = true
        }
        return restored
    }

    private func monitors() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        return ids.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 }
    }

    private func level(_ display: CGDirectDisplayID) -> Float? {
        var value: Float = -1
        guard let get = brightnessGetter, get(display, &value) == 0, value >= 0, value <= 1 else { return nil }
        return value
    }

    private func peakOutput(_ display: CGDirectDisplayID) -> Float {
        var red = [CGGammaValue](repeating: 0, count: 256), green = red, blue = red
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(display, 256, &red, &green, &blue, &count) == .success else { return 1 }
        return (red + green + blue).max() ?? 1
    }

    private func uuid(_ display: CGDirectDisplayID) -> String {
        guard let id = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else { return "\(display)" }
        return CFUUIDCreateString(nil, id) as String
    }
}

let monitorBlackout = MonitorBlackout()

// MARK: - Brightness watcher

/// While armed, checks the built-in panel every second. A change only counts when someone used
/// the Mac's keyboard, trackpad or mouse in the last 30 seconds: that filters out automatic
/// brightness, idle dimming and changes made from the phone, but catches brightness keys and
/// Control Center (both are local input).
/// Unlocking the Mac in person ends the watch: whoever did it knows the password, so it's the owner.
final class BrightnessWatcher {
    private var timer: Timer?
    private var wasLocked = false
    private var lastAlertAt = Date.distantPast
    private var alertInFlight = false

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.check() }
    }

    /// Call after the phone changes brightness so that change never alerts.
    func rebaseline(to level: Int? = nil) {
        guard settings.brightnessWatch.armed, let level = level ?? builtInBrightness() else { return }
        settings.brightnessWatch.baseline = level
        saveSettings()
    }

    /// Ends the watch. `restore` also brings the Mac's own screen back if it's dark.
    func stop(restore: Bool) {
        settings.brightnessWatch.armed = false
        // Disarmed first, so bringing the screen back never alerts.
        if settings.monitorsDark || restore,
           let current = builtInBrightness(requireAwake: false), current < 2 {
            let level = settings.levelBeforeDark ?? 50
            if setBrightness(Double(level)) { log("brightness back to \(level)%") }
        }
        settings.levelBeforeDark = nil
        monitorBlackout.end()
        saveSettings()
    }

    /// Runs before looking at the brightness, so a change right after unlocking never alerts.
    private func stopIfUnlocked() {
        let locked = isScreenLocked()
        defer { wasLocked = locked }
        guard wasLocked, !locked, settings.brightnessWatch.armed else { return }
        guard Date().timeIntervalSince(lastRemoteInputAt) > 30 else {
            return log("brightness watch: unlocked from the phone, still watching")
        }
        log("brightness watch off: the Mac was unlocked")
        stop(restore: settings.levelBeforeDark != nil)
    }

    func check() {
        stopIfUnlocked()
        let watch = settings.brightnessWatch
        guard watch.armed, !alertInFlight,
              Date().timeIntervalSince(lastAlertAt) >= 60,
              (idleSeconds() ?? 0) <= 30
        else { return }
        let builtIn = builtInBrightness()
        let monitor = monitorBlackout.raisedLevel()
        let current: Int
        if let builtIn, abs(builtIn - watch.baseline) >= 2 { current = builtIn }
        else if let monitor { current = monitor }
        else { return }
        let changedMonitor = current != builtIn

        alertInFlight = true
        let detectedAt = Date()
        let frontApp = NSWorkspace.shared.frontmostApplication?.localizedName
        let macWasLocked = isScreenLocked()
        // Lock first, before anything else, when asked to.
        let lockedByWatch = watch.lockOnChange == true && !macWasLocked && lockScreen()
        if lockedByWatch { log("brightness watch: locked the Mac") }

        // Let the change settle (keys animate) so the alert reports where it ended up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            let final = changedMonitor ? current : builtInBrightness() ?? current
            let from = settings.brightnessWatch.baseline
            if !changedMonitor { settings.brightnessWatch.baseline = final }
            settings.brightnessWatch.lastAlert = BrightnessAlert(from: from, to: final, at: detectedAt)
            saveSettings()
            self.lastAlertAt = detectedAt

            let time = DateFormatter.localizedString(from: detectedAt, dateStyle: .none, timeStyle: .short)
            var details = ["Someone at \(Host.current().localizedName ?? "the Mac") changed the screen brightness from \(from)% to \(final)% at \(time)."]
            if let frontApp { details.append("Front app: \(frontApp).") }
            if lockedByWatch {
                details.append("Mac Remote locked the Mac. Unlocking it ends the watch.")
            } else {
                details.append(macWasLocked || isScreenLocked() ? "The Mac is locked." : "The Mac is unlocked.")
            }
            let title = lockedByWatch ? "Mac locked: brightness changed to \(final)%" : "Mac brightness changed to \(final)%"
            log("brightness watch: \(from)% -> \(final)%")

            let finish: (Data?) -> Void = { photo in
                if settings.brightnessWatch.attachPhoto, photo == nil {
                    details.append("(No webcam photo: Camera permission is off or the camera is busy.)")
                }
                let event = AlertEvent(id: UUID().uuidString, at: detectedAt, from: from, to: final,
                                       frontApp: frontApp, macWasLocked: macWasLocked,
                                       lockedByWatch: lockedByWatch, hasPhoto: false)
                recordAlertEvent(event, photo: photo)
                sendPhoneAlert(title: title, body: details.joined(separator: " "),
                               eventID: event.id, hasPhoto: photo != nil) { _ in
                    self.alertInFlight = false
                }
            }
            if settings.brightnessWatch.attachPhoto { cameraSnapshot(completion: finish) } else { finish(nil) }
        }
    }
}

let brightnessWatcher = BrightnessWatcher()

// MARK: - Battery alerts

final class BatteryMonitor {
    private var timer: Timer?
    private var lowAlerted: Set<Int> = []
    private var sawCharging = false
    private var fullAlerted = false

    func start() {
        check()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.check() }
    }

    private func check() {
        guard let battery = batteryInfo() else { return }
        let percent = battery["percent"] as? Int ?? 100
        let onAC = battery["onAC"] as? Bool ?? false
        let charging = battery["charging"] as? Bool ?? false
        let charged = battery["charged"] as? Bool ?? false
        let minutes = battery["minutesRemaining"] as? Int
        let name = Host.current().localizedName ?? "Your Mac"

        if onAC {
            lowAlerted.removeAll()
        } else {
            sawCharging = false
            fullAlerted = false
            let crossed = [20, 10].filter { percent <= $0 && !lowAlerted.contains($0) }
            if let threshold = crossed.min() {
                lowAlerted.formUnion(crossed)
                if settings.batteryAlerts {
                    let left = minutes.map { " About \(durationText(minutes: $0)) left." } ?? ""
                    sendPhoneAlert(title: "Mac battery at \(percent)%",
                                   body: "\(name) is at \(percent)% and not plugged in.\(left)")
                }
                log("battery low alert at \(percent)% (threshold \(threshold))")
            }
        }

        if charging { sawCharging = true }
        if onAC, charged, sawCharging, !fullAlerted {
            fullAlerted = true
            sawCharging = false
            if settings.batteryAlerts {
                sendPhoneAlert(title: "Mac finished charging",
                               body: "\(name) is charged to \(percent)%.")
            }
            log("battery charged alert at \(percent)%")
        }
    }
}

let batteryMonitor = BatteryMonitor()

// MARK: - Now Playing

/// MediaRemote only answers Apple-allowlisted processes, so this runs /usr/bin/perl (allowlisted)
/// to load libnowplaying.dylib from the app bundle and print one JSON line.
final class NowPlaying {
    private(set) var latest: [String: Any] = [:]
    private(set) var fetchedAt = Date.distantPast
    private var waiting: [([String: Any]) -> Void] = []

    private static let script = """
        use DynaLoader; my $lib = DynaLoader::dl_load_file($ARGV[0]) or die DynaLoader::dl_error();
        my $sym = DynaLoader::dl_find_symbol($lib, "np_print") or die "np_print missing";
        DynaLoader::dl_install_xsub("main::np_print", $sym); np_print();
        """

    /// Fetches fresh info. The completion's dictionary includes base64 "artwork" when available.
    func fetch(_ completion: @escaping ([String: Any]) -> Void) {
        waiting.append(completion)
        guard waiting.count == 1 else { return }
        guard let library = Bundle.main.path(forResource: "libnowplaying", ofType: "dylib") else {
            return finish(["error": "Now Playing helper is missing. Rerun mac-agent/install.sh."])
        }
        runProcess("/usr/bin/perl", ["-e", Self.script, library], timeout: 6) { [weak self] _, output in
            let line = output.split(separator: "\n").last(where: { $0.hasPrefix("{") }).map(String.init) ?? ""
            let json = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
            self?.finish(json ?? ["error": "Couldn't read Now Playing."])
        }
    }

    private func finish(_ info: [String: Any]) {
        if info["error"] == nil {
            var light = info
            light["artwork"] = nil
            latest = light
            fetchedAt = Date()
        }
        let callbacks = waiting
        waiting = []
        for callback in callbacks { callback(info) }
    }
}

let nowPlaying = NowPlaying()

// MARK: - Status

func status() -> [String: Any] {
    let volume = volumeState()
    var payload: [String: Any] = [
        "name": Host.current().localizedName ?? "Mac",
        "muted": volume.muted && !outputSilencer.isSilencingOutput,
        "locked": isScreenLocked(),
        "timestamp": ISO8601DateFormatter().string(from: Date()),
        "uptimeSeconds": Int(ProcessInfo.processInfo.systemUptime),
        "keepAwake": keepAwakeAssertion != nil,
        "cameraActive": camera.isActive,
        "permissions": permissions(),
    ]
    if let v = volume.volume { payload["volume"] = v }
    if let b = brightness() { payload["brightness"] = b }
    let watch = settings.brightnessWatch
    var watchInfo: [String: Any] = ["armed": watch.armed, "baseline": watch.baseline, "attachPhoto": watch.attachPhoto,
                                    "lockOnChange": watch.lockOnChange ?? false, "alertCount": alertEvents.count]
    if let since = watch.since { watchInfo["since"] = isoString(since) }
    if let alert = watch.lastAlert {
        watchInfo["lastAlert"] = ["from": alert.from, "to": alert.to, "at": isoString(alert.at)]
    }
    payload["brightnessWatch"] = watchInfo
    payload["batteryAlerts"] = settings.batteryAlerts
    payload["phoneAlerts"] = push.isConfigured && !settings.pushTokens.isEmpty
    payload["pushDevices"] = settings.pushTokens.count
    if !nowPlaying.latest.isEmpty { payload["nowPlaying"] = nowPlaying.latest }
    if Date().timeIntervalSince(nowPlaying.fetchedAt) > 3 { nowPlaying.fetch { _ in } }
    if let b = batteryInfo() { payload["battery"] = b }
    if let idle = idleSeconds() { payload["idleSeconds"] = idle }
    if let app = NSWorkspace.shared.frontmostApplication?.localizedName { payload["frontApp"] = app }
    if let wifi = wifiName() { payload["wifi"] = wifi }
    if let disk = diskSpace() {
        payload["diskFreeBytes"] = disk.free
        payload["diskTotalBytes"] = disk.total
    }
    return payload
}

func capabilities() -> [String: Any] {
    [
        "protocolVersion": 2,
        "remoteControl": [
            "screenStream": true,
            "pointer": true,
            "scroll": true,
            "keyboard": true,
            "textInput": true,
            "accessibilityGranted": CGPreflightPostEventAccess(),
            "screenRecordingGranted": CGPreflightScreenCaptureAccess(),
        ],
        "clipboard": [
            "readWriteText": true,
            "revisionPolling": true,
            "revision": NSPasteboard.general.changeCount,
        ],
        "secureAuthentication": [
            "passkeys": [
                "supported": false,
                "mode": "local-only",
                "handoffSupported": false,
                "reason": "Touch ID, Secure Enclave, and WebAuthn/passkey ceremonies require local user presence and cannot be proxied through CGEvent or macremoted.",
            ],
            "touchID": [
                "supported": false,
                "mode": "local-only",
                "reason": "Biometric approval must be completed on the Mac by the user.",
            ],
        ],
    ]
}

func clipboardSnapshot(since: Int?) -> [String: Any] {
    let pasteboard = NSPasteboard.general
    let revision = pasteboard.changeCount
    let text = pasteboard.string(forType: .string)
    let changed = since.map { $0 != revision } ?? true
    var payload: [String: Any] = [
        "revision": revision,
        "changed": changed,
        "hasText": text != nil,
        "timestamp": ISO8601DateFormatter().string(from: Date()),
    ]
    if since == nil || changed {
        payload["text"] = text ?? ""
    }
    return payload
}

// MARK: - HTTP

struct Request {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    var body = Data()

    var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    }
}

func parseHead(_ data: Data) -> Request? {
    guard let text = String(data: data, encoding: .utf8) else { return nil }
    var lines = text.components(separatedBy: "\r\n")
    let requestLine = lines.removeFirst().split(separator: " ")
    guard requestLine.count >= 2 else { return nil }

    var headers: [String: String] = [:]
    for line in lines where !line.isEmpty {
        guard let colon = line.firstIndex(of: ":") else { continue }
        let name = line[..<colon].lowercased()
        headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }

    let components = URLComponents(string: String(requestLine[1]))
    var query: [String: String] = [:]
    for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
    return Request(
        method: String(requestLine[0]).uppercased(),
        path: components?.path ?? "/",
        query: query,
        headers: headers)
}

let reasonPhrases = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
                     405: "Method Not Allowed", 413: "Payload Too Large", 500: "Internal Server Error",
                     503: "Service Unavailable"]

func httpResponse(_ code: Int, json: Any) -> Data {
    let body = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data("{}".utf8)
    return httpResponse(code, body: body, contentType: "application/json")
}

func httpResponse(_ code: Int, body: Data, contentType: String) -> Data {
    var head = "HTTP/1.1 \(code) \(reasonPhrases[code] ?? "Error")\r\n"
    head += "Content-Type: \(contentType)\r\n"
    head += "Content-Length: \(body.count)\r\n"
    head += "Cache-Control: no-store\r\n"
    head += "Connection: close\r\n\r\n"
    return Data(head.utf8) + body
}

func remoteIP(_ connection: NWConnection) -> String? {
    guard case .hostPort(let host, _) = connection.endpoint else { return nil }
    switch host {
    case .ipv4(let address): return "\(address)"
    case .ipv6(let address): return "\(address)".split(separator: "%").first.map(String.init)
    default: return nil
    }
}

final class StreamState {
    let started = Date()
    var sendingSince: Date?
}

final class Server {
    let token: String
    private(set) var config: AgentConfig
    var listeners: [String: NWListener] = [:]
    var connections: [ObjectIdentifier: NWConnection] = [:]
    var cleanups: [ObjectIdentifier: () -> Void] = [:]
    var remoteSession: RemoteSession?

    static let getRoutes: Set = ["/status", "/capabilities", "/nowplaying", "/alerts/photo", "/alerts/history", "/clipboard", "/shortcuts", "/screenshot", "/camera/stream", "/remote/stream", "/remote/session"]
    static let postRoutes: Set = ["/lock", "/volume/up", "/volume/down", "/volume/set", "/mute",
                                  "/brightness/up", "/brightness/down", "/brightness/set", "/brightness/watch",
                                  "/alerts/battery", "/alerts/test", "/alerts/clear", "/push/register", "/power/sleep", "/power/restart", "/power/shutdown",
                                  "/media/playpause", "/media/next", "/media/previous", "/keepawake",
                                  "/display/off", "/display/on", "/sound", "/say", "/clipboard", "/open", "/shortcuts/run",
                                  "/permissions/request", "/remote/input"]

    init(token: String, config: AgentConfig) {
        self.token = token
        self.config = config
    }

    func start() {
        for address in config.bindAddresses { listen(on: address) }
    }

    /// Switches to new addresses and allowed phones without a restart.
    func apply(_ new: AgentConfig) {
        config = new
        for (address, listener) in listeners where !new.bindAddresses.contains(address) {
            listeners[address] = nil
            listener.cancel()
        }
        for address in new.bindAddresses where listeners[address] == nil { listen(on: address) }
        for connection in connections.values where !new.allowedPeers.contains(remoteIP(connection) ?? "") { connection.cancel() }
    }

    /// Binds one address. The Tailscale IP may not exist yet (Tailscale starting, or
    /// reconnecting), so failures retry instead of exiting.
    func listen(on address: String) {
        guard let ip = IPv4Address(address) else { return log("bad bind address \(address)") }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true  // input and video frames go out immediately
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: NWEndpoint.Port(rawValue: listenPort)!)
        let retry = { [weak self] in
            self?.listeners[address]?.cancel()
            self?.listeners[address] = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                guard let self, self.listeners[address] == nil, self.config.bindAddresses.contains(address) else { return }
                self.listen(on: address)
            }
        }
        guard let listener = try? NWListener(using: parameters) else { return retry() }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: log("listening on \(address):\(listenPort)")
            case .failed(let error): log("listener \(address) failed: \(error); retrying"); retry()
            case .waiting(let error): log("listener \(address) waiting: \(error); retrying"); retry()
            default: break
            }
        }
        listeners[address] = listener
        listener.start(queue: .main)
    }

    func accept(_ connection: NWConnection) {
        guard let peer = remoteIP(connection), config.allowedPeers.contains(peer) else {
            log("rejected connection from \(remoteIP(connection) ?? "?")")
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.connections[id] = nil
                self?.cleanups.removeValue(forKey: id)?()
            default: break
            }
        }
        connection.start(queue: .main)
        receive(connection, buffer: Data())
    }

    func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if done || error != nil || buffer.count > 32_768 { connection.cancel() }
                else { self.receive(connection, buffer: buffer) }
                return
            }
            guard var request = parseHead(buffer[buffer.startIndex..<headerEnd.lowerBound]) else {
                return self.reply(connection, httpResponse(400, json: ["error": "bad request"]))
            }
            let length = Int(request.headers["content-length"] ?? "0") ?? 0
            guard length >= 0, length <= maxBodyBytes else {
                return self.reply(connection, httpResponse(413, json: ["error": "body too large"]))
            }
            let bodyStart = headerEnd.upperBound
            if buffer.endIndex - bodyStart >= length {
                request.body = Data(buffer[bodyStart..<(bodyStart + length)])
                self.handle(request, on: connection)
            } else if done || error != nil {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    func reply(_ connection: NWConnection, _ response: Data) {
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }

    func handle(_ request: Request, on connection: NWConnection) {
        let send: (Data) -> Void = { response in self.reply(connection, response) }
        let fail: (Int, String) -> Void = { code, message in send(httpResponse(code, json: ["error": message])) }
        let sendStatus: () -> Void = { send(httpResponse(200, json: status())) }
        let peer = remoteIP(connection) ?? "?"

        if request.method == "GET", request.path == "/health" {
            return send(httpResponse(200, body: Data("ok\n".utf8), contentType: "text/plain"))
        }
        let auth = request.headers["authorization"] ?? ""
        guard auth.hasPrefix("Bearer "), constantTimeEquals(String(auth.dropFirst(7)), token) else {
            log("401 \(request.method) \(request.path) from \(peer)")
            return fail(401, "unauthorized")
        }
        let isGet = request.method == "GET" && Self.getRoutes.contains(request.path)
        let isPost = request.method == "POST" && Self.postRoutes.contains(request.path)
        guard isGet || isPost else {
            let known = Self.getRoutes.contains(request.path) || Self.postRoutes.contains(request.path)
            return fail(known ? 405 : 404, known ? "wrong method" : "not found")
        }
        let quietPaths: Set = ["/status", "/nowplaying", "/alerts/history", "/clipboard"]
        if !quietPaths.contains(request.path) || request.method != "GET" { log("\(request.method) \(request.path) from \(peer)") }

        switch (request.method, request.path) {
        case ("GET", "/status"):
            sendStatus()
        case ("GET", "/capabilities"):
            send(httpResponse(200, json: capabilities()))

        case ("POST", "/lock"):
            guard lockScreen() else { return fail(500, "lock unavailable") }
            // Give loginwindow a moment so the reported state reflects the lock.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                var payload = status()
                payload["locked"] = true
                send(httpResponse(200, json: payload))
            }
        case ("POST", "/volume/up"):
            setVolume(Double(volumeState().volume ?? 0) + volumeStep)
            sendStatus()
        case ("POST", "/volume/down"):
            setVolume(Double(volumeState().volume ?? 0) - volumeStep)
            sendStatus()
        case ("POST", "/volume/set"):
            guard let level = request.query["level"].flatMap(Double.init) else {
                return fail(400, "level=0..100 required")
            }
            setVolume(level)
            sendStatus()
        case ("POST", "/mute"):
            if outputSilencer.isSilencingOutput { outputSilencer.keepMuted() } else { toggleMute() }
            sendStatus()

        case ("POST", "/brightness/up"), ("POST", "/brightness/down"), ("POST", "/brightness/set"):
            guard let current = brightness() else {
                return fail(503, "This Mac's display doesn't support brightness control.")
            }
            let target: Double
            switch request.path {
            case "/brightness/up": target = Double(current) + volumeStep
            case "/brightness/down": target = Double(current) - volumeStep
            default:
                guard let level = request.query["level"].flatMap(Double.init), level.isFinite else {
                    return fail(400, "level=0..100 required")
                }
                target = level
            }
            guard setBrightness(target) else { return fail(500, "Couldn't change brightness.") }
            // A change made from the phone is never "someone at the Mac".
            brightnessWatcher.rebaseline(to: Int(min(max(target, 0), 100).rounded()))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { brightnessWatcher.rebaseline() }
            sendStatus()

        case ("POST", "/brightness/watch"):
            let json = request.json
            if let attach = json["attachPhoto"] as? Bool { settings.brightnessWatch.attachPhoto = attach }
            if let lock = json["lockOnChange"] as? Bool { settings.brightnessWatch.lockOnChange = lock }
            if let on = json["on"] as? Bool {
                if on {
                    // Optional one-tap "dim and watch": set the level first, then watch from it.
                    if let target = (json["level"] as? NSNumber)?.doubleValue, target.isFinite {
                        let before = builtInBrightness(requireAwake: false)
                        guard before != nil, setBrightness(target) else {
                            return fail(409, "Couldn't set the built-in screen's brightness (is the lid closed?).")
                        }
                        // Already dark: keep what was saved the first time.
                        if target < 2, let before, before >= 2 { settings.levelBeforeDark = before }
                    }
                    // The panel may be asleep while armed; its saved level is still the baseline.
                    guard var level = builtInBrightness(requireAwake: false) else {
                        return fail(409, "The Mac's lid is closed, so there's no built-in screen to watch.")
                    }
                    if let target = (json["level"] as? NSNumber)?.doubleValue, target.isFinite {
                        level = Int(min(max(target, 0), 100).rounded())
                    }
                    settings.brightnessWatch.armed = true
                    settings.brightnessWatch.baseline = level
                    settings.brightnessWatch.since = Date()
                    settings.brightnessWatch.lastAlert = nil
                    log("brightness watch armed at \(level)%")
                    if level == 0, json["level"] != nil { monitorBlackout.start() }
                } else {
                    log("brightness watch off")
                    brightnessWatcher.stop(restore: json["restore"] as? Bool == true)
                }
            }
            saveSettings()
            sendStatus()

        case ("POST", "/alerts/battery"):
            settings.batteryAlerts = request.query["on"].map { $0 == "1" || $0 == "true" } ?? !settings.batteryAlerts
            saveSettings()
            sendStatus()
        case ("POST", "/alerts/test"):
            sendPhoneAlert(title: "Mac Remote test",
                           body: "Alerts from \(Host.current().localizedName ?? "your Mac") reach this phone.") { error in
                if let error { return fail(502, error) }
                send(httpResponse(200, json: ["ok": true]))
            }

        case ("POST", "/push/register"):
            guard let token = request.json["token"] as? String,
                  token.count >= 32, token.count <= 200, token.allSatisfy(\.isHexDigit)
            else { return fail(400, "a hex device token is required") }
            if !settings.pushTokens.contains(token) {
                settings.pushTokens.append(token)
                if settings.pushTokens.count > 5 { settings.pushTokens.removeFirst(settings.pushTokens.count - 5) }
                saveSettings()
                log("push: registered device …\(token.suffix(6))")
            }
            send(httpResponse(200, json: ["ok": true, "configured": push.isConfigured]))
        case ("GET", "/alerts/photo"):
            guard let id = request.query["id"], isSafeAlertID(id),
                  let photo = try? Data(contentsOf: alertPhotoURL(id))
            else { return fail(404, "That photo was deleted or has expired.") }
            send(httpResponse(200, body: photo, contentType: "image/jpeg"))
        case ("GET", "/alerts/history"):
            pruneAlertEvents()
            send(httpResponse(200, json: ["events": alertEvents.map(alertEventJSON)]))
        case ("POST", "/alerts/clear"):
            let id = request.json["id"] as? String
            if let id, !isSafeAlertID(id) { return fail(400, "bad id") }
            deleteAlertEvents(id: id)
            send(httpResponse(200, json: ["ok": true, "count": alertEvents.count]))

        case ("GET", "/nowplaying"):
            nowPlaying.fetch { info in
                if let error = info["error"] as? String { return fail(500, error) }
                send(httpResponse(200, json: info))
            }

        case ("POST", "/power/sleep"), ("POST", "/power/restart"), ("POST", "/power/shutdown"):
            // Reply first: the Mac goes away right after.
            send(httpResponse(200, json: ["ok": true]))
            let path = request.path
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                switch path {
                case "/power/sleep":
                    runProcess("/usr/bin/pmset", ["sleepnow"]) { _, _ in }
                case "/power/restart":
                    appleScript("tell application \"loginwindow\" to «event aevtrrst»")
                default:
                    appleScript("tell application \"loginwindow\" to «event aevtshut»")
                }
            }

        case ("POST", "/media/playpause"), ("POST", "/media/next"), ("POST", "/media/previous"):
            let key: MediaKey = request.path.hasSuffix("next") ? .next
                : request.path.hasSuffix("previous") ? .previous : .playPause
            guard press(key) else {
                return fail(403, "Media keys need Accessibility for \(agentName). On the Mac: System Settings → Privacy & Security → Accessibility.")
            }
            sendStatus()

        case ("POST", "/keepawake"):
            let on = request.query["on"].map { $0 == "1" || $0 == "true" } ?? (keepAwakeAssertion == nil)
            setKeepAwake(on)
            sendStatus()
        case ("POST", "/display/off"):
            runProcess("/usr/bin/pmset", ["displaysleepnow"]) { _, _ in sendStatus() }
        case ("POST", "/display/on"):
            wakeDisplay { success in
                if success {
                    sendStatus()
                } else {
                    fail(500, "Could not wake the display.")
                }
            }
        case ("POST", "/sound"):
            playFindSound()
            sendStatus()
        case ("POST", "/say"):
            guard let text = request.json["text"] as? String, !text.isEmpty else { return fail(400, "text required") }
            runProcess("/usr/bin/say", [String(text.prefix(1000))], timeout: 120) { _, _ in }
            send(httpResponse(200, json: ["ok": true]))

        case ("GET", "/clipboard"):
            let revision = request.query["since"].flatMap(Int.init)
            send(httpResponse(200, json: clipboardSnapshot(since: revision)))
        case ("POST", "/clipboard"):
            guard let text = request.json["text"] as? String else { return fail(400, "text required") }
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(text, forType: .string) else {
                return fail(500, "Mac could not write the clipboard.")
            }
            send(httpResponse(200, json: ["ok": true, "revision": NSPasteboard.general.changeCount]))
        case ("POST", "/open"):
            guard let raw = request.json["url"] as? String, let url = URL(string: raw),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            else { return fail(400, "an http(s) url is required") }
            NSWorkspace.shared.open(url)
            send(httpResponse(200, json: ["ok": true]))

        case ("GET", "/shortcuts"):
            runProcess("/usr/bin/shortcuts", ["list"]) { code, output in
                guard code == 0 else { return fail(500, output.isEmpty ? "Couldn't list Shortcuts." : output) }
                let names = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                send(httpResponse(200, json: ["shortcuts": names]))
            }
        case ("POST", "/shortcuts/run"):
            guard let name = request.json["name"] as? String, !name.isEmpty else { return fail(400, "name required") }
            runProcess("/usr/bin/shortcuts", ["run", name], timeout: 25) { code, output in
                guard code == 0 else {
                    return fail(500, output.isEmpty ? "Shortcut failed or took longer than 25 seconds." : output)
                }
                send(httpResponse(200, json: ["ok": true, "output": output]))
            }

        case ("GET", "/screenshot"):
            Task {
                do {
                    let jpeg = try await captureScreenshot()
                    send(httpResponse(200, body: jpeg, contentType: "image/jpeg"))
                } catch {
                    fail(500, error.localizedDescription)
                }
            }
        case ("GET", "/camera/stream"):
            streamCamera(to: connection, fail: fail)

        case ("GET", "/remote/stream"):
            streamScreen(to: connection, fail: fail)

        case ("GET", "/remote/session"):
            guard CGPreflightScreenCaptureAccess() else {
                return fail(503, "Screen Recording is off for \(agentName). On the Mac: System Settings → Privacy & Security → Screen & System Audio Recording.")
            }
            remoteSession?.finish(notice: "replaced", message: "Live control was opened somewhere else.")
            let maxWidth = min(max(request.query["maxWidth"].flatMap(Double.init) ?? 2560, 640), 3840)
            var session: RemoteSession!
            session = RemoteSession(connection: connection, maxWidth: maxWidth,
                                    sound: request.query["sound"].flatMap(SoundMode.init)) { [weak self, weak connection] in
                if let connection { self?.cleanups[ObjectIdentifier(connection)] = nil }
                if self?.remoteSession === session { self?.remoteSession = nil }
                session = nil
            }
            remoteSession = session
            cleanups[ObjectIdentifier(connection)] = { [weak session] in session?.end() }
            session.start()

        case ("POST", "/remote/input"):
            guard let error = postRemoteInput(request.json) else {
                send(httpResponse(200, json: ["ok": true]))
                return
            }
            fail(error.hasPrefix("Input control needs") ? 403 : 400, error)

        case ("POST", "/permissions/request"):
            requestPermissions()
            sendStatus()

        default:
            fail(404, "not found")
        }
    }

    /// Multipart-style JPEG stream. Frames are skipped while the previous one is still
    /// sending; a send stuck for 10s (phone gone) or 15 minutes total ends the stream.
    func streamCamera(to connection: NWConnection, fail: @escaping (Int, String) -> Void) {
        camera.ensureRunning { [weak self] error in
            guard let self else { return }
            if let error { return fail(503, error) }
            // Not multipart/x-mixed-replace: iOS URLSession splits that type into parts itself and
            // strips the part headers. A custom type reaches the app's parser byte-for-byte.
            let header = "HTTP/1.1 200 OK\r\nContent-Type: application/x-macremote-mjpeg\r\n"
                + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })

            let id = UUID()
            let state = StreamState()
            let end = {
                camera.unsubscribe(id)
                connection.cancel()
            }
            self.cleanups[ObjectIdentifier(connection)] = { camera.unsubscribe(id) }
            camera.subscribe(id) { jpeg in
                let now = Date()
                if let since = state.sendingSince {
                    if now.timeIntervalSince(since) > 10 { end() }
                    return
                }
                if now.timeIntervalSince(state.started) > 15 * 60 { return end() }
                state.sendingSince = now
                var part = Data("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8)
                part.append(jpeg)
                part.append(Data("\r\n".utf8))
                connection.send(content: part, completion: .contentProcessed { error in
                    DispatchQueue.main.async {
                        if error != nil { end() } else { state.sendingSince = nil }
                    }
                })
            }
        }
    }

    func streamScreen(to connection: NWConnection, fail: @escaping (Int, String) -> Void) {
        screenStream.ensureRunning { [weak self] error in
            guard let self else { return }
            if let error { return fail(503, error) }
            let header = "HTTP/1.1 200 OK\r\nContent-Type: application/x-macremote-mjpeg\r\n"
                + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })

            let id = UUID()
            let state = StreamState()
            let end = {
                screenStream.unsubscribe(id)
                connection.cancel()
            }
            self.cleanups[ObjectIdentifier(connection)] = { screenStream.unsubscribe(id) }
            screenStream.subscribe(id) { jpeg in
                let now = Date()
                if let since = state.sendingSince {
                    if now.timeIntervalSince(since) > 10 { end() }
                    return
                }
                if now.timeIntervalSince(state.started) > 15 * 60 { return end() }
                state.sendingSince = now
                var part = Data("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8)
                part.append(jpeg)
                part.append(Data("\r\n".utf8))
                connection.send(content: part, completion: .contentProcessed { error in
                    DispatchQueue.main.async {
                        if error != nil { end() } else { state.sendingSince = nil }
                    }
                })
            }
        }
    }
}

// MARK: - Main

NSApplication.shared.setActivationPolicy(.prohibited)

if CommandLine.arguments.contains("--selftest") {
    print("lock function resolved:", resolveLockFunction() != nil)
    print("brightness:", brightness().map(String.init) ?? "unsupported")
    print("status:", status())
    exit(0)
}

func startServices(_ server: Server) {
    server.start()
    brightnessWatcher.start()
    monitorBlackout.resume()
    outputSilencer.resume()
    batteryMonitor.start()
    log("phone alerts: \(push.isConfigured ? "APNs, \(settings.pushTokens.count) device(s)" : "off (no apns.json/apns.p8)")")
}

#if STANDALONE
MainActor.assumeIsolated { runMacApp() }
#else
let server = Server(token: loadToken(), config: loadConfig())
startServices(server)
RunLoop.main.run()
#endif
