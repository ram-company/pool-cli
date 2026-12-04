internal import CoreGraphics
@preconcurrency internal import CoreML
public import Foundation
internal import Vision
@_spi(PoolCLI) import PoolFaces

/// Vision's general image vector of the upright face crop. It is not trained to tell people apart;
/// it is here only so a benchmark can show what an identity model gains over it.
struct FeaturePrintEmbedder: FaceEmbedder {
    static let sourceID = "feature-print"
    var source: String { Self.sourceID }
    var revision: String { "\(VNGenerateImageFeaturePrintRequest.defaultRevision)" }

    func vectors(for photo: FacePhoto) -> [FaceVector?]? {
        let width = Double(photo.image.width), height = Double(photo.image.height), side = 224.0
        return photo.faces.map { face in
            // The box with a fifth more on each side, the head's tilt removed.
            let box = face.boundingBox
            let size = Double(max(box.width * width, box.height * height)) * 1.4
            let roll = face.roll?.doubleValue ?? 0, scale = side / size
            let centre = CGPoint(x: box.midX * width, y: (1 - box.midY) * height)
            let transform = CGAffineTransform(translationX: -centre.x, y: -centre.y)
                .concatenating(CGAffineTransform(rotationAngle: roll))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: side / 2, y: side / 2))
            guard let crop = FacePoints.crop(photo.image, transform: transform, side: Int(side))?.makeImage() else { return nil }
            let request = VNGenerateImageFeaturePrintRequest()
            request.imageCropAndScaleOption = .scaleFill
            guard (try? VNImageRequestHandler(cgImage: crop, options: [:]).perform([request])) != nil,
                  let observation = request.results?.first, observation.elementType == .float else { return nil }
            let values = observation.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            return FaceVector(source: source, revision: revision, confidence: nil, values: Search.normalized(values))
        }
    }
}

extension FaceModel {
    static let root = PoolData.directory.appending(path: folderName)
    public var directory: URL { directory(in: PoolData.directory) }
    public var isInstalled: Bool { isInstalled(in: PoolData.directory) }

    /// The first open model installed under `directory`, in catalog order, loaded. A model that fails to load is
    /// reported even when a later one is installed.
    static func firstInstalled(in directory: URL) throws(FaceModelError) -> (any FaceEmbedder)? {
        guard let model = catalog.first(where: { $0.isInstalled(in: directory) }) else { return nil }
        return try CoreMLFaceEmbedder(folder: model.directory(in: directory))
    }

    public static func named(_ id: String) throws(PoolError) -> FaceModel {
        guard let model = catalog.first(where: { $0.id == id.lowercased() }) else {
            throw .query(.invalidArgument("There is no face model called \(id); `pool people models` lists them."))
        }
        return model
    }

    /// Runs the converter with `uv`, compiles the model, and checks it against the original model's
    /// own answers before moving it into place.
    public func install(converter script: URL?, palettized: Bool = false, progress: @escaping @Sendable (String) -> Void) async throws(PoolError) {
        guard let script else { throw .io("The face model converter is missing from this install.") }
        guard let uv = SearchModel.uv() else { throw .model(.converterMissing) }
        let fileManager = FileManager.default
        let staging = ModelFolder.attempt(for: id, in: Self.root)
        defer { try? fileManager.removeItem(at: staging) }
        try await SearchModel.run(
            uv, ["run", "--quiet", "--script", script.path, "--model", id, "--out", staging.path, "--weights", palettized ? "8" : "16"], progress: progress)
        try await Self.finish(staging, progress: progress)
        try Self.publish(staging, to: directory)
    }

    /// Puts a checked model in place of the installed one in one step (`ModelFolder.publish`).
    static func publish(_ staging: URL, to directory: URL) throws(PoolError) {
        do {
            try ModelFolder.publish(staging, to: directory, mark: completeMark)
        } catch {
            throw .io("The face model could not be put in place: \(error.localizedDescription)")
        }
    }

