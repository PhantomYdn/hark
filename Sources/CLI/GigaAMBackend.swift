import AVFoundation
import Darwin
import Foundation

enum GigaAMModel: String, CaseIterable {
    case rnnt = "v4-e2e-rnnt"
    case ctc = "v4-e2e-ctc"

    static func resolve(_ name: String?) throws -> GigaAMModel {
        guard let name else { return .rnnt }
        guard let model = GigaAMModel(rawValue: name) else {
            throw HarkError.usage("unknown GigaAM model '\(name)'; use v4-e2e-rnnt or v4-e2e-ctc.")
        }
        return model
    }

    static func configuredName(_ flag: String?) -> String {
        flag ?? selection(config: .load(), environment: ProcessInfo.processInfo.environment).model.rawValue
    }

    // The model setting is shared across engines. Ignore defaults that belong to another engine.
    private static func selection(
        config: Configuration, environment: [String: String]
    ) -> (model: GigaAMModel, source: SettingSource) {
        if let name = environment[ConfigKey.model.environmentName], let model = Self(rawValue: name) {
            return (model, .env)
        }
        if let name = config.model, let model = Self(rawValue: name) {
            return (model, .config)
        }
        return (.rnnt, .default)
    }

    static func current(
        config: Configuration, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (model: GigaAMModel, source: SettingSource)? {
        let engine = Configuration.settingsByKey[.engine]?.effective(config: config, env: environment)
        guard engine?.value == "gigaam" else { return nil }
        return selection(config: config, environment: environment)
    }
}

final class GigaAMBackend: TranscriptionBackend {
    static let supportedCapabilities = EngineCapabilities(autoDetect: true, translate: false, usesModelFile: true)
    private static let sampleRate = 16_000
    private static let maxFrames = 30 * sampleRate

    private let model: GigaAMModel
    private let worker: GigaAMWorker
    private let cueLimits: CueLimits
    let capabilities = GigaAMBackend.supportedCapabilities
    let minimumAudioSeconds = 0.02
    var label: String { "gigaam (\(model.rawValue))" }

    struct Result: Decodable {
        let text: String
        let tokens: [String]
        let timestamps: [Double]

        func cues(start: Double, duration: Double, limits: CueLimits) -> [TranscriptCue] {
            let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return [] }
            guard !timestamps.isEmpty, tokens.count == timestamps.count,
                tokens.joined().trimmingCharacters(in: .whitespacesAndNewlines) == body,
                timestamps.allSatisfy({ (0...duration).contains($0) }),
                zip(timestamps, timestamps.dropFirst()).allSatisfy({ $0 <= $1 })
            else {
                return [TranscriptCue(start: start, end: start + duration, text: body)]
            }

            var cues: [TranscriptCue] = []
            var begin = tokens.startIndex
            for index in tokens.indices {
                let next = index + 1
                let last = next == tokens.endIndex
                let end = last ? duration : timestamps[next]
                let punctuation = tokens[index].last.map { ".!?".contains($0) } ?? false
                let boundary = !last && (tokens[index].last?.isWhitespace == true
                    || tokens[next].first?.isWhitespace == true)
                let longEnough = end - timestamps[begin] >= limits.maxSeconds
                let pause = end - timestamps[index] >= limits.pauseSeconds
                guard last || (end > timestamps[begin] && (punctuation || (boundary && (pause || longEnough))))
                else { continue }
                let segment = tokens[begin...index].joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if !segment.isEmpty {
                    let tail = min(end, timestamps[index] + 0.04)
                    cues.append(TranscriptCue(
                        start: start + timestamps[begin], end: start + tail, text: segment))
                }
                begin = next
            }
            return cues
        }
    }

    static func make(
        model name: String?, language: String?, cueLimits: CueLimits = .default
    ) throws -> GigaAMBackend {
        let model = try prepare(model: name)
        guard let executable = Bundle.main.executableURL else {
            throw HarkError.software("could not locate the running Hark executable.")
        }
        if let language, !language.isEmpty, language.lowercased() != "auto" {
            Log.notice("gigaam is bilingual (Russian and English); ignoring --language \(language).")
        }
        return try GigaAMBackend(model: model, binary: executable, directory: model.directory, cueLimits: cueLimits)
    }

    static func prepare(model name: String?) throws -> GigaAMModel {
        let model = try GigaAMModel.resolve(name)
        if !model.isInstalled { try model.download(force: false) }
        return model
    }

    init(model: GigaAMModel, binary: URL, directory: URL, cueLimits: CueLimits) throws {
        self.model = model
        self.cueLimits = cueLimits
        worker = try GigaAMWorker(
            binary: binary, arguments: [GigaAMWorkerCommand.commandName, model.rawValue, directory.path])
    }

    func transcribe(
        wavFile: URL, language: String?, translate: Bool, format: TranscriptOutputFormat
    ) throws -> String {
        try transcribe(wavFile: wavFile, language: language, translate: translate, format: format) { _ in }
    }

