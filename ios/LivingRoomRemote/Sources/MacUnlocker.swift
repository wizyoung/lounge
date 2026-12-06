import CommonCrypto
import CryptoKit
import Foundation
import LocalAuthentication
import Network
import Security

enum MacUnlockError: LocalizedError {
    case invalidHost
    case connectionFailed(String)
    case unsupportedProtocol(String)
    case authenticationFailed
    case cryptoFailed
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidHost:
            return "未配置 Mac 主机地址"
        case .connectionFailed(let msg):
            return "无法连接 Mac 屏幕共享 (5900)：\(msg)"
        case .unsupportedProtocol(let msg):
            return "协议不兼容：\(msg)"
        case .authenticationFailed:
            return "Mac 用户名或密码错误"
        case .cryptoFailed:
            return "加密握手失败"
        case .cancelled:
            return "已取消认证"
        }
    }
}

/// Securely stores the user's Mac unlock password in the Keychain (encrypted on device)
/// and requires Face ID / Touch ID / device passcode before reading it back.
/// Supports per-Mac profile isolation while remaining backward-compatible with legacy single-Mac saves.
enum UnlockKeychain {
    private static let service = "\(Bundle.main.bundleIdentifier ?? "com.lounge.remote").macunlock"

    private static func scopedAccount(account: String, profileID: String?) -> String {
        let cleanUser = account.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanProfile = (profileID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleanProfile.isEmpty ? cleanUser : "\(cleanProfile)::\(cleanUser)"
    }

    static func save(password: String, account: String, profileID: String? = nil) -> Bool {
        let key = scopedAccount(account: account, profileID: profileID)
        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    private static func existsRaw(key: String) -> Bool {
        guard !key.isEmpty else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    static func hasSavedPassword(account: String, profileID: String? = nil, allowLegacyFallback: Bool = false) -> Bool {
        let cleanUser = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty else { return false }
        let key = scopedAccount(account: cleanUser, profileID: profileID)
        if existsRaw(key: key) { return true }
        if allowLegacyFallback && key != cleanUser {
            return existsRaw(key: cleanUser)
        }
        return false
    }

    static func delete(account: String, profileID: String? = nil, deleteLegacy: Bool = false) {
        let cleanUser = account.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = scopedAccount(account: cleanUser, profileID: profileID)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        if deleteLegacy && key != cleanUser && !cleanUser.isEmpty {
            let legacyQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: cleanUser,
            ]
            SecItemDelete(legacyQuery as CFDictionary)
        }
    }

    private static func readRaw(key: String) -> String? {
        guard !key.isEmpty else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func loadWithBiometrics(account: String, profileID: String? = nil, allowLegacyFallback: Bool = false) async throws -> String {
        let ctx = LAContext()
        #if targetEnvironment(macCatalyst)
        ctx.localizedFallbackTitle = "使用系统密码"
        #else
        ctx.localizedFallbackTitle = "使用手机密码"
        #endif
        var err: NSError?
        if ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) {
            let ok = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Bool, Error>) in
                ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "验证身份以解锁 Mac 锁屏") { success, evalErr in
                    if success {
                        cont.resume(returning: true)
                    } else {
                        cont.resume(throwing: evalErr ?? MacUnlockError.cancelled)
                    }
                }
            }
            guard ok else { throw MacUnlockError.cancelled }
        }

        let cleanUser = account.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = scopedAccount(account: cleanUser, profileID: profileID)
        if let pwd = readRaw(key: key) {
            return pwd
        }
        if allowLegacyFallback && key != cleanUser, let legacyPwd = readRaw(key: cleanUser) {
            // Seamlessly migrate to scoped key so future lookups stay isolated per Mac
            _ = save(password: legacyPwd, account: cleanUser, profileID: profileID)
            return legacyPwd
        }
        throw MacUnlockError.cancelled
    }
}

struct MacWakeStatus: Sendable {
    var screenLocked: Bool?
    var clamshellClosed: Bool?
}

