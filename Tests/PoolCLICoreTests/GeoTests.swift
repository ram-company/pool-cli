import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import Testing

@Suite(.hermetic) struct GeoTests {
    @Test func geoJSONPointsTakeTheDefaultRadiusAndPolygonsKeepTheirShape() throws {
        let json = """
        {"type":"FeatureCollection","features":[
          {"type":"Feature","properties":{"name":"Love Park"},"geometry":{"type":"Point","coordinates":[-75.1652,39.9543]}},
          {"type":"Feature","properties":{"name":"Plaza","radius":40},"geometry":{"type":"Point","coordinates":[-75.0,39.9]}},
          {"type":"Feature","properties":{"name":"Lot"},"geometry":{"type":"Polygon","coordinates":[[[0,0],[0,1],[1,1],[1,0],[0,0]]]}}
        ]}
        """
        let areas = try AreaFile.geoJSONCollection(Data(json.utf8), radius: 100).areas
        #expect(areas.count == 3)
        #expect(areas[0].shape == .circle(center: Coordinate(latitude: 39.9543, longitude: -75.1652), radius: 100))
        #expect(areas[1].shape == .circle(center: Coordinate(latitude: 39.9, longitude: -75.0), radius: 40))
        #expect(areas[2].match(Coordinate(latitude: 0.5, longitude: 0.5)) != nil)
        #expect(areas[2].match(Coordinate(latitude: 1.5, longitude: 0.5)) == nil)
    }

    @Test func aFeatureWithoutGeometryKeepsItsPlace() throws {
        let json = #"{"type":"FeatureCollection","features":[{"type":"Feature","geometry":null,"properties":{"name":"Nowhere"}},{"type":"Feature","geometry":{"type":"Point","coordinates":[1,1]},"properties":{"name":"Spot"}}]}"#
        let collection = try AreaFile.geoJSONCollection(Data(json.utf8), radius: 100)
        #expect(collection.features.count == 2)
        #expect(collection.areas.map(\.name) == ["Spot"] && collection.areas.map(\.feature) == [1])
    }

    @Test func aPolygonWithHolesAndARadiusThatIsNoDistanceAreRefused() throws {
        let holed = #"{"type":"Polygon","coordinates":[[[0,0],[0,4],[4,4],[4,0],[0,0]],[[1,1],[1,2],[2,2],[2,1],[1,1]]]}"#
        let multi = #"{"type":"MultiPolygon","coordinates":[[[[0,0],[0,4],[4,4],[4,0],[0,0]],[[1,1],[1,2],[2,2],[2,1],[1,1]]]]}"#
        for json in [holed, multi] {
            #expect(throws: QueryError.self) { try AreaFile.geoJSONCollection(Data(json.utf8), radius: 100) }
        }
        for radius in ["-5", "0", "\"far\""] {
            let json = #"{"type":"Feature","properties":{"name":"Spot","radius":\#(radius)},"geometry":{"type":"Point","coordinates":[1,1]}}"#
            #expect(throws: QueryError.self) { try AreaFile.geoJSONCollection(Data(json.utf8), radius: 100) }
        }
        // A blank column a map tool exports is no radius: the default holds.
        let blank = #"{"type":"Feature","properties":{"name":"Spot","radius":null},"geometry":{"type":"Point","coordinates":[1,1]}}"#
        #expect(try AreaFile.geoJSONCollection(Data(blank.utf8), radius: 100).areas.map(\.shape) == [.circle(center: Coordinate(latitude: 1, longitude: 1), radius: 100)])
    }

    @Test func aByteOrderMarkDoesNotCostTheFirstArea() throws {
        let file = temporaryURL("areas").appendingPathExtension("csv")
        try Data("\u{FEFF}41.7,44.8,First\n41.8,44.9,Second\n".utf8).write(to: file)
        #expect(try AreaFile.load(file, defaultRadius: 80).map(\.name) == ["First", "Second"])
    }

