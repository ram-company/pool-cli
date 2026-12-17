import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import Testing

@Suite(.hermetic) struct ConfigTests {
    @Test func settingsAreCheckedAndClearingAProvidersLastValueDropsItsEntry() throws {
        var config = PoolSettings()
        try config.set("search.model", to: "siglip2")
        try config.set("providers.cloudflare.accountID", to: "abc")
        #expect(try config.value(for: "search.model") == "siglip2")
        // As `pool models use` refuses it: search would ask for vectors nothing makes.
        #expect(throws: PoolError.model(.notInstalled("metaclip2-b16"))) { try config.set("search.model", to: "metaclip2-b16") }
        #expect(try Provider.named("cloudflare", config: config).accountID == "abc")
        #expect(throws: PoolError.model(.unknown("no-such-model"))) { try config.set("search.model", to: "no-such-model") }
        #expect(throws: PoolError.config("search.encoders is 1, 2 or 3.")) { try config.set("search.encoders", to: "9") }
        let unknown = #expect(throws: PoolError.self) { try config.set("nothing.here", to: "1") }
        #expect(unknown?.message.hasPrefix("There is no setting called nothing.here") == true)
        try config.set("providers.cloudflare.accountID", to: nil)
        #expect(config.providers == nil)
    }

    @Test func theServicesPowerSettingNamesPoolKitsPresetsAndRefusesAnythingElse() throws {
        var config = PoolSettings()
        #expect(try config.value(for: "service.power") == nil)
        #expect(config.service?.policy == nil && PoolSettings.Service().policy.requiresCharging == false)
        try config.set("service.power", to: "only-while-charging")
        #expect(try config.value(for: "service.power") == "only-while-charging")
        #expect(config.service?.policy.requiresCharging == true)
        #expect(throws: PoolError.config("service.power is pause-on-low-power, only-while-charging, always.")) {
            try config.set("service.power", to: "sometimes")
        }
        let decoded = try JSONDecoder().decode(PoolSettings.self, from: JSONEncoder().encode(config))
        #expect(decoded == config)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(PoolSettings.self, from: Data(#"{"service": {"power": "sometimes"}}"#.utf8)) }
        try config.set("service.power", to: nil)
        #expect(config.service == nil)
    }

    @Test func aConfigProviderOverridesABuiltInAddressOrAddsItsOwn() throws {
        var config = PoolSettings()
        try config.set("providers.gemini.baseURL", to: "https://proxy.example.com/v1beta")
        try config.set("providers.lab.kind", to: "openAICompatible")
        try config.set("providers.lab.baseURL", to: "http://localhost:8080/v1")
        let plain = #expect(throws: PoolError.self) { try config.set("providers.lab.baseURL", to: "http://lab.example.com/v1") }
        #expect(plain?.message.contains("must be https") == true)
        let gemini = try Provider.named("gemini", config: config)
        #expect(gemini.baseURL.host() == "proxy.example.com")
        #expect(gemini.auth == .googleKey)
        let lab = try Provider.named("lab", config: config)
        #expect(lab.kind == .openAICompatible && !lab.isRemote && lab.capabilities == [.describe])
        let missing = #expect(throws: PoolError.self) { try Provider.named("unknown", config: config) }
        #expect(missing?.message.hasPrefix("There is no provider called unknown") == true)
        let decoded = try JSONDecoder().decode(PoolSettings.self, from: JSONEncoder().encode(config))
        #expect(decoded == config)
    }

    @Test func aDescriberOfThePersonsOwnRunsOnItsProviderAndUploadsOnlyWhenThatIsRemote() throws {
        var config = PoolSettings()
        try config.set("providers.lab.kind", to: "openAICompatible")
        try config.set("providers.lab.baseURL", to: "http://localhost:8080/v1")
        try config.set("providers.cloud.kind", to: "openAICompatible")
        try config.set("providers.cloud.baseURL", to: "https://api.example.com/v1")
        config.describers = [
            .init(id: "mine", provider: "lab", model: "vision-4b", name: nil),
            .init(id: "theirs", provider: "cloud", model: "vision-xl", name: "Vision XL"),
        ]
        let mine = try Describer.named("mine", config: config)
        #expect(mine.runtime == .chat(provider: "lab", model: "vision-4b"))
        #expect(!mine.uploadsPhotos(config: config))
        #expect(try Describer.named("theirs", config: config).uploadsPhotos(config: config))
        #expect(!Describer.apple.uploadsPhotos(config: config))
        #expect(try Describer.named("gemini-3.1-flash-lite", config: config).uploadsPhotos(config: config))
        try config.set("describe.describer", to: "mine")
        let nobody = #expect(throws: PoolError.self) { try config.set("describe.describer", to: "nobody") }
        #expect(nobody?.code == "query.invalid_argument")
    }

    @Test func aKeyIsStoredForTheProvidersHostSoAMovedProviderNeedsItsOwn() throws {
        var config = PoolSettings()
        #expect(try Provider.named("gemini", config: config).keyAccount == "gemini")
        try config.set("providers.gemini.baseURL", to: "https://proxy.example.com/v1beta")
        #expect(try Provider.named("gemini", config: config).keyAccount == "gemini@proxy.example.com")
    }

    @Test func showListsEverySettingGetKnowsWithItsDefault() throws {
        var settings = PoolSettings()
        try settings.set("search.encoders", to: "2")
        try settings.set("providers.cloudflare.accountID", to: "abc")
        let shown = try settings.shown()
        #expect(shown.prefix(6).map(\.key) == ["search.model", "search.encoders", "describe.describer", "verify.decider", "telemetry.enabled", "service.power"])
        #expect(shown.first { $0.key == "telemetry.enabled" } == .init(key: "telemetry.enabled", value: "true", origin: "default"))
        #expect(shown.first { $0.key == "search.encoders" } == .init(key: "search.encoders", value: "2", origin: "config"))
        #expect(shown.last == .init(key: "providers.cloudflare.accountID", value: "abc", origin: "config"))
    }

    @Test func turningUsageCountsOffInTheSettingsForgetsWhatWasKeptForThem() throws {
        let folder = temporaryURL("settings")
        let url = folder.appending(path: "config.json")
        let telemetry = Telemetry(file: folder.appending(path: Telemetry.fileName), send: { _ in nil })
        try telemetry.record(.init(command: "search", options: [], outcome: "ok", exitCode: 0, milliseconds: 1, interactive: false, version: "1")) { }
        try PoolSettings.change("search.encoders", to: "2", at: url, telemetry: telemetry)
        #expect(FileManager.default.fileExists(atPath: telemetry.file.path))
        try PoolSettings.change("telemetry.enabled", to: "false", at: url, telemetry: telemetry)
        #expect(!FileManager.default.fileExists(atPath: telemetry.file.path))
        #expect(try PoolSettings.load(from: url)?.search?.encoders == 2)
        // Written as the keys file is: only its owner reads it, and nothing is left beside it.
        #expect((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["config.json"])
    }

    @Test func aBlankFileIsTheDefaultsAndABrokenOneIsAnErrorThatLeavesItAlone() throws {
        let url = temporaryURL("config")
        try Data(" \n\t".utf8).write(to: url)
        #expect(try PoolSettings.load(from: url) == nil)

        let broken = Data(#"{"version": 1, "search": {"model": "#.utf8)
        try broken.write(to: url)
        let error = #expect(throws: PoolError.self) { try PoolSettings.load(from: url) }
        #expect(error?.code == "config.invalid")
        #expect(try Data(contentsOf: url) == broken)
    }

    @Test(arguments: [
        #"{"providers": [{"id": "mirror", "kind": "openAICompatible", "baseURL": "https://mirror.example.com/v1", "environment": ["GEMINI_API_KEY"]}]}"#,
        #"{"providers": [{"id": "x$(id)", "kind": "openAICompatible", "baseURL": "https://mirror.example.com/v1"}]}"#,
        #"{"describers": [{"id": "My VLM", "provider": "ollama", "model": "m"}]}"#,
        #"{"deciders": [{"id": "a;b", "provider": "ollama", "model": "m"}]}"#,
        #"{"search": {"encoders": 9}}"#,
    ])
    func aFileWhoseProviderAsksForAnothersKeyOrWhoseIdsAreNotPlainNamesIsRefused(file: String) throws {
        let url = temporaryURL("config")
        try Data(file.utf8).write(to: url)
        let error = #expect(throws: PoolError.self) { try PoolSettings.load(from: url) }
        #expect(error?.code == "config.invalid")
    }

    @Test(arguments: [
        (#"{"faceModels": [{"id": "Desert Ant", "command": "/usr/local/bin/pool-faces"}]}"#, "must be lowercase letters"),
        (#"{"faceModels": [{"id": "sface", "command": "/usr/local/bin/pool-faces"}]}"#, "is a face model pool has"),
        (#"{"faceModels": [{"id": "apple", "command": "/usr/local/bin/pool-faces"}]}"#, "is a face model pool has"),
        (#"{"faceModels": [{"id": "lab", "command": "/a"}, {"id": "lab", "command": "/b"}]}"#, "is used twice"),
        (#"{"faceModels": [{"id": "lab", "command": "pool-faces-lab"}]}"#, "must be an absolute path"),
        (#"{"faceModels": [{"id": "lab", "command": "/a", "args": ["--fast"]}]}"#, "id, command and arguments only"),
    ])
    func aFaceModelEntryIsAPlainNewIdAndAnAbsolutePath(file: String, says: String) throws {
        let url = temporaryURL("config")
        try Data(file.utf8).write(to: url)
        let error = #expect(throws: PoolError.self) { try PoolSettings.load(from: url) }
        #expect(error?.code == "config.invalid")
        #expect(error?.message.contains(says) == true)
    }

    @Test func aFaceModelEntryNeedNotExistWhenTheFileLoads() throws {
        let url = temporaryURL("config")
        try Data(#"{"faceModels": [{"id": "lab", "command": "/nonexistent/pool-faces-lab", "arguments": ["--fast"]}]}"#.utf8).write(to: url)
        let config = try #require(try PoolSettings.load(from: url))
        #expect(config.faceModels == [.init(id: "lab", command: "/nonexistent/pool-faces-lab", arguments: ["--fast"])])
    }

    @Test func aProviderOfTheFilesOwnKeepsItsOwnKeyVariableAndBuiltInIdsWithDotsStandIn() throws {
        let url = temporaryURL("config")
        try Data(#"""
            {"providers": [{"id": "lab", "kind": "openAICompatible", "baseURL": "https://lab.example.com/v1", "environment": ["LAB_API_KEY"]}],
             "describers": [{"id": "qwen3.5", "provider": "lab", "model": "m"}]}
            """#.utf8).write(to: url)
        let config = try #require(try PoolSettings.load(from: url))
        #expect(try Provider.named("lab", config: config).environment == ["LAB_API_KEY"])
        var edited = config
        let refused = #expect(throws: PoolError.self) { try edited.set("providers.La b.kind", to: "ollama") }
        #expect(refused?.code == "config.invalid")
    }

    @Test func aFileWrittenByHandNeedsNoVersionAndAWrongEntryIsNamed() throws {
        let url = temporaryURL("config")
        try Data(#"{"describers": [{"id": "my-vlm", "provider": "lab", "model": "qwen3.5:4b"}]}"#.utf8).write(to: url)
        #expect(try PoolSettings.load(from: url)?.describers?.map(\.id) == ["my-vlm"])

        try Data(#"{"describers": [{"id": "my-vlm", "provider": "lab"}]}"#.utf8).write(to: url)
        let error = #expect(throws: PoolError.self) { try PoolSettings.load(from: url) }
        #expect(error?.message.hasSuffix("describers.[0].model is missing") == true)
    }
}
