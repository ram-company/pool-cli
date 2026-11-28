import Foundation
import Testing

/// Points the settings file and pool's data folder at a temp folder before the suite runs, so no test
/// reads the developer's `~/.config/pool/config.json`, their index, their models or their place files.
///
/// Every suite takes it: the data folder is read once per process, so the first suite to run decides it.
struct HermeticEnvironment: SuiteTrait, TestScoping {
    private static let ready: Void = {
        let root = FileManager.default.temporaryDirectory.appending(path: "pool-tests-\(getpid())")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("POOL_CONFIG", root.appending(path: "config.json").path, 1)
        setenv("POOL_DATA", root.path, 1)
        setenv("POOL_DATABASE", root.appending(path: "index.sqlite").path, 1)
        // The environment is set once, here: changing it while other suites read it is undefined.
        setenv("GEMINI_API_KEY", "test-key", 1)
        setenv("POOL_TEST_CLEF_KEY", "secret", 1)
        for name in ["POOL_PLACE_OUTLINES", "CLOUDFLARE_ACCOUNT_ID", "VOYAGE_API_KEY", "GOOGLE_API_KEY"] { unsetenv(name) }
    }()

    @concurrent func provideScope(for test: Test, testCase: Test.Case?, performing function: @concurrent @Sendable () async throws -> Void) async throws {
        _ = Self.ready
        try await function()
    }
}

extension Trait where Self == HermeticEnvironment {
    static var hermetic: Self { Self() }
}
