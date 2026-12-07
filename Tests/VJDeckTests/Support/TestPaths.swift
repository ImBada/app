import Foundation

/// Paths in the source checkout, for tests that read fixtures or app resources.
/// Tests call this instead of stripping components from their own `#filePath`,
/// so a test file works at any depth under Tests/VJDeckTests.
enum TestPaths {
    /// This file is Tests/VJDeckTests/Support/TestPaths.swift, so the repository
    /// root is three folders up. Update this if the file moves.
    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Support
        .deletingLastPathComponent() // VJDeckTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent()

    static func fixture(_ name: String) -> URL {
        repositoryRoot.appendingPathComponent("Tests/Fixtures").appendingPathComponent(name)
    }
}
