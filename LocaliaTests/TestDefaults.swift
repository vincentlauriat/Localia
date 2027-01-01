import Foundation

/// Preference suites for the tests, each stored in its own temporary folder.
///
/// A suite with a plain name leaves a file in `~/Library/Preferences`, even once its domain is removed. A suite named
/// by an absolute path is stored at that path, so the folder and everything in it can be deleted.
/// Keep this file identical in the LocaliaCore and app test targets.
enum TestDefaults {
    private static let prefix = "localia-test-defaults-"

    /// A new suite name for `UserDefaults(suiteName:)`. Give it back to `remove(_:)` when the test ends.
    static func makeSuite() -> String {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            fatalError("cannot create the test preferences folder: \(error)")
        }
        return folder.appendingPathComponent("defaults").path
    }

    /// Deletes the suite and its folder. Ignores any name `makeSuite()` did not build: an empty one would otherwise
    /// point at a folder that is not ours.
    static func remove(_ suite: String) {
        let folder = URL(fileURLWithPath: suite).deletingLastPathComponent()
        guard suite.hasPrefix("/"), folder.lastPathComponent.hasPrefix(prefix) else { return }
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
}
