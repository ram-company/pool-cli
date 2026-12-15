import AVFoundation
import CoreVideo
import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import Testing
import UniformTypeIdentifiers

/// The video pass `pool index --videos` runs after the pass over the stills, with that pass's options.
@Suite(.hermetic) struct VideoPassTests {
    let root: URL
    let store: PhotoStore
    let source: FolderSource
    let indexer: Indexer

    init() throws {
        root = temporaryURL("video-pass-folder")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try PhotoStore(url: temporaryURL("video-pass"), signature: "test")
        source = try FolderSource(root: root)
        indexer = Indexer(store: store, embedding: EmbeddingService(model: .siglip2, backend: ColorBackend()))
    }

    /// Three seconds of one colour as Motion JPEG, which needs no hardware encoder.
    static func writeClip(to url: URL) async throws {
        let (width, height) = (64, 48)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.jpeg, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for second in 0...3 {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &made)
            let frame = try #require(made)
            CVPixelBufferLockBaseAddress(frame, [])
            memset(CVPixelBufferGetBaseAddress(frame), 0x80, CVPixelBufferGetDataSize(frame))
            CVPixelBufferUnlockBaseAddress(frame, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            try #require(adaptor.append(frame, withPresentationTime: CMTime(value: CMTimeValue(second), timescale: 1)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }

    func pass(_ options: Indexer.Options) async throws -> IndexSummary {
        try await indexer.update(sources: [source], options: options)
    }

    /// `--limit` counts the photos a run embeds; the filters say which videos `--videos` covers.
    @Test func aLimitOnThePhotosEmbeddedDoesNotCapTheVideosSampled() async throws {
        try await Self.writeClip(to: root.appending(path: "one.mov"))
        try await Self.writeClip(to: root.appending(path: "two.mov"))
        var options = Indexer.Options()
        options.limit = 1
        #expect(try await pass(options).embedded == 1)

        let videos = try await pass(options.sampling(try store.resolved(PhotoQuery())))
        #expect(videos.embedded == 2)
        let frames = try store.frameProgress()
        #expect((frames.indexed, frames.videos) == (2, 2))
    }

    /// A watcher that the power setting pauses must not go on to download and sample every video.
    @Test func theVideoPassPausesWhereThePassOverTheStillsWould() async throws {
        try await Self.writeClip(to: root.appending(path: "one.mov"))
        _ = try await pass(Indexer.Options())
        var options = Indexer.Options()
        options.pause = { _ in .lowPower }

        let videos = try await pass(options.sampling(try store.resolved(PhotoQuery())))
        #expect(videos.paused == .lowPower)
        #expect(try store.frameProgress().indexed == 0)
    }

    /// The pass over the stills has already tried the failures again; what failed in it must stay on record.
    @Test func thePhotosThatFailedAgainAreStillFailuresAfterTheVideoPass() async throws {
        // The header says how large the picture is, so the folder lists it; the pixels are cut off.
        let broken = root.appending(path: "broken.png")
        try IndexPassTests.write(red: 255, green: 0, blue: 0, to: broken, type: .png)
        try Data(contentsOf: broken).prefix(40).write(to: broken)
        var options = Indexer.Options()
        options.retryFailures = true
        #expect(try await pass(options).progress.failed == 1)

        #expect(try await pass(options.sampling(try store.resolved(PhotoQuery()))).progress.failed == 1)
    }
}