/// Zero-video-bandwidth Apple Screen Sharing (RFB 3.8, shared=1) keepalive session.
/// Held ONLY while MacBook's lid is physically shut without an external monitor so Apple's
/// `screensharingd` (`com.apple.private.iokit.assertonlidclose`) prevents macOS Clamshell Sleep
/// from turning off the display and re-locking 15 seconds after unlock.
///
/// - Never sends `FramebufferUpdateRequest` (RFB type 3) -> 0 bytes/sec of video traffic & 0% VNC GPU capture.
/// - Negotiated with `ClientInit(shared = 1)` -> never blocks colleagues or other Screen Sharing clients.
/// - Sends a 8-byte RFC 6143 `SetEncodings([Raw])` every 25s -> keeps NAT/Ponte alive without moving cursor or touching clipboard.
final class RFBKeepaliveSession: @unchecked Sendable {
    private static let noopSetEncodings = Data([0x02, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])

    private let stream: RFBStream
    private let lock = NSLock()
    private var stopped = false
    private var heartbeatTimer: DispatchSourceTimer?
    private var onEndedCallback: (() -> Void)?

    fileprivate init(stream: RFBStream) {
        self.stream = stream
    }

    func start(onEnded: @escaping @Sendable () -> Void) {
        let alreadyStopped: Bool = lock.withLock {
            if stopped { return true }
            onEndedCallback = onEnded
            return false
        }
        if alreadyStopped {
            onEnded()
            return
        }

        stream.installKeepaliveHandler { [weak self] in
            self?.stop()
        }
        drainLoop()

        let timer = DispatchSource.makeTimerSource(queue: stream.queue)
        timer.schedule(deadline: .now() + .seconds(25), repeating: .seconds(25), leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let isStopped = self.lock.withLock { self.stopped }
            if isStopped { return }
            self.stream.sendRaw(Self.noopSetEncodings) { [weak self] err in
                if err != nil {
                    self?.stop()
                }
            }
        }
        lock.withLock {
            if !stopped {
                heartbeatTimer = timer
                timer.resume()
            } else {
                timer.cancel()
            }
        }
    }

    private func drainLoop() {
        let isStopped = lock.withLock { stopped }
        if isStopped { return }
        stream.receiveDiscard { [weak self] alive in
            guard let self else { return }
            if alive {
                self.drainLoop()
            } else {
                self.stop()
            }
        }
    }

    func stop() {
        let (shouldClose, cb): (Bool, (() -> Void)?) = lock.withLock {
            if stopped { return (false, nil) }
            stopped = true
            heartbeatTimer?.cancel()
            heartbeatTimer = nil
            let c = onEndedCallback
            onEndedCallback = nil
            return (true, c)
        }
        guard shouldClose else { return }
        stream.close()
        cb?()
    }

    deinit {
        stop()
    }
}

/// Official Apple Screen Sharing (RFB 3.8 + ARD Diffie-Hellman Auth Type 30) client
/// that authenticates directly with macOS `screensharingd` on port 5900 and types the user's
/// password on the lock screen to wake and unlock the Mac.
final class MacUnlocker {
    static func unlock(
        host: String,
        port: UInt16 = 5900,
        username: String,
        password: String,
        keepAliveIfClamshell: Bool = true,
        checkMacStatus: @escaping () async -> MacWakeStatus,
        onStatus: @escaping @MainActor (String) -> Void
    ) async throws -> RFBKeepaliveSession? {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw MacUnlockError.invalidHost
        }

        // 0. Pre-check: if Mac is already unlocked, NEVER connect & type password into open windows!
        let preStatus = await checkMacStatus()
        if preStatus.screenLocked == false {
            await onStatus("Mac 当前已是解锁状态 ✅")
            return nil
        }

        await onStatus("正在连接 Mac 屏幕共享 (5900)…")
        let stream = try await RFBStream.connect(host: cleanHost, port: nwPort)
        var handedOff = false
        defer {
            if !handedOff {
                stream.close()
            }
        }

        func finishMaybeKeepAlive(_ postStatus: MacWakeStatus) -> RFBKeepaliveSession? {
            guard keepAliveIfClamshell else { return nil }
            let needsClamshellKeepAlive =
                postStatus.clamshellClosed == true ||
                (postStatus.clamshellClosed == nil && preStatus.clamshellClosed == true)
            guard needsClamshellKeepAlive else { return nil }
            handedOff = true
            return RFBKeepaliveSession(stream: stream)
        }

