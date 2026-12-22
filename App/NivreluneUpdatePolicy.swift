import Foundation

enum NivreluneUpdatePolicy {
    static let driverInfoURL: URL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/Nivrelune.driver/Contents/Info.plist")
    static let firstDriverFeedVersion: Int = 4
    static let feedBaseURL: URL = URL(string: "https://github.com/ymuichiro/nivrelune/releases/latest/download/")!

    static func installedDriverVersion(infoURL: URL) -> Int? {
        UpdatePolicy.installedBundleVersion(infoURL: infoURL, identifier: "jp.nivrelune.driver")
    }

    static func feedURL(driverInfoURL: URL, canReplaceApp: Bool) -> URL {
        if canReplaceApp, let version = installedDriverVersion(infoURL: driverInfoURL), version >= firstDriverFeedVersion {
            return feedBaseURL.appendingPathComponent("appcast-driver-\(version).xml")
        }
        return feedBaseURL.appendingPathComponent("appcast.xml")
    }

    // The signed feed binds each asset to the driver's build via the filename.
    // A package is accepted only when a driver install or change is required.
    static func permitsUpdate(file: URL, installationType: String, installedDriverVersion: Int?, canReplaceApp: Bool) -> Bool {
        guard file.scheme == "https", file.host == "github.com",
              file.path.hasPrefix("/ymuichiro/nivrelune/releases/download/") else { return false }
        let parts: [String] = file.deletingPathExtension().lastPathComponent.components(separatedBy: "-driver-")
        guard parts.count == 2, parts[0].hasPrefix("Nivrelune-"),
              parts[1].hasSuffix("-release"),
              let build = Int(parts[1].dropLast("-release".count)), build >= firstDriverFeedVersion,
              parts[1] == "\(build)-release" else { return false }
        switch installationType {
        case "application":
            return file.pathExtension == "zip" && canReplaceApp && installedDriverVersion == build
        case "package":
            return file.pathExtension == "pkg" && (installedDriverVersion ?? 0) < build
        default:
            return false
        }
    }
}
