import Foundation

enum HelperBundleValidator {
    enum ValidationFailure: Equatable {
        case unsuitableLocation(path: String)
        case binaryMissing(path: String)
        case plistMissing(path: String)
        case binaryNotExecutable(path: String)

        var userMessage: String {
            switch self {
            case .unsuitableLocation:
                return "Quit Ping Warden, move it to Applications, and open it from there before setting up or repairing Ping Protection. macOS can prevent its background helper from starting in Downloads, Desktop, Documents, or a temporary downloaded-app location. Your settings and license will stay saved."
            case .binaryMissing:
                return "Helper binary not found in app bundle.\n\nPlease reinstall the app."
            case .plistMissing:
                return "Helper configuration not found in app bundle.\n\nPlease reinstall the app."
            case .binaryNotExecutable:
                return "Helper binary is not executable.\n\nPlease reinstall the app."
            }
        }

        var userTitle: String {
            if case .unsuitableLocation = self { return "Move Ping Warden to Applications" }
            return "Ping Warden Needs to Be Reinstalled"
        }

        var isDamagedBundle: Bool {
            if case .unsuitableLocation = self { return false }
            return true
        }

        var path: String {
            switch self {
            case .unsuitableLocation(let path),
                 .binaryMissing(let path),
                 .plistMissing(let path),
                 .binaryNotExecutable(let path):
                return path
            }
        }
    }

    static func validate(
        appBundlePath: String,
        helperPlistName: String,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> ValidationFailure? {
        let bundleURL = URL(fileURLWithPath: appBundlePath).standardizedFileURL.resolvingSymlinksInPath()
        let home = URL(fileURLWithPath: homeDirectory).standardizedFileURL.resolvingSymlinksInPath()
        let protectedFolders = ["Downloads", "Desktop", "Documents"]
        if bundleURL.pathComponents.contains("AppTranslocation") || protectedFolders.contains(where: {
            let folderURL = home.appendingPathComponent($0).standardizedFileURL.resolvingSymlinksInPath()
            return bundleURL.path.hasPrefix(folderURL.path + "/")
        }) {
            return .unsuitableLocation(path: appBundlePath)
        }

        let helperBinaryPath = "\(appBundlePath)/Contents/MacOS/PingWardenHelper"
        let helperPlistPath = "\(appBundlePath)/Contents/Library/LaunchDaemons/\(helperPlistName)"

        if !fileManager.fileExists(atPath: helperBinaryPath) {
            return .binaryMissing(path: helperBinaryPath)
        }
        if !fileManager.fileExists(atPath: helperPlistPath) {
            return .plistMissing(path: helperPlistPath)
        }
        if !fileManager.isExecutableFile(atPath: helperBinaryPath) {
            return .binaryNotExecutable(path: helperBinaryPath)
        }
        return nil
    }
}