    func transcribe(
        wavFile: URL, language: String?, translate: Bool, format: TranscriptOutputFormat,
        progress: @escaping @Sendable (Double) -> Void
    ) throws -> String {
        let audio = try AVAudioFile(forReading: wavFile)
        guard audio.processingFormat.sampleRate == Double(Self.sampleRate),
            audio.processingFormat.channelCount == 1,
            let buffer = AVAudioPCMBuffer(
                pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(Self.maxFrames))
        else {
            throw HarkError.software("gigaam requires normalized 16 kHz mono audio.")
        }
        var cues: [TranscriptCue] = []
        var texts: [String] = []
        while audio.framePosition < audio.length {
            let start = audio.framePosition
            let remaining = audio.length - start
            try audio.read(into: buffer, frameCount: AVAudioFrameCount(min(remaining, Int64(Self.maxFrames))))
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { break }
            let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
            let end = remaining > Self.maxFrames ? Self.quietBoundary(in: samples) : samples.count
            if end < samples.count { audio.framePosition = start + Int64(end) }
            if samples.prefix(end).allSatisfy({ $0 == 0 }) {
                progress(Double(audio.framePosition) / Double(audio.length))
                continue
            }
            let minFrames = Int(minimumAudioSeconds * Double(Self.sampleRate))
            var request = Data(UnsafeRawBufferPointer(start: channel, count: end * MemoryLayout<Float>.size))
            if end < minFrames { request.append(Data(count: (minFrames - end) * MemoryLayout<Float>.size)) }
            let reply = try worker.recognize(request)
            let result = try JSONDecoder().decode(Result.self, from: reply)
            let body = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { texts.append(body) }
            if format != .txt {
                cues += result.cues(
                    start: Double(start) / Double(Self.sampleRate),
                    duration: Double(end) / Double(Self.sampleRate), limits: cueLimits)
            }
            progress(Double(audio.framePosition) / Double(audio.length))
        }
        return TranscriptFormatting.render(
            cues: cues, fullText: texts.joined(separator: " "), format: format)
    }

    // Keep every sample and prefer a quiet cut in the last five seconds of a full window.
    private static func quietBoundary(in samples: UnsafeBufferPointer<Float>) -> Int {
        let width = sampleRate / 10
        guard samples.count > 5 * sampleRate else { return samples.count }
        let first = samples.count - 5 * sampleRate
        var boundary = samples.count
        var quietest = Float.infinity
        for index in stride(from: samples.count - width, through: first, by: -width) {
            let energy = samples[index..<(index + width)].reduce(Float.zero) { $0 + $1 * $1 }
            if energy < quietest {
                quietest = energy
                boundary = index + width / 2
            }
        }
        return boundary
    }

    func shutdown() { worker.shutdown() }
}

private final class GigaAMWorker {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var stopped = false

    init(binary: URL, arguments: [String]) throws {
        process.executableURL = binary
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        let fd = input.fileHandleForWriting.fileDescriptor
        let responseFD = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETNOSIGPIPE, 1) != -1, fcntl(fd, F_SETFL, O_NONBLOCK) != -1,
            fcntl(responseFD, F_SETFL, O_NONBLOCK) != -1
        else {
            throw HarkError.ioError("could not configure the GigaAM worker pipe.")
        }
        do {
            try process.run()
            let deadline = ProcessInfo.processInfo.systemUptime + 60
            guard try readFrame(deadline: deadline) == Data("hark-gigaam/1".utf8) else {
                throw HarkError.software("unexpected GigaAM worker protocol version.")
            }
        } catch {
            shutdown()
            throw HarkError.unavailable("could not start the GigaAM worker: \(error)")
        }
    }

    deinit { shutdown() }

    func recognize(_ samples: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else {
            throw HarkError.transcriptionStopped(HarkError.software("the GigaAM worker has stopped."))
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 120
        var count = UInt32(samples.count / MemoryLayout<Float>.size).littleEndian
        do {
            try withUnsafeBytes(of: &count) { try write($0, deadline: deadline) }
            try samples.withUnsafeBytes { try write($0, deadline: deadline) }
            return try readFrame(deadline: deadline)
        } catch {
            stop()
            throw HarkError.transcriptionStopped(error)
        }
    }

    private func write(_ data: UnsafeRawBufferPointer, deadline: TimeInterval) throws {
        let fd = input.fileHandleForWriting.fileDescriptor
        var offset = 0
        while offset < data.count {
            try wait(fd, events: Int16(POLLOUT), deadline: deadline)
            let written = Darwin.write(fd, data.baseAddress! + offset, data.count - offset)
            if written < 0 && (errno == EAGAIN || errno == EINTR) { continue }
            guard written > 0 else { throw HarkError.software("could not write audio to GigaAM.") }
            offset += written
        }
    }

    private func readFrame(deadline: TimeInterval) throws -> Data {
        let size = try read(4, deadline: deadline).withUnsafeBytes {
            Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)))
        }
        guard (1...1_048_576).contains(size) else {
            throw HarkError.software("invalid response size from the GigaAM worker.")
        }
        return try read(size, deadline: deadline)
    }

    private func read(_ size: Int, deadline: TimeInterval) throws -> Data {
        let fd = output.fileHandleForReading.fileDescriptor
        var data = Data(count: size)
        try data.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < size {
                try wait(fd, events: Int16(POLLIN), deadline: deadline)
                let count = Darwin.read(fd, buffer.baseAddress! + offset, size - offset)
                if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                guard count > 0 else {
                    throw HarkError.software("the GigaAM worker exited before sending a response.")
                }
                offset += count
            }
        }
        return data
    }

    private func wait(_ fd: Int32, events: Int16, deadline: TimeInterval) throws {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw HarkError.software("the GigaAM worker timed out.") }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&descriptor, 1, Int32((remaining * 1000).rounded(.up)))
            if result > 0 { return }
            if result < 0 && errno != EINTR {
                throw HarkError.ioError("could not poll the GigaAM worker.")
            }
        }
    }

    func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        stop()
    }

    private func stop() {
        guard !stopped else { return }
        stopped = true
        try? input.fileHandleForWriting.close()
        let deadline = ProcessInfo.processInfo.systemUptime + 0.1
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        try? output.fileHandleForReading.close()
    }
}
