import Foundation
import CryptoKit
import Security
import NIOCore
import NIOPosix
import NIOSSH

/// An optional per-computer key created on this phone. Only the public half is shared.
enum PhoneSSHKey {
    #if DEBUG
    /// A paired Mac may request a public key for one built-in profile at launch.
    /// This provision step never initiates a connection or exports a private key.
    static func prepareForDevelopmentInstall() {
        let environment = ProcessInfo.processInfo.environment
        guard let id = environment["MACREMOTE_PREPARE_SSH_PROFILE"],
              let user = environment["MACREMOTE_PREPARE_SSH_USER"], !user.isEmpty,
              let port = Int(environment["MACREMOTE_PREPARE_SSH_PORT"] ?? "22"),
              (1...65535).contains(port),
              id.range(of: #"^[a-z0-9-]+$"#, options: .regularExpression) != nil,
              let profile = RemoteConfig.profiles.first(where: { $0.id == id }) else { return }
        let path = URL.cachesDirectory.appendingPathComponent("ssh-\(id).pub")
        do {
            let account = "\(user)@\(profile.host):\(port)"
            guard let identity = try key(for: account, create: true) else { return }
            let text = String(openSSHPublicKey: identity.publicKey) + " MacRemote\n"
            try Data(text.utf8).write(to: path, options: .atomic)
        } catch {
            NSLog("Mac Remote public key setup failed (%ld)", (error as NSError).code)
        }
    }
    #endif

    static func key(for account: String, create: Bool) throws -> NIOSSHPrivateKey? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "MacRemote.SSH.DeviceKey",
            kSecAttrAccount: account, kSecUseDataProtectionKeychain: true
        ]
        var result: CFTypeRef?
        var read = query
        read[kSecReturnData] = true
        let status = SecItemCopyMatching(read as CFDictionary, &result)
        if status == errSecSuccess, let bytes = result as? Data {
            return try NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey(rawRepresentation: bytes))
        }
        guard status == errSecItemNotFound else { throw SSHFailure.keychain }
        guard create else { return nil }
        let key = Curve25519.Signing.PrivateKey()
        var write = query
        write[kSecValueData] = key.rawRepresentation
        write[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(write as CFDictionary, nil) == errSecSuccess else { throw SSHFailure.keychain }
        return NIOSSHPrivateKey(ed25519Key: key)
    }
}

enum SSHFailure: LocalizedError {
    case identity, passwordRejected, keyRejected, keyOnly, unsupported, keychain, shell, transport, timeout, overflow

    var errorDescription: String? {
        switch self {
        case .identity: "The SSH host key doesn’t match the paired computer. Check the host and port."
        case .passwordRejected: "The server rejected the Linux username or password. Check the account and enter its password again."
        case .keyRejected: "This iPhone key wasn’t accepted. Check the SSH username and make sure the phone’s public key is authorized on that account."
        case .keyOnly: "This server requires an SSH key. Select iPhone Key instead of entering a password."
        case .unsupported: "This SSH server doesn’t accept the selected sign-in method."
        case .keychain: "Couldn’t access the SSH key on this iPhone."
        case .shell: "The server declined an interactive terminal."
        case .transport: "Couldn’t connect to SSH. Check Tailscale, the port and the SSH service."
        case .timeout: "SSH didn’t respond in time."
        case .overflow: "Terminal output exceeded the display buffer. The connection was closed."
        }
    }
}

private final class SSHLoginDelegate: NIOSSHClientServerAuthenticationDelegate, NIOSSHClientUserAuthenticationDelegate {
    let keys: Set<NIOSSHPublicKey>
    private var offer: NIOSSHUserAuthenticationOffer?
    private let passwordLogin: Bool

    init(keys: Set<NIOSSHPublicKey>, user: String, method: NIOSSHUserAuthenticationOffer.Offer) {
        self.keys = keys
        if case .password = method { passwordLogin = true } else { passwordLogin = false }
        offer = .init(username: user, serviceName: "", offer: method)
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise promise: EventLoopPromise<Void>) {
        guard keys.contains(hostKey) else { return promise.fail(SSHFailure.identity) }
        promise.succeed(())
    }

    func nextAuthenticationType(availableMethods methods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise promise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard let offer else {
            if passwordLogin && !methods.contains(.password) && methods.contains(.publicKey) {
                return promise.fail(SSHFailure.keyOnly)
            }
            return promise.fail(passwordLogin ? SSHFailure.passwordRejected : SSHFailure.keyRejected)
        }
        self.offer = nil
        switch offer.offer {
        case .password where methods.contains(.password), .privateKey where methods.contains(.publicKey):
            promise.succeed(offer)
        default:
            promise.fail(SSHFailure.unsupported)
        }
    }
}

