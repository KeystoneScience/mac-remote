import Foundation
import Security

/// The Macs this app knows: any built in by configure.sh, plus any added in the app.
/// Added Macs are kept in the Keychain because each entry holds that Mac's access token, in a group
/// shared with the widget and notification extensions.
enum ComputerStore {
    private struct Saved: Codable {
        var added: [MacRemoteProfile] = []
        var names: [String: String] = [:]
        var hidden: Set<String> = []
    }

    private static let lock = NSLock()
    private static var cache: (saved: Saved, at: Date)?

    static var profiles: [MacRemoteProfile] {
        let saved = load()
        let addedHosts = Set(saved.added.map(\.host))
        let builtIn = RemoteConfig.profiles.filter { !saved.hidden.contains($0.id) && !addedHosts.contains($0.host) }
        return (builtIn + saved.added).map { profile in
            MacRemoteProfile(id: profile.id, name: saved.names[profile.id] ?? profile.name,
                             baseURL: profile.baseURL, token: profile.token)
        }
    }

    /// Adds a Mac, or replaces the one at the same address (say, after its token changed).
    static func add(_ profile: MacRemoteProfile) throws {
        var saved = load()
        saved.names[profile.id] = nil
        saved.added.removeAll { $0.host == profile.host || $0.id == profile.id }
        saved.added.append(profile)
        try store(saved)
    }

    static func rename(_ profile: MacRemoteProfile, to name: String) throws {
        var saved = load()
        saved.names[profile.id] = name
        try store(saved)
    }

    /// Forgets a Mac on this iPhone. Nothing changes on the Mac itself.
    static func remove(_ profile: MacRemoteProfile) throws {
        var saved = load()
        saved.added.removeAll { $0.id == profile.id }
        saved.names[profile.id] = nil
        for builtIn in RemoteConfig.profiles where builtIn.host == profile.host { saved.hidden.insert(builtIn.id) }
        try store(saved)
    }

    // MARK: Storage

    private static func load() -> Saved {
        lock.lock()
        defer { lock.unlock() }
        // Extensions stay alive between uses, so look again now and then for changes made in the app.
        if let cache, Date().timeIntervalSince(cache.at) < 5 { return cache.saved }
        var status = errSecSuccess
        let data = SharedKeychain.read("v1", status: &status)
        guard status == errSecSuccess || status == errSecItemNotFound else { return cache?.saved ?? Saved() }
        let saved = data.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        cache = (saved, Date())
        return saved
    }

    private static func store(_ saved: Saved) throws {
        lock.lock()
        defer { lock.unlock() }
        try SharedKeychain.write(try JSONEncoder().encode(saved), to: "v1")
        cache = (saved, Date())
    }
}

/// Small items shared by the app and its extensions, without needing an App Group.
enum SharedKeychain {
    private static func query(_ account: String) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "MacRemote.computers",
                                      kSecAttrAccount: account, kSecUseDataProtectionKeychain: true]
        if let group = Bundle.main.object(forInfoDictionaryKey: "MacRemoteKeychainGroup") as? String, !group.hasPrefix(".") {
            query[kSecAttrAccessGroup] = group
        }
        return query
    }

    static func read(_ account: String) -> Data? {
        var status = errSecSuccess
        return read(account, status: &status)
    }

    static func read(_ account: String, status: inout OSStatus) -> Data? {
        var request = query(account)
        request[kSecReturnData] = true
        var result: CFTypeRef?
        status = SecItemCopyMatching(request as CFDictionary, &result)
        return status == errSecSuccess ? result as? Data : nil
    }

    static func write(_ data: Data, to account: String) throws {
        let values: [CFString: Any] = [kSecValueData: data,
                                       // Alerts fetch their photo while the iPhone is locked.
                                       kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query(account) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(account).merging(values) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw MacRemoteError.message("Couldn't save to the Keychain (\(status)).")
        }
    }
}

/// What `mac-agent/pair.sh` shows as a QR code:
/// macremote://add?name=My%20Mac&host=100.x.y.z&port=47821&token=…
enum PairingCode {
    static func profile(from text: String) throws -> MacRemoteProfile {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "macremote", parts.host == "add"
        else { throw MacRemoteError.message("That isn't a Mac Remote code. Choose Show Code in Mac Remote on the Mac.") }
        let values = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { first, _ in first }
        return try profile(name: values["name"] ?? "", host: values["host"] ?? "", port: values["port"] ?? "", token: values["token"] ?? "")
    }

    static func profile(name: String, host: String, port: String = "", token: String) throws -> MacRemoteProfile {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Requests are plain HTTP, so only ever send them through Tailscale's encrypted tunnel.
        guard isTailscale(host) else {
            throw MacRemoteError.message("Use the Mac's Tailscale address. It starts with 100, or ends in .ts.net.")
        }
        guard token.count >= 32, token.count <= 200, token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw MacRemoteError.message("The token doesn't look right.")
        }
        guard let port = port.isEmpty ? 47821 : UInt16(port), let url = URL(string: "http://\(host):\(port)") else {
            throw MacRemoteError.message("The address doesn't look right.")
        }
        return MacRemoteProfile(id: "added-" + host, name: name.isEmpty ? host : String(name.prefix(40)), baseURL: url, token: token)
    }

    private static func isTailscale(_ host: String) -> Bool {
        if host.hasSuffix(".ts.net") { return host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") } }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 != nil }), let second = parts[1] else { return false }
        return parts[0] == 100 && (64...127).contains(second)
    }
}
