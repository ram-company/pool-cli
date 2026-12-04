import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
@_spi(PoolCLI) import PoolModelsTesting
import Testing

/// What the model list says about each of pool's own models stays as it was.
@Suite(.hermetic) struct SearchModelTests {
    @Test func eachModelEncodesAndSignsAsBefore() throws {
        #expect(SearchModel.own.map(\.id) == ["siglip2", "siglip2-so400m-256", "mobileclip2-s4", "metaclip2-b16", "gemini-embedding-2", "voyage-multimodal-3.5"])
        let models = try ["siglip2", "siglip2-so400m-256", "mobileclip2-s4", "metaclip2-b16", "gemini-embedding-2", "voyage-multimodal-3.5"].map { id throws(PoolError) in try SearchModel.named(id) }
        let encoded = try models.map { String(decoding: try Output.encoder.encode($0), as: UTF8.self) }
        #expect(encoded.joined(separator: "\n") == #"""
            {"id":"siglip2","license":"Apache 2.0","licenseURL":"https://huggingface.co/google/siglip2-base-patch16-224","name":"SigLIP 2 B/16 (Pool's export)","revision":1,"runtime":{"app":{}},"source":"https://huggingface.co/google/siglip2-base-patch16-224","summary":"The default: multilingual, about 360 photos/s with three encoders on an M4 Pro (200 on the Neural Engine alone)."}
            {"id":"siglip2-so400m-256","license":"Apache 2.0","licenseURL":"https://www.apache.org/licenses/LICENSE-2.0","name":"SigLIP 2 So400m/16 at 256 (Google)","revision":1,"runtime":{"converted":{"_0":"siglip2.py"}},"source":"https://huggingface.co/timm/ViT-SO400M-16-SigLIP2-256","summary":"The default's larger sibling: the most accurate on screenshots, but about 60 photos/s on an M4 Pro, a sixth of the default."}
            {"id":"mobileclip2-s4","license":"Apple Machine Learning Research Model License: research use only","licenseURL":"https://huggingface.co/apple/MobileCLIP2-S4/blob/main/LICENSE","name":"MobileCLIP2-S4 (Apple)","revision":1,"runtime":{"converted":{"_0":"mobileclip2.py"}},"source":"https://huggingface.co/apple/MobileCLIP2-S4","summary":"Not recommended: on screenshots it scored well below the default (39% against 55%), and it takes English queries only."}
            {"id":"metaclip2-b16","license":"CC BY-NC 4.0: non-commercial use only","licenseURL":"https://creativecommons.org/licenses/by-nc/4.0/","name":"MetaCLIP 2 worldwide B/16 (Meta)","revision":1,"runtime":{"converted":{"_0":"metaclip2.py"}},"source":"https://huggingface.co/facebook/metaclip-2-worldwide-b16","summary":"Trained on 300+ languages: better than the default on screenshots at the same speed."}
            {"id":"gemini-embedding-2","license":"Gemini API terms; paid-tier data is not used for training","licenseURL":"https://ai.google.dev/gemini-api/terms","name":"Gemini Embedding 2 (Google, remote)","revision":1,"runtime":{"remote":{"_0":{"api":"gemini","batchSize":16,"dimension":768,"dollarsPerImage":0.00012,"imageSide":768,"model":"gemini-embedding-2","provider":"gemini"}}},"source":"https://ai.google.dev/gemini-api/docs/embeddings","summary":"Google's multimodal embeddings: uploads every photo; search needs the network."}
            {"id":"voyage-multimodal-3.5","license":"Voyage AI terms of service","licenseURL":"https://www.voyageai.com/terms-of-service","name":"Voyage multimodal 3.5 (Voyage AI, remote)","revision":1,"runtime":{"remote":{"_0":{"api":"voyage","batchSize":32,"dimension":1024,"dollarsPerImage":0.00045,"imageSide":768,"model":"voyage-multimodal-3.5","provider":"voyage"}}},"source":"https://docs.voyageai.com/docs/multimodal-embeddings","summary":"Multimodal embeddings with a large free allowance: uploads every photo; search needs the network."}
            """#)
        #expect(models.map(\.signature) == [
            "siglip2_base_patch16_224_image_batch|siglip2_base_patch16_224_image_batch|siglip2_base_patch16_224_text|sigLIPSentencePiece|siglip2_tokenizer|model|no_tokenizer_merges|no_tokenizer_merges_extension|text_64|image_224|dimension_768|openclip_vit_b_16_siglip2_webli|gemma_sentencepiece_256000_64_attention_mask_canonicalize|image_coreml_batch_rgb_0_255_mean_std_0_5|photokit_short_side_224_fetch|coreml_kmeans_palettized_8bit|l2_normalized_768|pool_local_search_siglip2_v2",
            "siglip2-so400m-256|coreml|r1", "mobileclip2-s4|coreml|r1", "metaclip2-b16|coreml|r1", "gemini-embedding-2|remote|768|r1", "voyage-multimodal-3.5|remote|1024|r1",
        ])
        #expect(models.map { $0.remote?.provider } == [nil, nil, nil, nil, "gemini", "voyage"])
    }

    @Test func aFolderModelIsListedSafeToPrintAndPoolsOwnInstallsAreNot() throws {
        let data = temporaryURL("added")
        for id in ["mine", "metaclip2-b16"] {
            let folder = SearchModel.root(in: data).appending(path: id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("""
                {"id": "\(id)", "name": "My \\u001b[31mmodel", "imageSize": 224, "batchSize": 8, "dimension": 2, "contextLength": 64,
                 "padTokenID": 0, "eosTokenID": 1, "attentionMask": false, "textPrefix": "", "crop": "center"}
                """.utf8).write(to: folder.appending(path: "pool-model.json"))
            try Data().write(to: folder.appending(path: ModelFolder.completeMark))
        }
        let added = SearchModel.added(in: data)
        #expect(added.map(\.id) == ["mine"])
        #expect(added.first?.name == Output.terminalSafe("My \u{1B}[31mmodel") && added.first?.name.contains("\u{1B}") == false)
    }

    @Test func theServiceRunsTheBackendItIsHandedAndReportsItsErrorsAsPools() async throws {
        let service = EmbeddingService(model: .siglip2, backend: PoolErrorBackend(base: FixedEmbedder(imageVector: [1, 0], textVectors: ["cat": [0, 1]])))
        #expect(try await service.embed(text: "cat") == [0, 1])
        await #expect(throws: PoolError.model(.loadFailed("no vector for dog"))) { try await service.embed(text: "dog") }
        #expect(try await service.imageEncoders(count: 2).count == 2)
    }
}
