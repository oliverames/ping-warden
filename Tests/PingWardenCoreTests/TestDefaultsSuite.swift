import Foundation

enum TestDefaultsSuite {
    static func name(_ prefix: String) -> String {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("PingWardenTestDefaults", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(prefix).\(UUID().uuidString)").path
    }
}
