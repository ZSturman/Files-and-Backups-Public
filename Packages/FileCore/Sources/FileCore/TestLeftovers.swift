import Foundation

/// Demo files that earlier isolated UI test runs left in the app's temporary folder. The app removes them itself
/// at the start of the next isolated run; nothing else may (macOS protects an app's container).
public enum TestLeftovers {
    /// Only names the test mode makes: a fixed folder, or a known prefix followed by a full UUID.
    /// Named test states (`-FBUITestState`) survive relaunch on purpose and are kept.
    public static func isLeftover(_ name: String) -> Bool {
        if name == "UITestDownloads" || name == "UITest" { return true }
        return ["FilesBackupsUITest-", "fixture-"].contains { name.hasPrefix($0) && UUID(uuidString: String(name.dropFirst($0.count))) != nil }
    }

    /// Returns the names removed. Links are removed, never followed.
    @discardableResult
    public static func remove(in temporaryFolder: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temporaryFolder.path)) ?? []
        return names.filter(isLeftover).filter {
            (try? FileManager.default.removeItem(at: temporaryFolder.appendingPathComponent($0))) != nil
        }
    }
}
