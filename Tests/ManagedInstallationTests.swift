import Foundation

@main
struct ManagedInstallationTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let seed = root.appendingPathComponent("Seed.app")
        let user = root.appendingPathComponent("Support/Updates/App.app")
        try fm.createDirectory(at: seed, withIntermediateDirectories: true)
        func set(_ app: URL, _ value: String) throws {
            try Data(value.utf8).write(to: app.appendingPathComponent("version"))
        }
        func version(_ app: URL) throws -> Int {
            Int(try String(contentsOf: app.appendingPathComponent("version"), encoding: .utf8)) ?? 0
        }
        func choose() throws -> Int {
            try version(ManagedInstallation.select(seed: seed, personal: user, validate: version))
        }
        try set(seed, "5")
        let first = try choose()
        precondition(first == 5 && fm.isWritableFile(atPath: user.path))
        try set(user, "6")
        let newer = try choose()
        precondition(newer == 6)
        try set(seed, "7")
        do {
            _ = try ManagedInstallation.select(seed: seed, personal: user) { url in
                guard url == seed || url == user else { throw ManagedInstallation.Failure.invalidSignature }
                return try version(url)
            }
            fatalError("accepted invalid copy")
        } catch ManagedInstallation.Failure.invalidSignature {}
        let original = try version(user)
        let upgraded = try choose()
        precondition(original == 6 && upgraded == 7)
        try fm.removeItem(at: user)
        try fm.createSymbolicLink(at: user, withDestinationURL: seed)
        do {
            _ = try choose()
            fatalError("accepted symlink")
        } catch ManagedInstallation.Failure.unsafePath {}
        print("PASS private app install, upgrade, rollback and symlink rejection")
    }
}