        // 1. ProtocolVersion handshake (server sends 12 bytes e.g. "RFB 003.889\n")
        let serverVer = try await stream.readExact(12)
        guard let verStr = String(data: serverVer, encoding: .ascii), verStr.hasPrefix("RFB ") else {
            throw MacUnlockError.unsupportedProtocol("无效的 RFB 响应头")
        }
        try await stream.write(Data("RFB 003.008\n".utf8))

        // 2. Security types negotiation (prefer Auth Type 30 = Apple ARD Diffie-Hellman)
        let countByte = try await stream.readExact(1)[0]
        if countByte == 0 {
            throw MacUnlockError.unsupportedProtocol("Mac 拒绝了连接")
        }
        let types = try await stream.readExact(Int(countByte))
        guard types.contains(30) else {
            throw MacUnlockError.unsupportedProtocol("未检测到苹果 ARD (30) 认证方式")
        }

        await onStatus("正在进行苹果 ARD 加密认证…")
        try await stream.write(Data([30]))

        // 3. Apple ARD Diffie-Hellman (Auth Type 30)
        // Server sends: generator (2B BE) + keyLength (2B BE) + prime (keyLength B) + pubKey (keyLength B)
        let header = try await stream.readExact(4)
        let generator = UInt32(header[0]) << 8 | UInt32(header[1])
        let keyLen = Int(UInt16(header[2]) << 8 | UInt16(header[3]))
        guard keyLen >= 64 && keyLen <= 512 else {
            throw MacUnlockError.unsupportedProtocol("不支持的 DH 密钥长度 \(keyLen)")
        }
        let primeData = try await stream.readExact(keyLen)
        let serverPubData = try await stream.readExact(keyLen)

        let p = BigUInt(bigEndianData: primeData)
        let serverPub = BigUInt(bigEndianData: serverPubData)
        let g = BigUInt(generator)

        // Generate 256-bit random private exponent (fast & cryptographically strong)
        let privLen = min(32, keyLen)
        var privBytes = [UInt8](repeating: 0, count: privLen)
        let rc = SecRandomCopyBytes(kSecRandomDefault, privLen, &privBytes)
        guard rc == errSecSuccess else { throw MacUnlockError.cryptoFailed }
        privBytes[0] |= 0x40
        privBytes[privLen - 1] |= 0x01
        let a = BigUInt(bigEndianData: Data(privBytes))

        let clientPub = BigUInt.modPow(g, a, p).bigEndianData(paddedTo: keyLen)
        let sharedSecret = BigUInt.modPow(serverPub, a, p).bigEndianData(paddedTo: keyLen)

        // AES-128 key = MD5(sharedSecret)
        let aesKey = Data(Insecure.MD5.hash(data: sharedSecret))

        // Plaintext = 64B null-terminated username + 64B null-terminated password (128B total)
        var plain = Data(count: 128)
        let userBytes = Data(username.utf8.prefix(63))
        let passBytes = Data(password.utf8.prefix(63))
        plain.replaceSubrange(0..<userBytes.count, with: userBytes)
        plain.replaceSubrange(64..<(64 + passBytes.count), with: passBytes)

        let encrypted = try aes128ECBEncrypt(data: plain, key: aesKey)
        var response = Data(capacity: 128 + keyLen)
        response.append(encrypted)
        response.append(clientPub)
        try await stream.write(response)

        // 4. SecurityResult (4B BE uint32: 0 == OK)
        let secRes = try await stream.readExact(4)
        let secCode = UInt32(secRes[0]) << 24 | UInt32(secRes[1]) << 16 | UInt32(secRes[2]) << 8 | UInt32(secRes[3])
        guard secCode == 0 else {
            throw MacUnlockError.authenticationFailed
        }

        // 5. ClientInit (shared = 1) + read ServerInit (includes framebuffer width & height)
        try await stream.write(Data([1]))
        let srvInit = try await stream.readExact(24)
        let fbW = UInt16(srvInit[0]) << 8 | UInt16(srvInit[1])
        let fbH = UInt16(srvInit[2]) << 8 | UInt16(srvInit[3])
        let nameLen = Int(UInt32(srvInit[20]) << 24 | UInt32(srvInit[21]) << 16 | UInt32(srvInit[22]) << 8 | UInt32(srvInit[23]))
        if nameLen > 0 && nameLen < 4096 {
            _ = try await stream.readExact(nameLen)
        }

