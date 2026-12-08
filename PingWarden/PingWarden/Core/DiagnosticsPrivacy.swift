import Foundation

enum DiagnosticsPrivacy {
    static func targetDescription(
        selectedTargetID: String?,
        customTargetIDs: Set<String>
    ) -> String {
        guard let selectedTargetID, !selectedTargetID.isEmpty else {
            return "not selected"
        }
        return customTargetIDs.contains(selectedTargetID.lowercased())
            ? "custom (redacted)"
            : "built-in"
    }

    static func appLocation(bundlePath: String, homeDirectory: String) -> String {
        let home = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        if bundlePath.contains("/AppTranslocation/") { return "translocated" }
        if bundlePath.hasPrefix("/Volumes/") { return "disk_image_or_external_volume" }
        if bundlePath.hasPrefix("/Applications/") { return "applications" }
        if !home.isEmpty {
            if bundlePath.hasPrefix(home + "/Applications/") { return "user_applications" }
            if bundlePath.hasPrefix(home + "/Downloads/") { return "downloads" }
        }
        return "other"
    }

    static let launchdSummaryKeys = [
        "state", "job state", "runs", "last exit code", "last terminating signal",
        "program identifier", "spawn type", "parent bundle version",
    ]

    static func launchdJobSummary(launchctlOutput: String, exitStatus: Int32) -> String {
        // 113 is launchctl's "Could not find service".
        if exitStatus == 113 { return "not_loaded (launchctl exit 113)" }
        guard exitStatus == 0 else { return "unavailable (launchctl exit \(exitStatus))" }
        var values: [String: String] = [:]
        for line in launchctlOutput.split(separator: "\n") {
            // Top-level job properties sit one tab deep.
            guard line.hasPrefix("\t"), !line.hasPrefix("\t\t"),
                  let equals = line.range(of: " = ") else { continue }
            let key = line[line.startIndex..<equals.lowerBound].trimmingCharacters(in: .whitespaces)
            guard launchdSummaryKeys.contains(key), values[key] == nil else { continue }
            values[key] = line[equals.upperBound...].trimmingCharacters(in: .whitespaces)
        }
        let parts = launchdSummaryKeys.compactMap { key in values[key].map { "\(key)=\($0)" } }
        return parts.isEmpty ? "loaded (no summary fields)" : parts.joined(separator: "; ")
    }
}
