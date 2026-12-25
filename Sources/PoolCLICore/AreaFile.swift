public import Foundation
@_spi(PoolCLI) import PoolSearch

/// GeoJSON points and polygons, or CSV `lat,lon[,name]`.
public enum AreaFile: Sendable {
    public static func load(_ url: URL, defaultRadius: Double) throws(QueryError) -> [Area] {
        try collection(url, defaultRadius: defaultRadius).areas
    }

    @_spi(PoolCLI) public static func collection(_ url: URL, defaultRadius: Double) throws(QueryError) -> AreaCollection {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw .invalidAreas("cannot read \(url.path): \(error.localizedDescription)")
        }
        let collection = url.pathExtension.lowercased() == "csv"
            ? try csvCollection(String(decoding: data, as: UTF8.self), radius: defaultRadius)
            : try geoJSONCollection(data, radius: defaultRadius)
        guard !collection.areas.isEmpty else { throw .invalidAreas("no points or polygons in \(url.lastPathComponent)") }
        return collection
    }

    static func csvCollection(_ text: String, radius: Double) throws(QueryError) -> AreaCollection {
        var areas = [Area](), features = [Data]()
        // A spreadsheet's export starts with a byte order mark, which would make the first latitude no number.
        let text = text.hasPrefix("\u{FEFF}") ? text.dropFirst() : text[...]
        for (number, line) in text.split(whereSeparator: \.isNewline).enumerated() {
            let fields = line.split(separator: ",", maxSplits: 2).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 2, let lat = Double(fields[0]), let lon = Double(fields[1]) else {
                if number == 0 { continue } // a header row
                throw .invalidAreas("line \(number + 1) is not lat,lon[,name]")
            }
            let center = try Coordinate(validating: lat, lon)
            let name = fields.count > 2 ? fields[2] : nil
            areas.append(Area(name: name, shape: .circle(center: center, radius: radius), feature: features.count))
            var feature: [String: Any] = ["type": "Feature", "geometry": ["type": "Point", "coordinates": [lon, lat]]]
            feature["properties"] = name.map { ["name": $0] } ?? [String: Any]()
            features.append((try? JSONSerialization.data(withJSONObject: feature)) ?? Data())
        }
        return AreaCollection(areas: areas, features: features)
    }

    static func geoJSONCollection(_ data: Data, radius: Double) throws(QueryError) -> AreaCollection {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw .invalidAreas("not JSON: \(error.localizedDescription)")
        }
        guard let object = root as? [String: Any] else { throw .invalidAreas("expected a GeoJSON object") }
        let features: [[String: Any]] = switch object["type"] as? String {
        case "FeatureCollection": object["features"] as? [[String: Any]] ?? []
        case "Feature": [object]
        default: [["type": "Feature", "geometry": object]]
        }
        var areas = [Area](), kept = [Data]()
        for feature in features {
            // Valid GeoJSON: it has no area, and the output still gives it back at its own number.
            guard let geometry = feature["geometry"] as? [String: Any] else {
                kept.append((try? JSONSerialization.data(withJSONObject: feature)) ?? Data())
                continue
            }
            let properties = feature["properties"] as? [String: Any]
            let name = (properties?["name"] ?? properties?["title"]) as? String
            var featureRadius = radius
            if let value = properties?["radius"], !(value is NSNull) {
                guard let given = value as? Double, given.isFinite, given > 0 else {
                    throw .invalidAreas("the radius of \(name.map { "\"\($0)\"" } ?? "an area") is not a positive number of meters")
                }
                featureRadius = given
            }
            let index = kept.count
            areas += try shapes(geometry).map { Area(name: name, shape: $0.withRadius(featureRadius), feature: index) }
            kept.append((try? JSONSerialization.data(withJSONObject: feature)) ?? Data())
        }
        return AreaCollection(areas: areas, features: kept)
    }

    private static func shapes(_ geometry: [String: Any]) throws(QueryError) -> [Area.Shape] {
        let coordinates = geometry["coordinates"]
        switch geometry["type"] as? String {
        case "Point":
            return [.circle(center: try point(coordinates), radius: 0)]
        case "MultiPoint":
            return try (coordinates as? [Any] ?? []).map { value throws(QueryError) in .circle(center: try point(value), radius: 0) }
        case "Polygon":
            guard let rings = coordinates as? [Any], let outer = try outerRing(rings) else { return [] }
            return [.polygon(try ring(outer))]
        case "MultiPolygon":
            var polygons = [Area.Shape]()
            for value in coordinates as? [Any] ?? [] {
                guard let rings = value as? [Any], let outer = try outerRing(rings) else { continue }
                polygons.append(.polygon(try ring(outer)))
            }
            return polygons
        case "GeometryCollection":
            var all = [Area.Shape]()
            for member in geometry["geometries"] as? [[String: Any]] ?? [] { all += try shapes(member) }
            return all
        default:
            return []
        }
    }

    /// A polygon's area is its outer ring: one with holes is refused, since photos inside a hole would count as inside.
    private static func outerRing(_ rings: [Any]) throws(QueryError) -> Any? {
        guard rings.count <= 1 else {
            throw .invalidAreas("a polygon has holes, which pool does not read: give the area without them, or each part as a polygon of its own")
        }
        return rings.first
    }

    // GeoJSON positions are [longitude, latitude].
    private static func point(_ value: Any?) throws(QueryError) -> Coordinate {
        guard let pair = value as? [Double], pair.count >= 2 else { throw .invalidAreas("a position is not [lon, lat]") }
        return try Coordinate(validating: pair[1], pair[0])
    }

    private static func ring(_ value: Any) throws(QueryError) -> [Coordinate] {
        let points = try (value as? [Any] ?? []).map { value throws(QueryError) in try point(value) }
        guard points.count >= 3 else { throw .invalidAreas("a polygon needs at least three points") }
        return points
    }
}

extension Area.Shape {
    fileprivate func withRadius(_ radius: Double) -> Area.Shape {
        if case .circle(let center, 0) = self { return .circle(center: center, radius: radius) }
        return self
    }
}