    @Test func csvSkipsAHeaderRow() throws {
        let areas = try AreaFile.csvCollection("lat,lon,name\n39.95,-75.16,Love Park\n", radius: 80).areas
        #expect(areas == [Area(name: "Love Park", shape: .circle(center: Coordinate(latitude: 39.95, longitude: -75.16), radius: 80))])
    }
}

@Suite(.hermetic) struct CreatorTests {
    @Test func namesStandForTheirBundleIDsAndUnknownIDsForThemselves() {
        #expect(Creator.bundleIDs(matching: "x") == ["com.atebits.tweetie2", "x"])
        #expect(Creator.bundleIDs(matching: " Camera ") == ["com.apple.camera", "camera"])
        #expect(Creator.appName("com.example.app") == "com.example.app")
    }
}

@Suite(.hermetic) struct OutputTests {
    /// In a process of its own, with the calendar a Mac in Thailand uses.
    @Test func aDateIsWrittenInTheGregorianYearWhateverTheMacsCalendar() async {
        await #expect(processExitsWith: .success) {
            UserDefaults.standard.setVolatileDomain(["AppleLocale": "th_TH@calendar=buddhist"], forName: UserDefaults.argumentDomain)
            precondition(Calendar.current.identifier == .buddhist)
            precondition(DateFormatter.fixed("yyyy").string(from: Date(timeIntervalSince1970: 1_000_000_000)) == "2001")
        }
    }

    @Test func terminalTextLosesControlCodesAndDirectionOverridesButKeepsLetters() {
        #expect(Output.terminalSafe("Skate\u{1B}[2J park\u{202E}gpj.exe\u{E0041}") == "Skate[2J parkgpj.exe")
        #expect(Output.terminalSafe("Тбилиси 🛹") == "Тбилиси 🛹")
        // The joiners are spelling, not tricks: the rest of the invisible marks still go.
        #expect(Output.terminalSafe("a\u{200B}b\u{200C}c\u{200D}d\u{200E}e\u{200F}f\u{FEFF}") == "ab\u{200C}c\u{200D}def")
    }

    @Test func errorsCarryTheCommandThatFixesThem() {
        #expect(PoolError.access(.notDetermined).next.map(\.command) == ["pool permissions request"])
        #expect(PoolError.model(.keyMissing("x y")).next.map(\.command) == ["pool keys set 'x y'"])
    }

    @Test func aNumberThatIsNotOneStillEncodes() {
        #expect(Output.json(["score": Double.nan]) == #"{"score":"NaN"}"#)
    }

    @Test func aSuggestedCommandKeepsOptionsBeforeTheTerminatorAndCarriesNoAgreement() {
        #expect(Argv.rerun(setting: "--offset", to: "1", in: ["search", "--limit", "1", "--", "a dog"]) == "pool search --limit 1 --offset 1 -- 'a dog'")
        #expect(Argv.rerun(setting: "--offset", to: "20", in: ["search", "a dog", "--offset=10"]) == "pool search 'a dog' --offset 20")
        #expect(Argv.rerun(setting: "--partial", to: nil, in: ["label", "--accept-upload", "--not", "a selfie"]) == "pool label --not 'a selfie' --partial")
        #expect(Argv.rerun(dropping: "--model", in: ["search", "--model", "x", "--accept-license", "--", "--model"]) == "pool search -- --model")
    }
}

/// Places for the store's tests; the gazetteer's own tests live with PoolPlacesGeoNames.
enum PlacesTests {
    static func place(_ id: Int64, _ name: String, population: Int, _ latitude: Double, _ longitude: Double, names: [String] = []) -> Places.Place {
        Places.Place(
            id: id, name: name, names: [name] + names, region: "Tbilisi", countryCode: "GE", country: "Georgia",
            population: population, coordinate: Coordinate(latitude: latitude, longitude: longitude),
        )
    }
}
