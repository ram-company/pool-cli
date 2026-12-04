import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import PoolDownloadsTesting
import Testing

/// The installs fetch through a downloader; a canned one shows what they ask for and what each
/// failure becomes. The model install's own tests live beside it in PoolModelsSigLIPTests.
@Suite(.hermetic) struct DownloadTests {
    let data = temporaryURL("downloads")

    @Test func aModelDownloadFailureIsPoolsOwn() {
        #expect(PoolError(ModelError.downloadFailed("offline")) == .model(.downloadFailed("offline")))
    }
}
