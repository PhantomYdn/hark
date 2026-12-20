import AVFoundation
import Foundation
import Testing

@testable import CLI

@Suite("GigaAM")
struct GigaAMTests {
    @Test func modelSelection() throws {
        #expect(try GigaAMModel.resolve(nil) == .rnnt)
        #expect(try GigaAMModel.resolve("v4-e2e-ctc") == .ctc)
        #expect(throws: HarkError.self) { try GigaAMModel.resolve("v3") }
        #expect(ModelCatalog.parse("gigaam").modelId == "v4-e2e-rnnt")
        #expect(ModelCatalog.parse("gigaam:v4-e2e-ctc").engine == "gigaam")
    }

    @Test func modelOverrides() throws {
        let config = Configuration(model: "v4-e2e-rnnt", engine: "gigaam")
        let env = ["HARK_WHISPER_MODEL": "v4-e2e-ctc"]
        let current = try #require(GigaAMModel.current(config: config, environment: env))
        #expect(current.model == .ctc)
        #expect(current.source == .env)
        #expect(GigaAMModel.configuredName("v4-e2e-rnnt") == "v4-e2e-rnnt")
        #expect(GigaAMModel.configuredName("unknown") == "unknown")
        #expect(GigaAMModel.current(config: config, environment: ["HARK_ENGINE": "apple"]) == nil)
    }

    @Test func ignoresDefaultsForOtherEngines() throws {
        let config = Configuration(model: "v4-e2e-ctc", engine: "gigaam")
        for value in ["", "large-v3-turbo"] {
            let env = ["HARK_WHISPER_MODEL": value]
            let current = try #require(GigaAMModel.current(config: config, environment: env))
            #expect(current.model == .ctc)
            #expect(current.source == .config)
        }
        let whisper = Configuration(model: "large-v3-turbo", engine: "whisper")
        let current = try #require(GigaAMModel.current(config: whisper, environment: ["HARK_ENGINE": "gigaam"]))
        #expect(current.model == .rnnt)
        #expect(current.source == .default)
    }

    @Test(arguments: GigaAMModel.allCases)
    func configSuggestsGigaAM(model: GigaAMModel) {
        let note = ConfigSet.modelNote(value: model.rawValue, configuredEngine: nil, installedEngine: nil)
        #expect(note?.contains("hark config set engine gigaam") == true)
        #expect(ConfigSet.modelNote(value: model.rawValue, configuredEngine: "gigaam", installedEngine: nil) == nil)
    }

    @Test func cuesUseTokenTimesAndOffset() {
        let result = GigaAMBackend.Result(
            text: "First. Second", tokens: [" First", ".", " Second"], timestamps: [0.2, 0.6, 1.4])
        let cues = result.cues(start: 30, duration: 2, limits: .default)
        #expect(cues.map(\.text) == ["First.", "Second"])
        #expect(cues.map(\.start) == [30.2, 31.4])
        #expect(cues[0].end < cues[1].start)
    }

    @Test func cuesPreserveTextWhenTokensDoNotMatch() {
        let result = GigaAMBackend.Result(text: "Hello!", tokens: ["hello"], timestamps: [0.2])
        let cues = result.cues(start: 30, duration: 2, limits: .default)
        #expect(cues.map(\.text) == ["Hello!"])
        #expect(cues.map(\.start) == [30])
        #expect(cues.map(\.end) == [32])
    }

    @Test func liveSinkSurfacesWorkerExitAndKeepsEarlierTranscript() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("helper")
        let script = #"""
            #!/bin/sh
            printf '\015\000\000\000hark-gigaam/1'
            /usr/bin/head -c 64004 >/dev/null
            printf '\064\000\000\000{"text":"First segment","tokens":[],"timestamps":[]}'
            /usr/bin/head -c 1 >/dev/null
            """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let backend = try GigaAMBackend(model: .rnnt, binary: executable, directory: directory, cueLimits: .default)
        let output = directory.appendingPathComponent("transcript.txt")
        let writer = try LiveTranscriptWriter(destination: .file(output.path), format: .txt)
        let sink = LiveTranscriber(
            backend: backend, writer: writer, ownsBackend: true, ownsWriter: true,
            speaker: nil, language: nil, translate: false, captureFormat: AudioPipeline.whisperFormat,
            silenceThresholdDBFS: -45, labelName: "test", useVad: false, useGain: false,
            pauseSeconds: 0.5, maxWindowSeconds: 30)

        for _ in 0..<3 {
            try sink.write(Data(repeating: 32, count: 16000))
            try sink.write(Data(count: 16000))
        }
        try sink.finalize()

        let error = try #require(throws: HarkError.self) { try sink.rethrowErrors() }
        #expect(error.stopsTranscription)
        #expect(error.code == .software)
        #expect(try String(contentsOf: output, encoding: .utf8) == "First segment\n")
    }

    @Test(arguments: GigaAMModel.allCases)
    func liveSinkTranscribesTwoSegments(model: GigaAMModel) throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixture = environment["HARK_TEST_GIGAAM_WAV"] else { return }
        let binary = try #require(environment["HARK_TEST_GIGAAM_BIN"])
        let wav = try AVAudioFile(
            forReading: URL(fileURLWithPath: fixture), commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try #require(AVAudioPCMBuffer(
            pcmFormat: wav.processingFormat, frameCapacity: AVAudioFrameCount(wav.length)))
        try wav.read(into: buffer)
        #expect(wav.processingFormat.sampleRate == 16000)
        #expect(wav.processingFormat.channelCount == 1)
        let samples = try #require(buffer.int16ChannelData?[0])
        let clip = Data(bytes: samples, count: Int(buffer.frameLength) * MemoryLayout<Int16>.size)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let backend = try GigaAMBackend(
            model: model, binary: URL(fileURLWithPath: binary), directory: model.directory, cueLimits: .default)
        let writer = try LiveTranscriptWriter(destination: .file(output.path), format: .txt)
        let sink = LiveTranscriber(
            backend: backend, writer: writer, ownsBackend: true, ownsWriter: true,
            speaker: nil, language: nil, translate: false, captureFormat: AudioPipeline.whisperFormat,
            silenceThresholdDBFS: -45, labelName: "test", useVad: false, useGain: false,
            pauseSeconds: 0.5, maxWindowSeconds: 30)
        for _ in 0..<2 {
            try sink.write(clip)
            try sink.write(Data(count: 16000))
        }
        try sink.finalize()
        try sink.rethrowErrors()
        let lines = try String(contentsOf: output, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines.count == 2 && lines[0] == lines[1])
    }
}