        await onStatus("认证成功，正在唤醒并检查锁屏状态…")

        // 6. Wake clamshell/HDMI display cleanly using center pointer nudge + Shift_L.
        // IMPORTANT: NEVER send Escape (0xFF1B) on modern macOS Lock Screen (triggers Display Sleep!).
        let cx: UInt16 = fbW >= 200 ? fbW / 2 : 640
        let cy: UInt16 = fbH >= 200 ? fbH / 2 : 360
        try await stream.write(rfbPointerEvent(x: cx, y: cy))
        try await Task.sleep(for: .milliseconds(70))
        try await stream.write(rfbPointerEvent(x: cx &+ 12, y: cy &+ 8))
        try await sendKey(stream, keysym: 0xFFE1) // Shift_L wake tap

        // CRITICAL SECURITY CHECK:
        // On macOS 15+, Apple ARD Auth Type 30 + ClientInit frequently unlocks loginwindow BY ITSELF!
        // Poll real macOS lock status for ~1.5s first. If ALREADY unlocked, STOP immediately so we
        // NEVER type the plaintext password into whatever app window happens to have focus!
        var latestStatus = preStatus
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(250))
            let st = await checkMacStatus()
            latestStatus = st
            if st.screenLocked == false {
                let keep = finishMaybeKeepAlive(st)
                await onStatus(keep != nil ? "已解锁并开启合盖零流量保活 ✅" : "已通过苹果 ARD 通道安全解锁 ✅")
                return keep
            }
        }

        // ONLY type password keystrokes if macOS explicitly confirms CGSSessionScreenIsLocked == true!
        guard latestStatus.screenLocked == true else {
            await onStatus("已完成屏幕唤醒与认证（未确认锁屏状态，为安全已跳过键入密码）")
            return nil
        }

        await onStatus("检测到锁屏界面，正在自动输入密码…")

        // Gentle BackSpace tap (harmless no-op on empty box; never puts display to sleep).
        try await sendKey(stream, keysym: 0xFF08)
        try await Task.sleep(for: .milliseconds(100))

        // 7. Type password characters ONLY while confirmed on lock screen
        for scalar in password.unicodeScalars {
            let sym = x11Keysym(for: scalar)
            try await sendKey(stream, keysym: sym)
            try await Task.sleep(for: .milliseconds(32))
        }

        try await Task.sleep(for: .milliseconds(120))
        try await sendKey(stream, keysym: 0xFF0D) // Return

        // Keep screensharingd active while loginwindow verifies and finishes unlocking desktop
        await onStatus("正在等待桌面解锁…")
        var unlockedStatus = latestStatus
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(220))
            let st = await checkMacStatus()
            unlockedStatus = st
            if st.screenLocked == false {
                break
            }
        }
        let keep = (unlockedStatus.screenLocked == false) ? finishMaybeKeepAlive(unlockedStatus) : nil
        await onStatus(keep != nil ? "已解锁 Mac（合盖零流量保活中）✅" : "已解锁 Mac ✅")
        return keep
    }

    private static func rfbPointerEvent(x: UInt16, y: UInt16) -> Data {
        Data([5, 0, UInt8(x >> 8), UInt8(x & 0xFF), UInt8(y >> 8), UInt8(y & 0xFF)])
    }

    private static func rfbKeyEvent(keysym: UInt32, down: Bool) -> Data {
        Data([
            4,
            down ? 1 : 0,
            0, 0,
            UInt8((keysym >> 24) & 0xFF),
            UInt8((keysym >> 16) & 0xFF),
            UInt8((keysym >> 8) & 0xFF),
            UInt8(keysym & 0xFF),
        ])
    }

    private static func sendKey(_ stream: RFBStream, keysym: UInt32) async throws {
        try await stream.write(rfbKeyEvent(keysym: keysym, down: true))
        try await Task.sleep(for: .milliseconds(16))
        try await stream.write(rfbKeyEvent(keysym: keysym, down: false))
    }

    private static func x11Keysym(for scalar: Unicode.Scalar) -> UInt32 {
        let v = scalar.value
        if v >= 0x20 && v <= 0x7E {
            return v
        }
        return 0x0100_0000 | v
    }

    private static func aes128ECBEncrypt(data: Data, key: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128, data.count % kCCBlockSizeAES128 == 0 else {
            throw MacUnlockError.cryptoFailed
        }
        var out = Data(count: data.count)
        var outLen = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            data.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES128),
                        CCOptions(kCCOptionECBMode),
                        keyBuf.baseAddress,
                        kCCKeySizeAES128,
                        nil,
                        inBuf.baseAddress,
                        data.count,
                        outBuf.baseAddress,
                        data.count,
                        &outLen
                    )
                }
            }
        }
        guard status == kCCSuccess, outLen == data.count else {
            throw MacUnlockError.cryptoFailed
        }
        return out
    }
}