    /// Compiles `face.mlpackage` in `folder` and compares the result with `parity.json`.
    static func finish(_ folder: URL, progress: @Sendable (String) -> Void) async throws(PoolError) {
        let fileManager = FileManager.default
        let package = folder.appending(path: "face.mlpackage"), compiled = folder.appending(path: FaceModel.compiledModelName)
        if !fileManager.fileExists(atPath: compiled.path) {
            progress("compiling the face model")
            do {
                try fileManager.moveItem(at: try await MLModel.compileModel(at: package), to: compiled)
                try fileManager.removeItem(at: package)
            } catch {
                throw .model(.conversionFailed("compiling face.mlpackage: \(error.localizedDescription)"))
            }
        }
        progress("checking the install against the original model")
        let cosine = try selfCheck(folder)
        guard cosine >= 0.98 else { throw .model(.conversionFailed("the install does not match the original model (cosine \(cosine))")) }
    }

    /// The lowest cosine between this install's vectors and the original model's, over the
    /// converter's sample crops. The CPU in full precision: this checks the conversion, not an engine.
    static func selfCheck(_ folder: URL) throws(PoolError) -> Float {
        struct Parity: Decodable { let inputs: [String]; let embeddings: [[Float]] }
        let parity: Parity
        do {
            parity = try JSONDecoder().decode(Parity.self, from: Data(contentsOf: folder.appending(path: "parity.json")))
        } catch {
            throw .model(.conversionFailed("parity.json: \(error.localizedDescription)"))
        }
        let embedder: CoreMLFaceEmbedder
        do throws(FaceModelError) { embedder = try CoreMLFaceEmbedder(folder: folder, units: .cpuOnly) } catch { throw PoolError(error) }
        var lowest: Float = 1
        for (name, expected) in zip(parity.inputs, parity.embeddings) {
            guard let source = CGImageSourceCreateWithURL(folder.appending(path: name) as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  // The sample's own numbers: an untagged picture drawn into sRGB would be converted from the display's colours.
                  let crop = FacePoints.crop(image, transform: .identity, side: embedder.inputSize, space: image.colorSpace),
                  let vector = embedder.vector(for: crop) else {
                throw .model(.conversionFailed("the sample \(name) could not be read"))
            }
            lowest = min(lowest, zip(vector.values, Search.normalized(expected)).reduce(0) { $0 + $1.0 * $1.1 })
        }
        return lowest
    }

    public func uninstall() throws(PoolError) {
        do {
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        } catch {
            throw .io(error.localizedDescription)
        }
    }
}

extension FaceEmbedders {
    /// What `--face-model` takes besides an open model's id.
    public static let apple = "apple"

    /// The face models pool has, as their vectors are kept.
    public static var builtInSources: [String] { [appleSourceID] + FaceModel.catalog.map(\.id) }

    /// The sources grouping may read, best first: the one with vectors in the index wins. A connector's
    /// vectors are kept under its settings id.
    public static func sources(_ settings: PoolSettings) -> [String] { builtInSources + (settings.faceModels ?? []).map(\.id) }

    public static func sources() throws(PoolError) -> [String] { sources(try PoolSettings.load()) }

    /// `id` nil means the default: macOS's own vector where the host has it, else what `openModel`
    /// makes, which is asked only then. An explicit id never asks it.
    func resolve(_ id: String?, openModel: () throws(FaceModelError) -> (any FaceEmbedder)?) throws(PoolError) -> any FaceEmbedder {
        switch id?.lowercased() {
        case nil:
            if let apple = appleEmbedder() { return apple }
            let installed: (any FaceEmbedder)?
            do throws(FaceModelError) { installed = try openModel() } catch { throw PoolError(error) }
            guard let installed else { throw .people(.noFaceModel) }
            return installed
        case Self.apple, Self.appleSourceID:
            guard let apple = appleEmbedder() else { throw .people(.noFaceModel) }
            return apple
        case FeaturePrintEmbedder.sourceID:
            return FeaturePrintEmbedder()
        case let id?:
            let model = try FaceModel.named(id)
            guard model.isInstalled else { throw .people(.faceModelNotInstalled(model.id)) }
            do throws(FaceModelError) {
                return try CoreMLFaceEmbedder(folder: model.directory, units: .cpuAndNeuralEngine)
            } catch {
                throw PoolError(error)
            }
        }
    }
}