/// One event loop sequences SSH requests, keystrokes and terminal size changes.
final class SSHSession: @unchecked Sendable {
    enum Event {
        case ready, output([UInt8]), closed(SSHFailure?)
    }
    private static let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let loop = group.next()
    private let receive: @MainActor (Event) -> Void
    private var transport: Channel?
    private var shell: Channel?
    private var timer: Scheduled<Void>?
    private var finished = false
    private var ready = false
    private var size = (cols: 80, rows: 24)
    private var pendingBytes = 0

    init(receive: @escaping @MainActor (Event) -> Void) { self.receive = receive }

    func start(host: String, port: Int, user: String, keys: Set<NIOSSHPublicKey>,
               method: NIOSSHUserAuthenticationOffer.Offer) {
        loop.execute { [self] in
            guard !finished else { return }
            let auth = SSHLoginDelegate(keys: keys, user: user, method: method)
            timer = loop.scheduleTask(in: .seconds(20)) { self.finish(.timeout) }
            ClientBootstrap(group: loop)
                .connectTimeout(.seconds(10))
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let ssh = NIOSSHHandler(role: .client(.init(userAuthDelegate: auth, serverAuthDelegate: auth)),
                                                allocator: channel.allocator, inboundChildChannelInitializer: nil)
                        try channel.pipeline.syncOperations.addHandler(ssh)
                        try channel.pipeline.syncOperations.addHandler(SSHTransportEvents(session: self))
                    }
                }
                .connect(host: host, port: port).whenComplete { result in
                    switch result {
                    case .failure: self.finish(.transport)
                    case .success(let connection): self.openShell(connection)
                    }
                }
        }
    }

    private func openShell(_ channel: Channel) {
        guard !finished else { channel.close(promise: nil); return }
        transport = channel
        do {
            let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
            let promise = loop.makePromise(of: Channel.self)
            ssh.createChannel(promise) { child, kind in
                guard kind == .session else { return child.eventLoop.makeFailedFuture(SSHFailure.shell) }
                return child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(SSHShellEvents(session: self))
                }
            }
            promise.futureResult.whenFailure { error in self.finish(error as? SSHFailure ?? .transport) }
        } catch { finish(.transport) }
    }

    fileprivate func requestPTY(_ channel: Channel) {
        guard !finished else { channel.close(promise: nil); return }
        shell = channel
        let request = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true, term: "xterm-256color", terminalCharacterWidth: size.cols,
            terminalRowHeight: size.rows, terminalPixelWidth: 0, terminalPixelHeight: 0,
            terminalModes: .init([:]))
        channel.triggerUserOutboundEvent(request).whenFailure { _ in self.finish(.shell) }
    }

    fileprivate func connected() {
        guard !finished else { return }
        timer?.cancel()
        timer = nil
        ready = true
        sendSize()
        DispatchQueue.main.async { self.receive(.ready) }
    }

    func resize(cols: Int, rows: Int) {
        guard cols > 1 && rows > 1 else { return }
        loop.execute {
            self.size = (cols, rows)
            self.sendSize()
        }
    }

    private func sendSize() {
        guard ready, let shell else { return }
        let event = SSHChannelRequestEvent.WindowChangeRequest(terminalCharacterWidth: size.cols,
            terminalRowHeight: size.rows, terminalPixelWidth: 0, terminalPixelHeight: 0)
        shell.triggerUserOutboundEvent(event, promise: nil)
    }

    func send(_ bytes: [UInt8]) {
        loop.execute {
            guard self.ready, let channel = self.shell else { return }
            let data = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: bytes)))
            channel.writeAndFlush(data).whenFailure { _ in self.finish(.transport) }
        }
    }

    fileprivate func output(_ bytes: [UInt8]) {
        guard !finished else { return }
        pendingBytes += bytes.count
        guard pendingBytes <= 4 * 1024 * 1024 else { finish(.overflow); return }
        DispatchQueue.main.async {
            self.receive(.output(bytes))
            self.loop.execute { self.pendingBytes -= bytes.count }
        }
    }

    func close() { loop.execute { self.finish(nil) } }

    fileprivate func finish(_ error: SSHFailure?) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        timer = nil
        shell = nil
        transport?.close(promise: nil)
        transport = nil
        DispatchQueue.main.async { self.receive(.closed(error)) }
    }
}

private final class SSHTransportEvents: ChannelInboundHandler {
    typealias InboundIn = Any
    let session: SSHSession
    init(session: SSHSession) { self.session = session }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        session.finish(error as? SSHFailure ?? .transport)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        session.finish(.transport)
        context.fireChannelInactive()
    }
}

private final class SSHShellEvents: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    let session: SSHSession
    private var requestedShell = false
    init(session: SSHSession) { self.session = session }

    func channelActive(context: ChannelHandlerContext) {
        session.requestPTY(context.channel)
        context.fireChannelActive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            if requestedShell { session.connected() }
            else {
                requestedShell = true
                context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true), promise: nil)
            }
        case is ChannelFailureEvent:
            session.finish(.shell)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .byteBuffer(let bytes) = unwrapInboundIn(data).data {
            session.output(Array(bytes.readableBytesView))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        session.finish(nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        session.finish(.transport)
    }
}
