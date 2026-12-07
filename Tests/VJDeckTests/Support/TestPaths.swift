import Foundation

/// Paths in the source checkout, for tests that read fixtures or app resources.
/// Found by walking up from this file to the directory that holds project.yml,
/// so a test file works at any depth under Tests/VJDeckTests.
enum TestPaths {
    static let repositoryRoot: URL = {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while directory.path != "/" {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("project.yml").path) {
                return directory
            }
            directory.deleteLastPathComponent()
        }
        preconditionFailure("project.yml not found above \(#filePath)")
    }()

    static func fixture(_ name: String) -> URL {
        repositoryRoot.appendingPathComponent("Tests/Fixtures").appendingPathComponent(name)
    }
}