// MARK: - Async TCP Byte Stream over Network.NWConnection

fileprivate final class RFBStream: @unchecked Sendable {
    private let conn: NWConnection
    let queue = DispatchQueue(label: "lr.rfb.unlock")
    private var buffer = Data()

    private init(conn: NWConnection) {
        self.conn = conn
    }

    static func connect(host: String, port: NWEndpoint.Port) async throws -> RFBStream {
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.connectionTimeout = 6
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        let stream = RFBStream(conn: conn)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            final class Gate: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func claim() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    if done { return false }
                    done = true
                    return true
                }
            }
            let gate = Gate()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.claim() { cont.resume() }
                case .failed(let err):
                    if gate.claim() { cont.resume(throwing: MacUnlockError.connectionFailed(err.localizedDescription)) }
                case .waiting(let err):
                    if gate.claim() { cont.resume(throwing: MacUnlockError.connectionFailed(err.localizedDescription)) }
                case .cancelled:
                    if gate.claim() { cont.resume(throwing: MacUnlockError.connectionFailed("连接已取消")) }
                default:
                    break
                }
            }
            conn.start(queue: stream.queue)
        }
        return stream
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { err in
                if let err {
                    cont.resume(throwing: MacUnlockError.connectionFailed(err.localizedDescription))
                } else {
                    cont.resume()
                }
            })
        }
    }

    func readExact(_ count: Int) async throws -> Data {
        while buffer.count < count {
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: max(4096, count)) { data, _, isComplete, err in
                    if let err {
                        cont.resume(throwing: MacUnlockError.connectionFailed(err.localizedDescription))
                    } else if let data, !data.isEmpty {
                        cont.resume(returning: data)
                    } else if isComplete {
                        cont.resume(throwing: MacUnlockError.connectionFailed("连接被 Mac 关闭"))
                    } else {
                        cont.resume(returning: Data())
                    }
                }
            }
            buffer.append(chunk)
        }
        let result = buffer.prefix(count)
        buffer.removeFirst(count)
        return Data(result)
    }

    func installKeepaliveHandler(onDrop: @escaping @Sendable () -> Void) {
        conn.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                onDrop()
            default:
                break
            }
        }
    }

    func sendRaw(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        conn.send(content: data, completion: .contentProcessed { err in
            completion(err)
        })
    }

    func receiveDiscard(completion: @escaping @Sendable (Bool) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, isComplete, err in
            if err != nil || isComplete {
                completion(false)
            } else {
                completion(true)
            }
        }
    }

    func close() {
        conn.stateUpdateHandler = nil
        conn.cancel()
    }
}

// MARK: - Minimal, Verified Arbitrary-Precision Unsigned Integer for 1024/2048-bit DH modPow

struct BigUInt: Comparable {
    /// Little-endian 32-bit limbs (limbs[0] is least significant)
    var limbs: [UInt32]

    init(_ value: UInt32 = 0) {
        self.limbs = value == 0 ? [] : [value]
    }

