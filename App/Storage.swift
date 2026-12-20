import Foundation
#if os(macOS)
import Darwin
import CryptoKit
import Security

// A macOS app uses the local file-based keychain. No sync, entitlement or
// access group is requested. Tests inject a volatile key source instead.
protocol VoiceKeys {
    func existing() throws -> SymmetricKey?
    func create() throws -> SymmetricKey
    func remove() -> Bool
}

private struct LocalVoiceKeys: VoiceKeys {
    let service: String
    let account: String

    init(service: String = "jp.nivrelune.app.voice", account: String = "v2") {
        self.service = service
        self.account = account
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func existing() throws -> SymmetricKey? {
        var search = query
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = value as? Data, bytes.count == 32
        else { throw PrivateStore.Failure.keychain }
        return SymmetricKey(data: bytes)
    }

    func create() throws -> SymmetricKey {
        let key = SymmetricKey(size: .bits256)
        var item = query
        item[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw PrivateStore.Failure.keychain
        }
        return key
    }

    func remove() -> Bool {
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
#else
import Glibc
#endif

struct PrivateStore {
    private let fm = FileManager.default
    let root: URL
    var profile: URL { root.appendingPathComponent("voice.v2") }
    var log: URL { root.appendingPathComponent("diagnostics.log") }
    static let profileSize = 10_151_408
    static let signature = Data("VoxLock-1.2.0-v2".utf8)
    static let logLimit = 128 * 1024
    enum Failure: Error { case badProfile, unsafeStorage, keychain }
    #if os(macOS)
    private let keys: VoiceKeys
    private static let envelope = Data("Nivrelune:GCM:1".utf8)

    init(root: URL, keys: VoiceKeys) {
        self.root = root
        self.keys = keys
    }
    #endif

    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("jp.nivrelune.app", isDirectory: true)
        #if os(macOS)
        keys = LocalVoiceKeys()
        #endif
    }

    // Work relative to the checked directory descriptor. Never chmod a path
    // supplied by a symlink, follow a file alias or block reading a FIFO.
    private func directory() throws -> Int32 {
        try fm.createDirectory(at: root, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.unsafeStorage }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              fchmod(fd, 0o700) == 0 else {
            close(fd)
            throw Failure.unsafeStorage
        }
        #if os(macOS)
        do {
            var target = root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try target.setResourceValues(values)
        } catch {
            close(fd)
            throw error
        }
        #endif
        return fd
    }

    private func readFile(_ file: URL, limit: Int) throws -> Data? {
        let dir = try directory()
        defer { close(dir) }
        let fd = openat(dir, file.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure.unsafeStorage }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= limit else { throw Failure.unsafeStorage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: Int(info.st_size) + 1) ?? Data()
        guard data.count == Int(info.st_size) else { throw Failure.unsafeStorage }
        return data
    }

    private func put(_ data: Data, at file: URL, synchronize: Bool = false) throws {
        let dir = try directory()
        defer { close(dir) }
        let temp = ".write-" + UUID().uuidString
        let fd = openat(dir, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw Failure.unsafeStorage }
        defer { close(fd); _ = unlinkat(dir, temp, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        if synchronize { try handle.synchronize() }
        guard renameat(dir, temp, dir, file.lastPathComponent) == 0 else { throw Failure.unsafeStorage }
    }

    static func valid(_ data: Data) -> Bool {
        guard data.count == profileSize && data.starts(with: signature) else { return false }
        return data.withUnsafeBytes { raw in
            var nonzero = false
            for i in stride(from: signature.count, to: raw.count, by: 4) {
                let bits = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i, as: UInt32.self))
                let value = Float(bitPattern: bits)
                if !value.isFinite || abs(value) >= 1.0e6 { return false }
                if value != 0 { nonzero = true }
            }
            return nonzero
        }
    }

    func load() throws -> Data? {
        guard let stored = try readFile(profile, limit: Self.profileSize + 128) else { return nil }
        #if os(macOS)
        if stored.starts(with: Self.envelope) {
            guard let key = try keys.existing() else { throw Failure.keychain }
            let box = try AES.GCM.SealedBox(combined: stored.dropFirst(Self.envelope.count))
            let plain = try AES.GCM.open(box, using: key, authenticating: Self.envelope)
            guard Self.valid(plain) else { throw Failure.badProfile }
            return plain
        }
        // Accept the previous raw format only before the first key exists.
        // Failure leaves the previous file intact and separation disabled.
        guard Self.valid(stored), try keys.existing() == nil else { throw Failure.badProfile }
        try save(stored)
        #else
        // Portable storage tests, never used in a macOS build.
        guard Self.valid(stored) else { throw Failure.badProfile }
        #endif
        return stored
    }

    func save(_ data: Data) throws {
        guard Self.valid(data) else { throw Failure.badProfile }
        #if os(macOS)
        let oldKey = try keys.existing()
        let key = try oldKey ?? keys.create()
        do {
            guard let sealed = try AES.GCM.seal(data, using: key, authenticating: Self.envelope).combined
            else { throw Failure.badProfile }
            try put(Self.envelope + sealed, at: profile, synchronize: true)
        } catch {
            if oldKey == nil { _ = keys.remove() }
            throw error
        }
        #else
        try put(data, at: profile, synchronize: true)
        #endif
    }

    private func removeFile(_ file: URL) throws {
        let dir = try directory()
        defer { close(dir) }
        guard unlinkat(dir, file.lastPathComponent, 0) == 0 || errno == ENOENT
        else { throw Failure.unsafeStorage }
    }

    // Always remove the file first, even when the keychain is locked.
    @discardableResult func delete() throws -> Bool {
        try removeFile(profile)
        #if os(macOS)
        return keys.remove()
        #else
        return true
        #endif
    }

    // Application error strings, device names, UIDs, credentials and OS error
    // paths never enter diagnostics. Validate again at the clipboard boundary.
    enum Event: String, CaseIterable {
        case start, stop, hardware, authorization, workerStart, workerExit, manualResume, automaticRecovery, backend
        case bypass, registration, registrationWorkerStart, registrationWorkerExit
        case deleted, metrics, mute
    }
    enum Reason: String, CaseIterable {
        case ok, user, denied, noInput, noDriver, capture, render, sampleRate
        case exit, deadline, startFailure, overload, incompatible, invalidVoice
        case storage, cancelled, off, on, noProfile, startup, interrupted, retry, exhausted, mlx, cpu
    }
    private static let diagnosticPattern: NSRegularExpression = {
        let events = Event.allCases.map(\.rawValue).joined(separator: "|")
        let reasons = Reason.allCases.map(\.rawValue).joined(separator: "|")
        let version = #"[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}"#
        let pattern = #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"# +
            " event=(?:\(events)) reason=(?:\(reasons))" +
            "(?: app=\(version) macOS=\(version) model=VoxLock-1\\.2\\.0-v2-int8 runtime=ONNXRuntime-\(version) processingHz=16000)?" +
            #"(?: inputHz=[0-9]{1,6} outputHz=48000)?"# +
            #"(?: blocks=[0-9]{1,20} meanUs=[0-9]{1,20} p95Us(?:LowerBound)?=[0-9]{1,20}"# +
            #" deadline=[0-9]{1,20} missing=[0-9]{1,20} dropped=[0-9]{1,20} (?:earlyFades=[0-9]{1,20} )?captureErrors=[0-9]{1,20})?\z"#
        return try! NSRegularExpression(pattern: pattern)
    }()
    func write(_ event: Event, _ reason: Reason = .ok, rate: Int? = nil, stats: NLStats? = nil) {
        let when = ISO8601DateFormatter().string(from: Date())
        var row = "\(when) event=\(event.rawValue) reason=\(reason.rawValue)"
        if event == .start {
            let os = ProcessInfo.processInfo.operatingSystemVersion
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
            row += " app=\(version) macOS=\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
            row += " model=VoxLock-1.2.0-v2-int8 runtime=ONNXRuntime-1.32.0 processingHz=16000"
        }
        if let rate { row += " inputHz=\(rate) outputHz=48000" }
        if let s = stats {
            let p95 = s.p95Micros >= 1000000 ? "p95UsLowerBound=1000000" : "p95Us=\(s.p95Micros)"
            row += " blocks=\(s.measured) meanUs=\(s.meanMicros) \(p95)"
            row += " deadline=\(s.overdue) missing=\(s.missing) dropped=\(s.discarded) earlyFades=\(s.earlyFades) captureErrors=\(s.inputErrors)"
        }
        var data = (try? readFile(log, limit: Self.logLimit)) ?? Data()
        data.append(contentsOf: (row + "\n").utf8)
        if data.count > Self.logLimit {
            data = Data(data.suffix(Self.logLimit))
            if let line = data.firstIndex(of: 10) { data = Data(data.dropFirst(line + 1)) }
        }
        try? put(data, at: log)
    }
    func diagnostics() -> String {
        guard let data = try? readFile(log, limit: Self.logLimit)
        else { return "診断記録を読み出せませんでした。" }
        let rows = String(decoding: data, as: UTF8.self).split(separator: "\n")
        return rows.suffix(160).filter { line in
            guard line.utf8.count < 512 else { return false }
            let row = String(line)
            return Self.diagnosticPattern.firstMatch(in: row, range: NSRange(row.startIndex..., in: row)) != nil
        }.joined(separator: "\n")
    }
}
