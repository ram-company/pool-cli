import CoreGraphics
public import Foundation
import ImageIO
import Observation
import Synchronization
import UniformTypeIdentifiers
@_spi(PoolCLI) import PoolModelsSigLIP
@_spi(PoolCLI) import PoolKit

extension Benchmark {
    /// How much a pass that is stopped after a few seconds gets done, as a background wake: PoolKit's
    /// `PhotoIndex` over a folder of generated photos, with an iPhone's settings (one encoder that never
    /// uses the GPU, 10 workers per lane), each budget on a fresh index.
    public struct BackgroundReport: Sendable, Codable {
        public var device: String
        public var photos: Int
        /// Loading the image model once before the budgets, so every budget starts warm.
        public var modelLoadSeconds: Double
        public var budgets: [BudgetRow]
        /// A pass over an index with nothing left to embed; it never loads the model.
        public var idlePassMilliseconds: Double
    }

    public struct BudgetRow: Sendable, Codable {
        /// nil runs until every photo is in.
        public var budgetSeconds: Double?
        public var committed: Int
        /// Committed photos for each second granted: the budget, or the whole pass when unbounded.
        public var photosPerGrantedSecond: Double
        public var firstVectorSeconds: Double?
        /// From the cancel to the pass returning with the database let go.
        public var cancelToReturnMilliseconds: Double?
    }

    /// `budgets` in seconds, 0 for unbounded; the model is read from `models`, the index and the
    /// photos live under `scratch`.
    @available(macOS 26, *)
    public static func background(
        photos count: Int, budgets: [Double], models: URL, scratch: URL, progress: @Sendable (String) -> Void,
    ) async throws(PoolError) -> BackgroundReport {
        let folder = scratch.appending(path: "photos-\(count)")
        do {
            try generatePhotos(count: count, in: folder, progress: progress)
        } catch {
            throw .io("Cannot write the generated photos to \(folder.path): \(error.localizedDescription)")
        }
        let backend = SigLIPBackend(in: models, usesGPU: false)
        progress("Loading the image model")
        let loadStart = ContinuousClock.now
        do throws(ModelError) { _ = try await backend.imageEncoder(.neuralEngine) } catch { throw PoolError(error) }
        let loadSeconds = (ContinuousClock.now - loadStart).seconds

        func config(_ directory: URL) throws(PoolError) -> PoolConfig {
            var config = PoolConfig.standard(directory: directory)
            // The warm load above ran without it; every budget loads as that load did.
            config.fasterNeuralEngineCompile = false
            do throws(SourceError) { config.photoLibrary = try FolderSource(root: folder) } catch { throw PoolError(error) }
            config.makeEmbedding = { _ in backend }
            config.makeScreenshotLabeler = { _ in nil }
            config.makePhotoLabeler = { nil }
            var options = IndexOptions()
            options.encoders = 1
            options.localWorkers = 10
            options.remoteWorkers = 10
            config.indexOptions = options
            return config
        }

        var rows = [BudgetRow]()
        var idle = 0.0
        // Each run's indexes in a folder of its own, so two runs at once never share one.
        let runs = scratch.appending(path: "run-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: runs) }
        for (run, budget) in budgets.enumerated() {
            if Task.isCancelled { throw .cancelled }
            let directory = runs.appending(path: "index-\(run)")
            defer { try? FileManager.default.removeItem(at: directory) }
            progress(budget > 0 ? "A \(budget.formatted()) s wake" : "An unbounded pass")
            let index = PhotoIndex(config: try config(directory))
            let firstVector = Mutex<Double?>(nil)
            let start = ContinuousClock.now
            // The change handler runs on the main thread just after the pass stores a status, so it times the first one it reads with a vector.
            @Sendable func watch() {
                let status = withObservationTracking { index.status } onChange: { watch() }
                // Changes are told together, so a short pass may show only `.ready`; its run starts with an empty index.
                let embedded = switch status {
                case .embedding(let done, _), .ready(let done): done.embedded
                default: 0
                }
                guard embedded > 0 else { return }
                firstVector.withLock { $0 = $0 ?? (ContinuousClock.now - start).seconds }
            }
            watch()
            let pass = Task { try await index.index() }
            var cancelledAt: ContinuousClock.Instant?
            let outcome = await withTaskCancellationHandler { () async -> Result<IndexSummary, PhotoIndexError> in
                if budget > 0, (try? await Task.sleep(until: start + .seconds(budget))) != nil {
                    cancelledAt = .now
                    pass.cancel()
                }
                return await pass.result.mapError { $0 as? PhotoIndexError ?? .indexing(.cancelled) }
            } onCancel: {
                pass.cancel()
            }
            let returned = ContinuousClock.now
            if Task.isCancelled { throw .cancelled }
            let summary: IndexSummary?
            switch outcome {
            case .success(let done): summary = done
            case .failure(.indexing(.cancelled)) where cancelledAt != nil: summary = nil
            case .failure(let error): throw .io("A pass of the benchmark failed: \(error.code)")
            }
            let committed: Int
            do throws(IndexError) {
                committed = try index.config.openIndex(index.config.model.signature, index.config.people, .reading).progress().embedded
            } catch {
                throw PoolError(error)
            }
            let granted = budget > 0 ? budget : (returned - start).seconds
            rows.append(BudgetRow(
                budgetSeconds: budget > 0 ? budget : nil, committed: committed, photosPerGrantedSecond: Double(committed) / granted,
                firstVectorSeconds: firstVector.withLock { $0 }, cancelToReturnMilliseconds: cancelledAt.map { (returned - $0).seconds * 1000 },
            ))
            if budget <= 0, summary != nil {
                progress("A wake with nothing to do")
                let idleStart = ContinuousClock.now
                do throws(PhotoIndexError) { try await index.index() } catch { throw .io("The pass with nothing to do failed: \(error.code)") }
                idle = (ContinuousClock.now - idleStart).seconds * 1000
            }
        }
        return BackgroundReport(device: device, photos: count, modelLoadSeconds: loadSeconds, budgets: rows, idlePassMilliseconds: idle)
    }

    /// 1536 × 1152 JPEGs of random shapes on a gradient, kept between runs.
    static func generatePhotos(count: Int, in folder: URL, progress: (String) -> Void) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var generator = SystemRandomNumberGenerator()
        for number in 0..<count {
            let url = folder.appending(path: String(format: "photo-%06d.jpg", number))
            guard !FileManager.default.fileExists(atPath: url.path) else { continue }
            if number % 500 == 0 { progress("Generating photos: \(number) of \(count)") }
            guard let context = CGContext(
                data: nil, width: 1536, height: 1152, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
            ) else { throw CocoaError(.fileWriteUnknown) }
            func channel() -> CGFloat { CGFloat.random(in: 0...1, using: &generator) }
            let colors = [CGColor(red: channel(), green: channel(), blue: channel(), alpha: 1), CGColor(red: channel(), green: channel(), blue: channel(), alpha: 1)]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil) {
                context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 1536, y: 1152), options: [])
            }
            for _ in 0..<40 {
                context.setFillColor(CGColor(red: channel(), green: channel(), blue: channel(), alpha: 0.5 + channel() / 2))
                let shape = CGRect(x: channel() * 1536, y: channel() * 1152, width: channel() * 768, height: channel() * 576)
                if Bool.random(using: &generator) { context.fillEllipse(in: shape) } else { context.fill(shape) }
            }
            guard let image = context.makeImage(),
                  let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        }
    }
}
