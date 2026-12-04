internal import CoreGraphics
@preconcurrency internal import CoreML
public import Foundation
internal import ImageIO
internal import Vision
@_spi(PoolCLI) import PoolFaces

extension Benchmark {
    public struct FaceRow: Sendable, Codable {
        public var model: String
        /// The compute units of a Core ML model; nil for the vectors macOS makes itself.
        public var units: String?
        /// Megabytes on disk, for a model that ships as files.
        public var megabytes: Double?
        public var faces: Int
        public var samePairs: Int
        public var differentPairs: Int
        /// The share of pairs on the right side of the best single threshold.
        public var accuracy: Double
        public var threshold: Double
        /// How often a pair of one person's faces is more alike than a pair of two people's: 0.5 is chance.
        public var ranking: Double
        public var sameMedian: Double
        public var differentMedian: Double
        /// Milliseconds to make one face's vector once the model is warm.
        public var millisecondsPerFace: Double
    }

    public struct FaceReport: Sendable, Codable {
        public var device: String
        public var photos: Int
        public var people: Int
        public var rows: [FaceRow]
    }

    /// Tells how well each face model separates people on a folder of labelled photos: one subfolder
    /// per person, and only photos with exactly one face count. `folders` are converted open models
    /// (`face.mlpackage` or `.mlmodelc` with `pool-face-model.json`), each timed on every compute unit.
    @_spi(PoolCLI) public static func faces(photos root: URL, modelFolders folders: [URL], embedders: FaceEmbedders, progress: @Sendable (String) -> Void) async throws(PoolError) -> FaceReport {
        let manager = FileManager.default
        var files = [(person: String, url: URL)]()
        for person in (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?.sorted(by: { $0.path < $1.path }) ?? [] {
            for file in (try? manager.contentsOfDirectory(at: person, includingPropertiesForKeys: nil))?.sorted(by: { $0.path < $1.path }) ?? [] {
                files.append((person.lastPathComponent, file))
            }
        }
        guard !files.isEmpty else { throw .query(.invalidArgument("\(root.path) needs one subfolder of photos per person.")) }
        let images = files.compactMap { file -> (person: String, image: CGImage)? in
            guard let source = CGImageSourceCreateWithURL(file.url as CFURL, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
            ] as CFDictionary) else { return nil }
            return (file.person, image)
        }

        var prepared = [URL]()
        defer { for folder in prepared { try? manager.removeItem(at: folder) } }
        var candidates: [(name: String, units: String?, megabytes: Double?, embedder: any FaceEmbedder)] = []
        if let apple = embedders.appleEmbedder() { candidates.append((FaceEmbedders.appleSourceID, nil, nil, apple)) }
        candidates.append(("feature-print", nil, nil, FeaturePrintEmbedder()))
        for folder in folders {
            progress("Preparing \(folder.lastPathComponent)")
            let megabytes = (Double(manager.bytes(at: folder.appending(path: "face.mlpackage")) ?? 0) / 1_000_000 * 10).rounded() / 10
            let copy = manager.temporaryDirectory.appending(path: TemporaryFolders.faceBench + UUID().uuidString)
            prepared.append(copy)
            do {
                try manager.copyItem(at: folder, to: copy)
            } catch {
                throw .io(error.localizedDescription)
            }
            try await FaceModel.finish(copy, progress: progress)
            for units in ComputeUnits.allCases {
                let embedder: CoreMLFaceEmbedder
                do throws(FaceModelError) { embedder = try CoreMLFaceEmbedder(folder: copy, units: units.coreML) } catch { throw PoolError(error) }
                candidates.append((folder.lastPathComponent, units.rawValue, megabytes > 0 ? megabytes : nil, embedder))
            }
        }

        var rows = [FaceRow]()
        for candidate in candidates {
            progress("Measuring \(candidate.name)\(candidate.units.map { " on \($0)" } ?? "")")
            var vectors = [(person: String, values: [Float])](), times = [Double]()
            for (person, image) in images {
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                let landmarks = VNDetectFaceLandmarksRequest()
                guard (try? handler.perform([landmarks])) != nil, let found = landmarks.results, found.count == 1 else { continue }
                let photo = FacePhoto(image: image, handler: handler, faces: found)
                let start = ContinuousClock.now
                let vector = candidate.embedder.vectors(for: photo)?.first.flatMap(\.self)
                times.append((ContinuousClock.now - start).seconds * 1000)
                if let vector { vectors.append((person, vector.values)) }
            }
            var same = [Float](), different = [Float]()
            for one in vectors.indices {
                for other in vectors.indices where other > one {
                    let similarity = zip(vectors[one].values, vectors[other].values).reduce(Float(0)) { $0 + $1.0 * $1.1 }
                    if vectors[one].person == vectors[other].person { same.append(similarity) } else { different.append(similarity) }
                }
            }
            guard !same.isEmpty, !different.isEmpty else { continue }
            same.sort()
            different.sort()
            var best = (accuracy: 0.0, threshold: Float(0))
            for threshold in same + different {
                let right = same.count { $0 >= threshold } + different.count { $0 < threshold }
                let accuracy = Double(right) / Double(same.count + different.count)
                if accuracy > best.accuracy { best = (accuracy, threshold) }
            }
            var above = 0
            for value in same { above += different.count { $0 < value } }
            // The first calls load the model; the middle one of the rest is the steady cost.
            let warm = times.dropFirst(min(3, times.count - 1)).sorted()
            func rounded(_ value: Double, _ places: Double = 1000) -> Double { (value * places).rounded() / places }
            rows.append(FaceRow(
                model: candidate.name, units: candidate.units, megabytes: candidate.megabytes, faces: vectors.count,
                samePairs: same.count, differentPairs: different.count, accuracy: rounded(best.accuracy), threshold: rounded(Double(best.threshold)),
                ranking: rounded(Double(above) / Double(same.count * different.count), 10_000), sameMedian: rounded(Double(same[same.count / 2])),
                differentMedian: rounded(Double(different[different.count / 2])), millisecondsPerFace: rounded(warm[warm.count / 2], 100)))
        }
        return FaceReport(device: device, photos: images.count, people: Set(images.map(\.person)).count, rows: rows)
    }
}
