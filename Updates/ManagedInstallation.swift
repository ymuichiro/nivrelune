// Per-user execution for apps whose system-wide package is owned by root.
// Never change ownership of a shared app. The package is also the recovery copy.
import Foundation
import Darwin
import Security

enum ManagedInstallation {
    enum Failure: Error { case unsafePath, invalidSignature, busy, cannotInstall }

    static func prepare(applications: URL = URL(fileURLWithPath: "/Applications", isDirectory: true),
                        supportDirectory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first) {
        let bundle = Bundle.main
        guard geteuid() != 0, let id = bundle.bundleIdentifier,
              bundle.object(forInfoDictionaryKey: "SUPublicEDKey") is String,
              let support = supportDirectory else { return }
        let name = bundle.bundleURL.lastPathComponent
        let seed = applications.appendingPathComponent(name)
        let folder = support.appendingPathComponent(id).appendingPathComponent("Updates")
        let personal = folder.appendingPathComponent(name)
        let running = bundle.bundleURL.standardizedFileURL.path
        guard running == seed.path || running == personal.path else { return }
        do {
            let check = try validator()
            guard let binary = bundle.executableURL else { return }
            let current = Int(bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
            let selected = try select(seed: seed, personal: personal, validate: check)
            let target = try check(selected)
            guard selected.path != running || current < target else { return }
            // Replace this process before creating UI, opening devices or reading
            // a voice profile. There is never a second running app for this handoff.
            let executable = selected.appendingPathComponent("Contents/MacOS").appendingPathComponent(binary.lastPathComponent)
            let args = [executable.path] + CommandLine.arguments.dropFirst()
            let argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }
            _ = argv.withUnsafeBufferPointer { execv(executable.path, $0.baseAddress!) }
            throw Failure.cannotInstall
        } catch {
            // The signed system app is still usable; do not prompt for elevated
            // privileges or launch an untrusted personal installation.
            NSLog("Application update location unavailable")
        }
    }

    private static func validator() throws -> (URL) throws -> Int {
        var code: SecCode?
        var original: SecStaticCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &original) == errSecSuccess, let original,
              SecCodeCopyDesignatedRequirement(original, [], &requirement) == errSecSuccess,
              let requirement else { throw Failure.invalidSignature }
        return { url in
            var peer: SecStaticCode?
            let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &peer) == errSecSuccess, let peer,
                  SecStaticCodeCheckValidity(peer, flags, requirement) == errSecSuccess,
                  let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
                  info["CFBundleExecutable"] as? String == Bundle.main.executableURL?.lastPathComponent,
                  let text = info["CFBundleVersion"] as? String, let build = Int(text), build > 0
            else { throw Failure.invalidSignature }
            return build
        }
    }

    static func select(seed: URL, personal: URL, validate: (URL) throws -> Int) throws -> URL {
        let fm = FileManager.default
        let directory = personal.deletingLastPathComponent()
        for path in [directory.deletingLastPathComponent(), directory] {
            if !fm.fileExists(atPath: path.path) {
                try fm.createDirectory(at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            var state = stat()
            guard lstat(path.path, &state) == 0, (state.st_mode & S_IFMT) == S_IFDIR,
                  state.st_uid == geteuid(), state.st_mode & 0o022 == 0 else { throw Failure.unsafePath }
        }
        let lock = open(directory.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard lock >= 0 else { throw Failure.unsafePath }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        let version = try validate(seed)
        var existing = stat()
        let present = lstat(personal.path, &existing) == 0
        if present {
            guard (existing.st_mode & S_IFMT) == S_IFDIR, existing.st_uid == geteuid() else { throw Failure.unsafePath }
            if try validate(personal) >= version { return personal }
        }
        let stage = directory.appendingPathComponent(UUID().uuidString + ".app")
        defer { try? fm.removeItem(at: stage) }
        try fm.copyItem(at: seed, to: stage)
        guard try validate(stage) == version else { throw Failure.invalidSignature }
        guard renamex_np(stage.path, personal.path, UInt32(present ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
            throw Failure.cannotInstall
        }
        return personal
    }
}
