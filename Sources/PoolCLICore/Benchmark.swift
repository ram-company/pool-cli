import CoreGraphics
import Darwin
import Synchronization
import Foundation
internal import SearchEngineKit
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolSources
@_spi(PoolCLI) import PoolKit
@_spi(PoolCLI) import PoolPhotoLibrary

/// Thumbnail loading and the image encoder on each compute-unit setting, alone and two at once.
public enum Benchmark: Sendable {
    public struct Row: Sendable, Codable {
        public var name: String
        public var loadSeconds: Double
        public var photosPerSecond: Double
        public var peakFootprintMB: Int
    }

    public struct TextRow: Sendable, Codable {
        /// The first query in a fresh process: loading the tokenizer and the text model.
        public var firstQuerySeconds: Double
        public var laterQueryMilliseconds: Double
    }

    public struct Report: Sendable, Codable {
        public var model: String
        /// "Mac16,8, Apple M4 Pro, 24 GB, macOS 27.2.1".
        public var device: String
        public var images: Int
        public var imageSide: Int
        public var imageLoads: [Row]
        public var encoders: [Row]
        public var text: TextRow
    }

    static var device: String {
        func sysctl(_ name: String) -> String {
            var size = 0
            sysctlbyname(name, nil, &size, nil, 0)
            var bytes = [CChar](repeating: 0, count: max(size, 1))
            sysctlbyname(name, &bytes, &size, nil, 0)
            return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let memory = Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())
        return "\(sysctl("hw.model")), \(sysctl("machdep.cpu.brand_string")), \(memory) GB, macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    /// Every compute-unit choice for `embedding`'s model on the same thumbnails, preprocessing
    /// included, then two encoders at once the way indexing runs them.
    package static func run(
        count: Int, store: PhotoStore, embedding: EmbeddingService, library: PhotoLibrarySource, progress: @Sendable (String) -> Void,
    ) async throws(PoolError) -> Report {
        let side = embedding.imageSide
        let records = try fromIndex { () throws(PoolIndex.IndexError) in try store.newestStills(limit: count) }
        guard !records.isEmpty else { throw .indexing(try fromIndex { () throws(PoolIndex.IndexError) in try store.progress() }) }
        var sources = [String: any AssetSource]()
        do throws(SourceError) {
            for id in Set(records.map(\.source)) {
                // Without Photos access the local lane's first read shows the Photos prompt and waits.
                if id == PhotoLibrarySource.sourceID { try library.requireAccess() }
                sources[id] = try AssetSources.source(id: id, photoLibrary: library)
            }
        } catch {
            throw PoolError(error)
        }

        var loads = [Row]()
        var images = [CGImage]()
        for width in [4, 16, 48] {
            progress("Loading \(records.count) thumbnails, \(width) at a time")
            let start = ContinuousClock.now
            images = await load(records, sources: sources, width: width, side: side)
            let seconds = (ContinuousClock.now - start).seconds
            loads.append(Row(name: "thumbnails x\(width)", loadSeconds: 0, photosPerSecond: Double(images.count) / seconds, peakFootprintMB: footprintMB()))
        }
        guard !images.isEmpty else { throw .io("No thumbnails could be loaded") }

        var encoders = [Row]()
        for units in ComputeUnits.allCases {
            if Task.isCancelled { throw .cancelled }
            progress("Encoder on \(units.name)")
            encoders.append(try await measure(name: units.name, units: [units], embedding: embedding, images: images))
        }
        for (name, units) in [
            ("Core ML, Neural Engine + GPU encoders together", [ComputeUnits.neuralEngine, .gpu]),
            ("Core ML, Neural Engine + CPU encoders together", [.neuralEngine, .cpu]),
            ("Core ML, Neural Engine + GPU + CPU encoders together", [.neuralEngine, .gpu, .cpu]),
        ] {
            if Task.isCancelled { throw .cancelled }
            progress(name)
            encoders.append(try await measure(name: name, units: units, embedding: embedding, images: images))
        }

        progress("Text queries")
        let first = ContinuousClock.now
        _ = try await embedding.embed(text: "a dog on a beach")
        let firstSeconds = (ContinuousClock.now - first).seconds
        let later = ContinuousClock.now
        for query in ["two people at a table with food", "a city street at night", "горы на закате", "a receipt", "a cat on a sofa"] {
            _ = try await embedding.embed(text: query)
        }
        let text = TextRow(firstQuerySeconds: firstSeconds, laterQueryMilliseconds: (ContinuousClock.now - later).seconds / 5 * 1000)
        return Report(
            model: embedding.model.id, device: device, images: images.count, imageSide: Int(side),
            imageLoads: loads, encoders: encoders, text: text,
        )
    }

    private static func measure(name: String, units: [ComputeUnits], embedding: EmbeddingService, images: [CGImage]) async throws(PoolError) -> Row {
        let loadStart = ContinuousClock.now
        var encoders = [any ImageEncoding<PoolError>]()
        for choice in units {
            let encoder = try await embedding.imageEncoder(choice)
            // A GPU copy stands in while the Neural Engine version compiles; measure the real one.
            await encoder.settle()
            encoders.append(encoder)
        }
        let loadSeconds = (ContinuousClock.now - loadStart).seconds
        // One warm-up batch each, so first-prediction cost is not counted.
        for encoder in encoders { _ = try? await encoder.embed(Array(images.prefix(encoder.batchSize))) }
        let start = ContinuousClock.now
        // Batches go to whichever encoder is free, as in indexing, so a faster engine takes more.
        let batchSize = encoders[0].batchSize
        let batches = Mutex(stride(from: 0, to: images.count, by: batchSize).map { Array(images[$0..<min($0 + batchSize, images.count)]) }[...])
        let done: Int
        do {
            done = try await withThrowingTaskGroup(of: Int.self) { group in
                for encoder in encoders {
                    group.addTask {
                        var count = 0
                        while let batch = batches.withLock({ $0.popFirst() }) {
                            count += try await encoder.embed(batch).count
                        }
                        return count
                    }
                }
                return try await group.reduce(0, +)
            }
        } catch {
            throw PoolError.wrap(error)
        }
        let seconds = (ContinuousClock.now - start).seconds
        for encoder in encoders { await encoder.unload() }
        return Row(name: name, loadSeconds: loadSeconds, photosPerSecond: Double(done) / seconds, peakFootprintMB: footprintMB())
    }

    private static func load(_ records: [PhotoRecord], sources: [String: any AssetSource], width: Int, side: CGFloat) async -> [CGImage] {
        await withTaskGroup(of: CGImage?.self) { group in
            var iterator = records.makeIterator()
            func addNext() {
                guard let record = iterator.next() else { return }
                let source = sources[record.source]
                group.addTask { try? await source?.indexingImage(for: record, side: side, lane: .local) }
            }
            for _ in 0..<width { addNext() }
            var images = [CGImage]()
            for await image in group {
                if let image { images.append(image) }
                addNext()
            }
            return images
        }
    }

    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.ledger_phys_footprint_peak / 1_048_576) : 0
    }

    public struct LaneReport: Sendable, Codable {
        public var sampled: Int
        public var listingSeconds: Double
        public var listed: Int
        /// Per stage: how many hit, and median and p95 milliseconds of the hits.
        public var stages: [String: StageStats]
        /// iCloud fetches per second at each concurrency, on photos not on the Mac.
        public var iCloudThroughput: [String: Double]
    }

    public struct StageStats: Sendable, Codable {
        public var hits: Int
        public var medianMilliseconds: Double
        public var p95Milliseconds: Double
    }

    /// Where pending photos' thumbnails come from, and how iCloud scales with concurrency.
    @_spi(PoolCLI) public static func lanes(count: Int, store: PhotoStore, library: PhotoLibrarySource, progress: @Sendable (String) -> Void) async throws(PoolError) -> LaneReport {
        do throws(SourceError) { try library.requireAccess() } catch { throw PoolError(error) }
        progress("Listing the library")
        let listStart = ContinuousClock.now
        let listed: Int
        do throws(SourceError) { listed = try await library.assets().count } catch { throw PoolError(error) }
        let listingSeconds = (ContinuousClock.now - listStart).seconds

        // The deepest part of a window: photos earlier probes have not pulled from iCloud yet.
        let pending = try fromIndex { () throws(PoolIndex.IndexError) in try store.pendingEmbeddings(after: nil, limit: count * 20) }
            .map(\.record).filter { $0.source == PhotoLibrarySource.sourceID }
        let sample = Array(pending.suffix(count))
        var stages = [String: StageStats]()
        var notLocal = [PhotoRecord]()
        for stage in [PhotoLibrarySource.FetchStage.localFull, .localQuick] {
            progress("Probing \(stage.rawValue) on \(sample.count) photos")
            let timings = await timed(sample, width: 16) { record in
                (try? await library.indexingImage(for: record, side: 224, stage: stage, timeout: .seconds(5))) != nil
            }
            stages[stage.rawValue] = stats(timings.compactMap { $0.1 })
            if stage == .localQuick { notLocal = zip(sample, timings).filter { $0.1.1 == nil }.map(\.0) }
        }
        var iCloudThroughput = [String: Double]()
        var offset = 0
        for width in [16, 64, 128] {
            let slice = Array(notLocal.dropFirst(offset).prefix(max(width * 2, 32)))
            guard !slice.isEmpty else { break }
            offset += slice.count
            progress("iCloud, \(width) at once, \(slice.count) photos")
            let start = ContinuousClock.now
            let timings = await timed(slice, width: width) { record in
                (try? await library.indexingImage(for: record, side: 224, stage: .iCloud, timeout: .seconds(30))) != nil
            }
            let hits = timings.filter { $0.1 != nil }.count
            iCloudThroughput["x\(width)"] = Double(hits) / (ContinuousClock.now - start).seconds
            if width == 16 { stages["iCloud"] = stats(timings.compactMap { $0.1 }) }
        }
        return LaneReport(
            sampled: sample.count, listingSeconds: listingSeconds, listed: listed,
            stages: stages, iCloudThroughput: iCloudThroughput,
        )
    }

    /// Runs `body` over `records`, `width` at a time; returns per record the milliseconds of a hit, nil for a miss.
    private static func timed(
        _ records: [PhotoRecord],
        width: Int,
        _ body: @escaping @Sendable (PhotoRecord) async -> Bool,
    ) async -> [(Int, Double?)] {
        await withTaskGroup(of: (Int, Double?).self) { group in
            var iterator = records.enumerated().makeIterator()
            func addNext() {
                guard let (index, record) = iterator.next() else { return }
                group.addTask {
                    let start = ContinuousClock.now
                    let hit = await body(record)
                    return (index, hit ? (ContinuousClock.now - start).seconds * 1000 : nil)
                }
            }
            for _ in 0..<width { addNext() }
            var results = [(Int, Double?)]()
            for await result in group {
                results.append(result)
                addNext()
            }
            return results.sorted { $0.0 < $1.0 }
        }
    }

    private static func stats(_ milliseconds: [Double]) -> StageStats {
        let sorted = milliseconds.sorted()
        func percentile(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        return StageStats(hits: sorted.count, medianMilliseconds: percentile(0.5).rounded(), p95Milliseconds: percentile(0.95).rounded())
    }

    /// One way of fetching photos that are only in iCloud, measured.
    @_spi(PoolCLI) public struct ICloudRow: Sendable, Codable {
        public var strategy: PhotoLibrarySource.FetchStrategy
        public var shortSide: Int
        public var atOnce: Int
        public var photos: Int
        public var fetched: Int
        /// Answers that came back smaller than asked; the rest of the misses never answered in time.
        public var answeredTooSmall: Int
        public var seconds: Double
        public var photosPerSecond: Double
        public var medianMilliseconds: Double
        public var p95Milliseconds: Double
        /// What came back: the median short side in pixels.
        public var medianShortSide: Int
        /// Megabytes this Mac received on all interfaces during the run, per fetched photo.
        public var megabytesReceivedPerPhoto: Double
        /// Megabytes of encoded file per photo, for strategies that hand the file over.
        public var megabytesOfFilePerPhoto: Double?
        /// How much free space the run cost, in megabytes.
        public var megabytesOfDiskUsed: Double
        /// Of the fetched photos, how many this Mac then had at that size without the network.
        public var keptOnThisMac: Int
    }

    @_spi(PoolCLI) public struct ICloudPlan: Sendable {
        public var strategy: PhotoLibrarySource.FetchStrategy
        public var shortSide: Int
        public var atOnce: Int

        public init(strategy: PhotoLibrarySource.FetchStrategy, shortSide: Int, atOnce: Int) {
            self.strategy = strategy
            self.shortSide = shortSide
            self.atOnce = atOnce
        }
    }

    /// Fetches `count` photos that are only in iCloud for every entry of `plans`, each on photos no
    /// earlier entry touched, and reports speed, bytes and what stays on this Mac.
    @_spi(PoolCLI) public static func iCloud(
        plans: [ICloudPlan], count: Int, store: PhotoStore, library: PhotoLibrarySource, progress: @Sendable (String) -> Void,
    ) async throws(PoolError) -> [ICloudRow] {
        do throws(SourceError) { try library.requireAccess() } catch { throw PoolError(error) }
        var query = PhotoQuery()
        query.sources = [PhotoLibrarySource.sourceID]
        @Sendable func isThere(_ fetched: PhotoLibrarySource.Fetched?, _ record: PhotoRecord, _ side: CGFloat) -> Bool {
            guard let fetched else { return false }
            return AssetSources.isJobSized(fetched.image, width: record.pixelWidth, height: record.pixelHeight, side: side)
        }
        // One pool dealt out in turn, so every entry gets the same mix of photos.
        let largest = CGFloat(plans.map(\.shortSide).max() ?? 0)
        var pool = [PhotoRecord]()
        var cursor: Int64 = 0
        while pool.count < count * plans.count {
            let page = try fromIndex { () throws(PoolIndex.IndexError) in try store.pendingText(query, after: cursor, limit: 256) }
            guard let last = page.last else { break }
            cursor = last.rowID
            progress("Looking for photos only in iCloud: \(pool.count) of \(count * plans.count)")
            let local = await timed(page.map(\.record), width: 16) { record in
                isThere(await library.fetch(record, shortSide: largest, strategy: .image, network: false, timeout: .seconds(5)), record, largest)
            }
            pool += zip(page, local).filter { $0.1.1 == nil }.map(\.0.record)
        }
        var rows = [ICloudRow]()
        for (index, plan) in plans.enumerated() {
            let side = CGFloat(plan.shortSide)
            let sample = Array(pool.enumerated().filter { $0.offset % plans.count == index }.map(\.element).prefix(count))
            guard !sample.isEmpty else { break }
            progress("\(plan.strategy.rawValue) \(plan.shortSide) px, \(plan.atOnce) at once, \(sample.count) photos")
            let sides = Mutex([Int]()), files = Mutex([Int]()), tooSmall = Mutex(0)
            let received = receivedBytes(), free = freeBytes()
            let start = ContinuousClock.now
            let timings = await timed(sample, width: plan.atOnce) { record in
                let fetched = await library.fetch(record, shortSide: side, strategy: plan.strategy, network: true, timeout: .seconds(60))
                guard let fetched else { return false }
                guard isThere(fetched, record, side) else {
                    tooSmall.withLock { $0 += 1 }
                    return false
                }
                sides.withLock { $0.append(min(fetched.image.width, fetched.image.height)) }
                if let bytes = fetched.bytes { files.withLock { $0.append(bytes) } }
                return true
            }
            let seconds = (ContinuousClock.now - start).seconds
            let megabytes = Double(receivedBytes() &- received) / 1_048_576, disk = Double(free - freeBytes()) / 1_048_576
            let hits = zip(sample, timings).filter { $0.1.1 != nil }.map(\.0)
            let kept = await timed(hits, width: 16) { record in
                isThere(await library.fetch(record, shortSide: side, strategy: .image, network: false, timeout: .seconds(5)), record, side)
            }.count { $0.1 != nil }
            let milliseconds = stats(timings.compactMap { $0.1 })
            let fileBytes = files.withLock { $0 }
            rows.append(ICloudRow(
                strategy: plan.strategy, shortSide: plan.shortSide, atOnce: plan.atOnce, photos: sample.count, fetched: hits.count,
                answeredTooSmall: tooSmall.withLock { $0 },
                seconds: seconds, photosPerSecond: Double(hits.count) / seconds,
                medianMilliseconds: milliseconds.medianMilliseconds, p95Milliseconds: milliseconds.p95Milliseconds,
                medianShortSide: sides.withLock { $0.sorted() }.dropFirst(hits.count / 2).first ?? 0,
                megabytesReceivedPerPhoto: megabytes / Double(max(hits.count, 1)),
                megabytesOfFilePerPhoto: fileBytes.isEmpty ? nil : Double(fileBytes.reduce(0, +)) / 1_048_576 / Double(fileBytes.count),
                megabytesOfDiskUsed: disk, keptOnThisMac: kept,
            ))
        }
        return rows
    }

    /// Bytes received on every interface but loopback since boot, modulo 2^32 per interface.
    private static func receivedBytes() -> UInt64 {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return 0 }
        defer { freeifaddrs(first) }
        var total: UInt64 = 0
        var next = first
        while let interface = next {
            defer { next = interface.pointee.ifa_next }
            guard interface.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), interface.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                let data = interface.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) else { continue }
            total += UInt64(data.pointee.ifi_ibytes)
        }
        return total
    }

    private static func freeBytes() -> Int64 {
        let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Int64(values?.volumeAvailableCapacity ?? 0)
    }

    public struct VideoReport: Sendable, Codable {
        public var sampled: Int
        public var local: Int
        public var localFramesPerSecond: Double
        public var localMedianMillisecondsPerVideo: Double
        public var remote: Int
        public var remoteFailed: Int
        public var remoteMedianMillisecondsPerVideo: Double
        public var remoteVideosPerSecond: Double
        public var framesPerVideo: Double
    }

    /// How many videos are on the Mac, and what sampling their frames costs locally and from iCloud.
    @_spi(PoolCLI) public static func videos(count: Int, store: PhotoStore, library: PhotoLibrarySource, progress: @Sendable (String) -> Void) async throws(PoolError) -> VideoReport {
        do throws(SourceError) { try library.requireAccess() } catch { throw PoolError(error) }
        let videos = try fromIndex { () throws(PoolIndex.IndexError) in try store.videoRecords(limit: count) }
        progress("Sampling \(videos.count) videos on this Mac")
        var start = ContinuousClock.now
        let local = await timedFrames(videos, width: 8) { (try? await library.videoFrames(for: $0, side: 224, lane: .local))?.count ?? 0 }
        let localSeconds = (ContinuousClock.now - start).seconds
        let localHits = local.filter { $0.1 > 0 }
        let notLocal = zip(videos, local).filter { $0.1.1 == 0 }.map(\.0).prefix(24)
        progress("Sampling \(notLocal.count) videos from iCloud")
        start = ContinuousClock.now
        let remote = await timedFrames(Array(notLocal), width: 8) { (try? await library.videoFrames(for: $0, side: 224, lane: .remote))?.count ?? 0 }
        let remoteSeconds = (ContinuousClock.now - start).seconds
        let remoteHits = remote.filter { $0.1 > 0 }
        let frames = (localHits + remoteHits).map(\.1)
        return VideoReport(
            sampled: videos.count, local: localHits.count,
            localFramesPerSecond: Double(localHits.map(\.1).reduce(0, +)) / max(localSeconds, 0.001),
            localMedianMillisecondsPerVideo: stats(localHits.map(\.0)).medianMilliseconds,
            remote: remoteHits.count, remoteFailed: remote.count - remoteHits.count,
            remoteMedianMillisecondsPerVideo: stats(remoteHits.map(\.0)).medianMilliseconds,
            remoteVideosPerSecond: Double(remoteHits.count) / max(remoteSeconds, 0.001),
            framesPerVideo: frames.isEmpty ? 0 : Double(frames.reduce(0, +)) / Double(frames.count),
        )
    }

    private static func timedFrames(
        _ records: [PhotoRecord],
        width: Int,
        _ body: @escaping @Sendable (PhotoRecord) async -> Int,
    ) async -> [(Double, Int)] {
        await withTaskGroup(of: (Int, Double, Int).self) { group in
            var iterator = records.enumerated().makeIterator()
            func addNext() {
                guard let (index, record) = iterator.next() else { return }
                group.addTask {
                    let start = ContinuousClock.now
                    let frames = await body(record)
                    return (index, (ContinuousClock.now - start).seconds * 1000, frames)
                }
            }
            for _ in 0..<width { addNext() }
            var results = [(Int, Double, Int)]()
            for await result in group {
                results.append(result)
                addNext()
            }
            return results.sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
        }
    }
}
