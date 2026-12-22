import Darwin
import Foundation

@main
private enum UpdatePolicyTests {
    static func main() throws {
        let manager: FileManager = .default
        let root: URL = manager.temporaryDirectory.appendingPathComponent("update-policy-" + UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let driverInfo: URL = root.appendingPathComponent("Info.plist")
        func writeDriver(id: String = "jp.nivrelune.driver", version: String) throws {
            let data: Data = try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": id, "CFBundleVersion": version],
                format: .xml, options: 0
            )
            try data.write(to: driverInfo)
        }
        func feed(writable: Bool = true) -> String {
            NivreluneUpdatePolicy.feedURL(driverInfoURL: driverInfo, canReplaceApp: writable).lastPathComponent
        }
        precondition(feed() == "appcast.xml")
        try writeDriver(version: "4")
        precondition(feed() == "appcast-driver-4.xml")
        precondition(feed(writable: false) == "appcast.xml")
        try writeDriver(version: "37")
        precondition(feed() == "appcast-driver-37.xml")
        try writeDriver(version: "3")
        precondition(feed() == "appcast.xml")
        for invalid in ["0", "-4", "4.0", "4/other", "4\n", "", "99999999999999999999999999"] {
            try writeDriver(version: invalid)
            precondition(NivreluneUpdatePolicy.installedDriverVersion(infoURL: driverInfo) == nil)
            precondition(feed() == "appcast.xml")
        }
        try writeDriver(id: "other.bundle", version: "4")
        precondition(feed() == "appcast.xml")
        try Data("invalid plist".utf8).write(to: driverInfo)
        precondition(feed() == "appcast.xml")

        let app: URL = root.appendingPathComponent("Fixture.app")
        try manager.createDirectory(at: app, withIntermediateDirectories: false)
        if geteuid() != 0 {
            precondition(UpdatePolicy.canReplaceApp(at: app))
            try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: app.path)
            precondition(!UpdatePolicy.canReplaceApp(at: app))
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: app.path)
            try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
            precondition(!UpdatePolicy.canReplaceApp(at: app))
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        }
        precondition(!UpdatePolicy.canReplaceApp(at: root.appendingPathComponent("Missing.app")))
        let archive: URL = URL(string: "https://github.com/ymuichiro/nivrelune/releases/download/v2.0.0/Nivrelune-2.0.0-driver-37-release.zip")!
        let package: URL = archive.deletingPathExtension().appendingPathExtension("pkg")
        precondition(NivreluneUpdatePolicy.permitsUpdate(file: archive, installationType: "application", installedDriverVersion: 37, canReplaceApp: true))
        precondition(!NivreluneUpdatePolicy.permitsUpdate(file: archive, installationType: "application", installedDriverVersion: 4, canReplaceApp: true))
        precondition(!NivreluneUpdatePolicy.permitsUpdate(file: archive, installationType: "application", installedDriverVersion: 37, canReplaceApp: false))
        precondition(NivreluneUpdatePolicy.permitsUpdate(file: package, installationType: "package", installedDriverVersion: nil, canReplaceApp: true))
        precondition(NivreluneUpdatePolicy.permitsUpdate(file: package, installationType: "package", installedDriverVersion: 4, canReplaceApp: true))
        precondition(!NivreluneUpdatePolicy.permitsUpdate(file: package, installationType: "package", installedDriverVersion: 37, canReplaceApp: true))
        precondition(!NivreluneUpdatePolicy.permitsUpdate(file: archive, installationType: "package", installedDriverVersion: 4, canReplaceApp: true))
        precondition(!NivreluneUpdatePolicy.permitsUpdate(file: package, installationType: "application", installedDriverVersion: 37, canReplaceApp: true))
        precondition(!NivreluneUpdatePolicy.permitsUpdate(file: package, installationType: "package", installedDriverVersion: 38, canReplaceApp: true))
        precondition(!UpdatePolicy.isValidPublicKey(nil))
        precondition(!UpdatePolicy.isValidPublicKey("not base64"))
        precondition(!UpdatePolicy.isValidPublicKey(Data(repeating: 1, count: 31).base64EncodedString()))
        precondition(UpdatePolicy.isValidPublicKey(Data(repeating: 1, count: 32).base64EncodedString()))
        print("PASS installed-driver feed selection, invalid metadata fallback, app writability, and public key configuration")
    }
}
