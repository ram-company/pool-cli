import ArgumentParser
@testable import pool
import Testing

/// The commands as `pool` registers them, read through their help.
@Suite(.hermetic) struct CommandSurfaceTests {
    /// Every command with the words that run it.
    private func commands() -> [(path: String, type: any ParsableCommand.Type)] {
        var found = [(path: String, type: any ParsableCommand.Type)]()
        func walk(_ command: any ParsableCommand.Type, path: [String]) {
            found.append((path.joined(separator: " "), command))
            for child in command.configuration.subcommands { walk(child, path: path + [child._commandName]) }
        }
        walk(Pool.self, path: ["pool"])
        return found
    }

    private func help(_ command: any ParsableCommand.Type) -> String {
        command.helpMessage(includeHidden: false, columns: 10_000)
    }

    @Test func everyListingTakesALimitAndAnOffset() {
        // These take a listing's formats without listing a library: the photos named on the line, a full screen.
        let exempt: Set = ["pool show", "pool people review"]
        let listings = commands().filter { command in
            command.type.configuration.shouldDisplay && help(command.type).contains("json|ndjson|table|ids") && !exempt.contains(command.path)
        }
        #expect(listings.count > 15)
        for listing in listings {
            let text = help(listing.type)
            #expect(text.contains("--limit <n>") && text.contains("--offset <n>"), "\(listing.path) lists without --limit and --offset")
        }
    }

    @Test func aResultsKindIsItsMediaTypeAndTheHelpSaysWhatAScreenshotIs() {
        let text = help(SearchCommand.self)
        #expect(text.contains("A result's `kind` is its media type (photo, live, video): a screenshot is a photo with `screenshot: true`"))
    }

    @Test func similarAndMinScoreSayTheirScoresAreOnAnotherScale() {
        #expect(help(SimilarCommand.self).contains("never carry a --min-score from one to the other"))
        #expect(help(SearchCommand.self).contains("Drop matches scoring below this, on `pool similar` too."))
    }

    @Test func searchAsksForSeveralShortWordingsAndSaysHybridScoresAreNotInOrder() {
        let text = help(SearchCommand.self)
        #expect(text.contains("Give several short wordings: they are averaged, which beats one long wording."))
        #expect(text.contains("`score` stays the image's similarity, so scores are not in order."))
    }
}
