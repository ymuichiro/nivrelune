import Darwin
import Foundation

enum UpdatePolicy {
    static func installedBundleVersion(infoURL: URL, identifier: String) -> Int? {
        guard let data = try? Data(contentsOf: infoURL),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == identifier,
              let version = info["CFBundleVersion"] as? String,
              version.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(version), number > 0 else { return nil }
        return number
    }

    // Sparkle also checks ownership preservation when deciding whether to request
    // administrator authorization. Require ownership by the running account and
    // an available group in addition to write access to the bundle and parent.
    static func canReplaceApp(at bundleURL: URL) -> Bool {
        let uid: uid_t = geteuid()
        let manager: FileManager = .default
        let path: String = bundleURL.resolvingSymlinksInPath().path
        guard uid != 0,
              manager.isWritableFile(atPath: path),
              manager.isWritableFile(atPath: (path as NSString).deletingLastPathComponent),
              let attrs = try? manager.attributesOfItem(atPath: path),
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == uid,
              let group = (attrs[.groupOwnerAccountID] as? NSNumber)?.uint32Value else { return false }
        if group == getegid() { return true }
        let count: Int32 = getgroups(0, nil)
        guard count > 0 else { return false }
        var groups: [gid_t] = Array(repeating: 0, count: Int(count))
        let actual: Int32 = getgroups(count, &groups)
        return actual > 0 && groups.prefix(Int(actual)).contains(group)
    }

    static func isValidPublicKey(_ value: Any?) -> Bool {
        guard let encoded = value as? String, let data = Data(base64Encoded: encoded) else { return false }
        return data.count == 32
    }
}