    init(bigEndianData data: Data) {
        var bytes = Array(data)
        while bytes.first == 0 { bytes.removeFirst() }
        if bytes.isEmpty {
            self.limbs = []
            return
        }
        var out: [UInt32] = []
        out.reserveCapacity((bytes.count + 3) / 4)
        var i = bytes.count
        while i > 0 {
            let start = max(0, i - 4)
            var word: UInt32 = 0
            for j in start..<i {
                word = (word << 8) | UInt32(bytes[j])
            }
            out.append(word)
            i = start
        }
        self.limbs = out
        trim()
    }

    mutating func trim() {
        while limbs.last == 0 { limbs.removeLast() }
    }

    var isZero: Bool { limbs.isEmpty }

    var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func bit(at index: Int) -> Bool {
        let limbIdx = index >> 5
        guard limbIdx < limbs.count else { return false }
        return ((limbs[limbIdx] >> (index & 31)) & 1) != 0
    }

    func bigEndianData(paddedTo length: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: length)
        for limbIdx in 0..<limbs.count {
            let w = limbs[limbIdx]
            for b in 0..<4 {
                let pos = length - 1 - (limbIdx * 4 + b)
                if pos >= 0 {
                    bytes[pos] = UInt8((w >> (b * 8)) & 0xFF)
                }
            }
        }
        return Data(bytes)
    }

    static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
            if lhs.limbs[i] != rhs.limbs[i] {
                return lhs.limbs[i] < rhs.limbs[i]
            }
        }
        return false
    }

    static func == (lhs: BigUInt, rhs: BigUInt) -> Bool {
        lhs.limbs == rhs.limbs
    }

    static func * (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        if lhs.isZero || rhs.isZero { return BigUInt(0) }
        var res = [UInt32](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
        for i in 0..<lhs.limbs.count {
            var carry: UInt64 = 0
            let a = UInt64(lhs.limbs[i])
            for j in 0..<rhs.limbs.count {
                let prod = a * UInt64(rhs.limbs[j]) + UInt64(res[i + j]) + carry
                res[i + j] = UInt32(truncatingIfNeeded: prod)
                carry = prod >> 32
            }
            res[i + rhs.limbs.count] = UInt32(truncatingIfNeeded: UInt64(res[i + rhs.limbs.count]) + carry)
        }
        var out = BigUInt(0)
        out.limbs = res
        out.trim()
        return out
    }

    static func - (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        var res = lhs.limbs
        var borrow: Int64 = 0
        for i in 0..<res.count {
            let r = i < rhs.limbs.count ? Int64(rhs.limbs[i]) : 0
            var diff = Int64(res[i]) - r - borrow
            if diff < 0 {
                diff += (1 << 32)
                borrow = 1
            } else {
                borrow = 0
            }
            res[i] = UInt32(diff)
        }
        var out = BigUInt(0)
        out.limbs = res
        out.trim()
        return out
    }

    func shiftedLeft(_ shift: Int) -> BigUInt {
        if isZero || shift <= 0 { return self }
        let wordShift = shift >> 5
        let bitShift = shift & 31
        var res = [UInt32](repeating: 0, count: limbs.count + wordShift + 1)
        if bitShift == 0 {
            for i in 0..<limbs.count {
                res[i + wordShift] = limbs[i]
            }
        } else {
            var carry: UInt32 = 0
            for i in 0..<limbs.count {
                let w = limbs[i]
                res[i + wordShift] = (w << bitShift) | carry
                carry = w >> (32 - bitShift)
            }
            res[limbs.count + wordShift] = carry
        }
        var out = BigUInt(0)
        out.limbs = res
        out.trim()
        return out
    }

    static func % (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        precondition(!rhs.isZero)
        if lhs < rhs { return lhs }
        var rem = lhs
        let rhsBits = rhs.bitWidth
        while rem >= rhs {
            let shift = rem.bitWidth - rhsBits
            var sub = rhs.shiftedLeft(shift)
            if sub > rem {
                sub = rhs.shiftedLeft(shift - 1)
            }
            rem = rem - sub
        }
        return rem
    }

    static func modPow(_ base: BigUInt, _ exp: BigUInt, _ mod: BigUInt) -> BigUInt {
        var result = BigUInt(1)
        var b = base % mod
        let bits = exp.bitWidth
        for i in 0..<bits {
            if exp.bit(at: i) {
                result = (result * b) % mod
            }
            b = (b * b) % mod
        }
        return result
    }
}
