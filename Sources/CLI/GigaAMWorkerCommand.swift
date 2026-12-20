import ArgumentParser
import Foundation
import SherpaOnnxC

// Run inference in a child so a native runtime failure cannot interrupt audio capture.
struct GigaAMWorkerCommand: ParsableCommand {
    static let commandName = "gigaam-worker"
    static let configuration = CommandConfiguration(commandName: commandName, shouldDisplay: false)

    @Argument var variant: String
    @Argument var modelDirectory: String

    func run() throws {
        try runMapped(verbose: false) {
            let model = try GigaAMModel.resolve(variant)
            let recognizer = try load(model)
            defer { SherpaOnnxDestroyOfflineRecognizer(recognizer) }

            let input = FileHandle.standardInput
            let output = FileHandle.standardOutput
            try send(Data("hark-gigaam/1".utf8), to: output)
            while let header = try input.read(upToCount: 4), !header.isEmpty {
                guard header.count == 4 else { throw HarkError.ioError("incomplete GigaAM request.") }
                let count = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
                guard (1...480_000).contains(count) else {
                    throw HarkError.ioError("invalid GigaAM sample count.")
                }
                let byteCount = count * MemoryLayout<Float>.size
                guard let audio = try input.read(upToCount: byteCount), audio.count == byteCount else {
                    throw HarkError.ioError("incomplete GigaAM audio.")
                }
                guard let stream = SherpaOnnxCreateOfflineStream(recognizer) else {
                    throw HarkError.software("could not create a GigaAM recognition stream.")
                }
                defer { SherpaOnnxDestroyOfflineStream(stream) }
                var samples = [Float](repeating: 0, count: count)
                _ = samples.withUnsafeMutableBytes { audio.copyBytes(to: $0) }
                SherpaOnnxAcceptWaveformOffline(stream, 16000, samples, Int32(count))
                SherpaOnnxDecodeOfflineStream(recognizer, stream)
                guard let result = SherpaOnnxGetOfflineStreamResultAsJson(stream) else {
                    throw HarkError.software("could not read the GigaAM result.")
                }
                defer { SherpaOnnxDestroyOfflineStreamResultJson(result) }
                try send(Data(bytes: result, count: strlen(result)), to: output)
            }
        }
    }

    private func load(_ model: GigaAMModel) throws -> OpaquePointer {
        var strings: [UnsafeMutablePointer<CChar>] = []
        defer { strings.forEach { free($0) } }
        func pointer(_ value: String) throws -> UnsafePointer<CChar> {
            guard let string = strdup(value) else {
                throw HarkError.software("could not allocate the GigaAM configuration.")
            }
            strings.append(string)
            return UnsafePointer(string)
        }
        let directory = URL(fileURLWithPath: modelDirectory, isDirectory: true)
        func path(_ file: String) throws -> UnsafePointer<CChar> {
            try pointer(directory.appendingPathComponent(file).path)
        }

        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = 16000
        config.feat_config.feature_dim = 64
        config.decoding_method = try pointer("greedy_search")
        config.model_config.tokens = try path("tokens.txt")
        config.model_config.num_threads = 3
        config.model_config.provider = try pointer("cpu")
        switch model {
        case .rnnt:
            config.model_config.model_type = try pointer("nemo_transducer")
            config.model_config.transducer = try SherpaOnnxOfflineTransducerModelConfig(
                encoder: path("encoder.onnx"), decoder: path("decoder.onnx"), joiner: path("joiner.onnx"))
        case .ctc:
            config.model_config.model_type = try pointer("nemo_ctc")
            config.model_config.nemo_ctc.model = try path("model.int8.onnx")
        }
        guard let recognizer = SherpaOnnxCreateOfflineRecognizer(&config) else {
            throw HarkError.software("could not load the GigaAM model.")
        }
        return recognizer
    }

    private func send(_ payload: Data, to output: FileHandle) throws {
        var size = UInt32(payload.count).littleEndian
        try withUnsafeBytes(of: &size) { try output.write(contentsOf: $0) }
        try output.write(contentsOf: payload)
    }
}
