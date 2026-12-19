import Foundation

/// Persisted, user-editable defaults (`~/.hark/config.json`). Every field is
/// optional, so an empty/missing file is valid. Each maps to a flag and an
/// environment variable; the effective value follows
/// flag › env (`$HARK_*`) › config › built-in default (see `ResolvedSettings`).
///
/// Storage is plain typed fields (for clean Codable round-trip); all behavior
/// (display, set, unset, defaults, env, validation) is driven by the declarative
/// `Configuration.settings` registry, so adding a key is a one-line addition
/// there plus a field here.
struct Configuration: Codable, Equatable {
    // Transcription
    var model: String?
    var engine: String?
    var language: String?
    var translate: Bool?
    var device: String?

    // General
    var directory: String?
    var ifExists: String?

    // Capture
    var captureBackend: String?
    var rate: Int?
    var bits: Int?
    var channels: Int?
    var tracks: String?
    var keepAwake: Bool?

    // Segmentation
    var silenceThreshold: Double?
    var vad: Bool?
    var vadThreshold: Double?
    var segmentPause: Double?
    var segmentWindow: Double?
    var gain: Bool?

    // Speaker recognition
    var speakers: Bool?
    var speakerMode: String?
    var speakerLabels: String?
    var diarizeEngine: String?
    var minSpeakers: Int?
    var maxSpeakers: Int?
    var speakerThreshold: Double?

    // Remote control
    var remoteControlPort: Int?

    // Interactive shortcuts (PRD §6.9): key letter → command, stored flat as
    // `"shortcut.<k>"` beside the typed keys. Not part of the settings registry.
    var shortcuts: [Character: String] = [:]

    /// JSON keys mirror the CLI flag/key names (kebab-case) so the file is
    /// hand-editable with familiar names.
    enum CodingKeys: String, CodingKey {
        case model, engine, language, translate, device
        case directory
        case ifExists = "if-exists"
        case captureBackend = "capture-backend"
        case rate, bits, channels, tracks
        case keepAwake = "keep-awake"
        case silenceThreshold = "silence-threshold"
        case vad
        case vadThreshold = "vad-threshold"
        case segmentPause = "segment-pause"
        case segmentWindow = "segment-window"
        case gain
        case speakers
        case speakerMode = "speaker-mode"
        case speakerLabels = "speaker-labels"
        case diarizeEngine = "diarize-engine"
        case minSpeakers = "min-speakers"
        case maxSpeakers = "max-speakers"
        case speakerThreshold = "speaker-threshold"
        case remoteControlPort = "remote-control-port"
    }

    /// The shortcut bindings in key order.
    var shortcutBindings: [ShortcutBinding] {
        shortcuts.keys.sorted().map { ShortcutBinding(key: $0, command: shortcuts[$0]!) }
    }

    /// `~/.hark/config.json`.
    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hark/config.json", isDirectory: false)
    }

    /// Loads the configuration, returning an empty one when the file is absent.
    /// A corrupt file is reported on stderr and treated as empty rather than
    /// failing every command.
    static func load(from url: URL = fileURL) -> Configuration {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            return Configuration()
        }
        do {
            return try JSONDecoder().decode(Configuration.self, from: data)
        } catch {
            Log.notice("warning: ignoring malformed config at \(url.path): \(error)")
            return Configuration()
        }
    }

    /// Writes the configuration, creating `~/.hark` if needed.
    func save(to url: URL = fileURL) throws {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(self).write(to: url, options: .atomic)
        } catch {
            throw HarkError.ioError("cannot write config to \(url.path): \(error)")
        }
    }

    // MARK: Registry-driven access (for `hark config set/unset/show`)

    /// The declarative registry of every configurable setting. Order is the
    /// display order for `config show`.
    static let settings: [Setting] = [
        TypedSetting(.engine, .choice(EngineSpec.all.map(\.name)), "whisper", \.engine,
            parse: ConfigKey.parseEngine, format: { $0 },
            summary: "Transcription engine (whisper, whisperkit, parakeet, apple, gigaam)."),
        TypedSetting(.model, .string, "(unset)", \.model,
            parse: { try ConfigKey.requireNonEmpty($0, .model) }, format: { $0 },
            summary: "Model the engine uses (ggml name or whisperkit/parakeet/gigaam variant)."),
        TypedSetting(.language, .string, "auto", \.language,
            parse: { try ConfigKey.requireNonEmpty($0, .language) }, format: { $0 },
            summary: "Spoken-language hint ('auto' detects it)."),
        TypedSetting(.translate, .bool, "false", \.translate,
            parse: { try ConfigKey.parseBool($0, .translate) }, format: ConfigKey.formatBool,
            summary: "Translate the transcript to English instead of verbatim."),
        TypedSetting(.device, .string, "(system default)", \.device,
            parse: { try ConfigKey.requireNonEmpty($0, .device) }, format: { $0 },
            summary: "Input device for capture (defaults to system input)."),
        TypedSetting(.directory, .string, "(current directory)", \.directory,
            parse: { try ConfigKey.parseDirectory($0, .directory) }, format: { $0 },
            summary: "Base directory for relative artifact paths (-i/-a/-t/--split)."),
        TypedSetting(.ifExists, .choice(ExistingFilePolicy.allowedNames), "ask", \.ifExists,
            parse: { try ConfigKey.parseChoice($0, .ifExists, ExistingFilePolicy.allowedNames) },
            format: { $0 },
            summary: "What to do when an output file exists (ask, error, overwrite, unique)."),

        TypedSetting(.captureBackend, .choice(["auto", "sckit", "coreaudio"]), "auto", \.captureBackend,
            parse: { try ConfigKey.parseChoice($0, .captureBackend, ["auto", "sckit", "coreaudio"]) },
            format: { $0 },
            summary: "System/app capture backend (auto, sckit, coreaudio)."),
        TypedSetting(.rate, .int, "44100", \.rate,
            parse: { try ConfigKey.parseInt($0, .rate, in: 1...768_000) }, format: { String($0) },
            summary: "Capture sample rate in Hz."),
        TypedSetting(.bits, .int, "16", \.bits,
            parse: { try ConfigKey.parseInt($0, .bits, oneOf: [16, 24, 32]) }, format: { String($0) },
            summary: "Capture bit depth (16, 24, or 32)."),
        TypedSetting(.channels, .int, "(auto)", \.channels,
            parse: { try ConfigKey.parseInt($0, .channels, oneOf: [1, 2]) }, format: { String($0) },
            summary: "Capture channels (1 mono, 2 stereo; auto by default)."),
        TypedSetting(
            .tracks, .choice(TrackLayout.allCases.map(\.rawValue)), "mixed", \.tracks,
            parse: { try ConfigKey.parseChoice($0, .tracks, TrackLayout.allCases.map(\.rawValue)) },
            format: { $0 },
            summary: "Layout of the two capture sources in the -a file (mixed, stereo)."),
        TypedSetting(.keepAwake, .bool, "false", \.keepAwake,
            parse: { try ConfigKey.parseBool($0, .keepAwake) }, format: ConfigKey.formatBool,
            summary: "Keep the system awake while recording (also the display in --interactive)."),

        TypedSetting(.silenceThreshold, .double, "-50", \.silenceThreshold,
            parse: { try ConfigKey.parseThreshold($0, .silenceThreshold) }, format: ConfigKey.formatNumber,
            summary: "Amplitude (dBFS) treated as silence for segmentation."),
        TypedSetting(.vad, .bool, "true", \.vad,
            parse: { try ConfigKey.parseBool($0, .vad) }, format: ConfigKey.formatBool,
            summary: "Use on-device voice-activity detection for live segmentation."),
        TypedSetting(.vadThreshold, .double, "0.5", \.vadThreshold,
            parse: { try ConfigKey.parseUnit($0, .vadThreshold) }, format: ConfigKey.formatNumber,
            summary: "VAD speech-probability cutoff (0–1; higher = stricter)."),
        TypedSetting(.segmentPause, .double, "0.7", \.segmentPause,
            parse: { try ConfigKey.parseSegmentPause($0, .segmentPause) }, format: ConfigKey.formatNumber,
            summary: "Seconds of silence that end a live transcript segment."),
        TypedSetting(.segmentWindow, .double, "12", \.segmentWindow,
            parse: { try ConfigKey.parseSegmentWindow($0, .segmentWindow) }, format: ConfigKey.formatNumber,
            summary: "Seconds of unbroken speech after which a segment is cut anyway."),
        TypedSetting(.gain, .bool, "true", \.gain,
            parse: { try ConfigKey.parseBool($0, .gain) }, format: ConfigKey.formatBool,
            summary: "Boost quiet segments before transcription (recording unaffected)."),

        TypedSetting(.speakers, .bool, "false", \.speakers,
            parse: { try ConfigKey.parseBool($0, .speakers) }, format: ConfigKey.formatBool,
            summary: "Label transcript segments by speaker (diarization)."),
        TypedSetting(.speakerMode, .choice(["auto", "source", "acoustic"]), "auto", \.speakerMode,
            parse: { try ConfigKey.parseChoice($0, .speakerMode, ["auto", "source", "acoustic"]) },
            format: { $0 },
            summary: "Labeling mode: auto, source (mic vs system), or acoustic."),
        TypedSetting(.speakerLabels, .string, "You,Others", \.speakerLabels,
            parse: { try ConfigKey.parseLabels($0, .speakerLabels) }, format: { $0 },
            summary: "Names for the two source labels (mic,system)."),
        TypedSetting(.diarizeEngine, .choice(["auto", "streaming", "offline"]), "auto", \.diarizeEngine,
            parse: { try ConfigKey.parseChoice($0, .diarizeEngine, ["auto", "streaming", "offline"]) },
            format: { $0 },
            summary: "Diarizer timing: auto, streaming (live), or offline (at end)."),
        TypedSetting(.minSpeakers, .int, "(unset)", \.minSpeakers,
            parse: { try ConfigKey.parsePositiveInt($0, .minSpeakers) }, format: { String($0) },
            summary: "Fewest distinct speakers for offline/batch diarization (= max forces the count)."),
        TypedSetting(.maxSpeakers, .int, "(unset)", \.maxSpeakers,
            parse: { try ConfigKey.parsePositiveInt($0, .maxSpeakers) }, format: { String($0) },
            summary: "Most distinct speakers for offline/batch diarization (= min forces the count)."),
        TypedSetting(
            .speakerThreshold, .double, ConfigKey.formatNumber(DiarizationDefaults.clusteringThreshold),
            \.speakerThreshold,
            parse: { try ConfigKey.parseUnit($0, .speakerThreshold) }, format: ConfigKey.formatNumber,
            summary: "Offline/batch voice-distance cut (0–1; lower splits more, default 0.68)."),

        TypedSetting(.remoteControlPort, .int, "8473", \.remoteControlPort,
            parse: { try ConfigKey.parseInt($0, .remoteControlPort, in: 1...65535) },
            format: { String($0) },
            summary: "Default TCP port the --remote-control agent binds when none is given."),
    ]

    static let settingsByKey: [ConfigKey: Setting] = Dictionary(
        uniqueKeysWithValues: settings.map { ($0.key, $0) })

    /// Returns the stored value for `key` rendered as a string, or nil when unset.
    func displayValue(for key: ConfigKey) -> String? {
        Self.settingsByKey[key]?.configDisplay(self)
    }

    /// Parses and stores a string `value` for `key`, throwing a usage error on a
    /// malformed/invalid value (shared with environment parsing).
    mutating func set(_ key: ConfigKey, rawValue value: String) throws {
        try Self.settingsByKey[key]?.set(value, into: &self)
    }

    /// Clears `key`.
    mutating func unset(_ key: ConfigKey) {
        Self.settingsByKey[key]?.clear(from: &self)
    }

    /// All set key/value pairs, in registry order, for display.
    func entries() -> [(key: String, value: String)] {
        ConfigKey.allCases.compactMap { key in
            displayValue(for: key).map { (key.rawValue, $0) }
        }
    }
}

// MARK: Codable with the free-form `shortcut.<k>` keys

extension Configuration {
    /// A JSON key that is not in `CodingKeys`: the `shortcut.<k>` bindings.
    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    /// Decodes the typed keys as synthesized, then every `shortcut.<k>` key.
    /// A malformed binding (bad key, blank command) is skipped with a notice
    /// rather than failing the whole file; other unknown keys are ignored as
    /// before.
    init(from decoder: Decoder) throws {
        let typed = try decoder.container(keyedBy: CodingKeys.self)
        model = try typed.decodeIfPresent(String.self, forKey: .model)
        engine = try typed.decodeIfPresent(String.self, forKey: .engine)
        language = try typed.decodeIfPresent(String.self, forKey: .language)
        translate = try typed.decodeIfPresent(Bool.self, forKey: .translate)
        device = try typed.decodeIfPresent(String.self, forKey: .device)
        directory = try typed.decodeIfPresent(String.self, forKey: .directory)
        ifExists = try typed.decodeIfPresent(String.self, forKey: .ifExists)
        captureBackend = try typed.decodeIfPresent(String.self, forKey: .captureBackend)
        rate = try typed.decodeIfPresent(Int.self, forKey: .rate)
        bits = try typed.decodeIfPresent(Int.self, forKey: .bits)
        channels = try typed.decodeIfPresent(Int.self, forKey: .channels)
        tracks = try typed.decodeIfPresent(String.self, forKey: .tracks)
        keepAwake = try typed.decodeIfPresent(Bool.self, forKey: .keepAwake)
        silenceThreshold = try typed.decodeIfPresent(Double.self, forKey: .silenceThreshold)
        vad = try typed.decodeIfPresent(Bool.self, forKey: .vad)
        vadThreshold = try typed.decodeIfPresent(Double.self, forKey: .vadThreshold)
        segmentPause = try typed.decodeIfPresent(Double.self, forKey: .segmentPause)
        segmentWindow = try typed.decodeIfPresent(Double.self, forKey: .segmentWindow)
        gain = try typed.decodeIfPresent(Bool.self, forKey: .gain)
        speakers = try typed.decodeIfPresent(Bool.self, forKey: .speakers)
        speakerMode = try typed.decodeIfPresent(String.self, forKey: .speakerMode)
        speakerLabels = try typed.decodeIfPresent(String.self, forKey: .speakerLabels)
        diarizeEngine = try typed.decodeIfPresent(String.self, forKey: .diarizeEngine)
        minSpeakers = try typed.decodeIfPresent(Int.self, forKey: .minSpeakers)
        maxSpeakers = try typed.decodeIfPresent(Int.self, forKey: .maxSpeakers)
        speakerThreshold = try typed.decodeIfPresent(Double.self, forKey: .speakerThreshold)
        remoteControlPort = try typed.decodeIfPresent(Int.self, forKey: .remoteControlPort)

        let free = try decoder.container(keyedBy: AnyKey.self)
        for key in free.allKeys where key.stringValue.lowercased().hasPrefix(ShortcutBinding.prefix) {
            let command = (try? free.decode(String.self, forKey: key)) ?? ""
            do {
                let binding = try ShortcutBinding.make(configKey: key.stringValue, command: command)
                shortcuts[binding.key] = binding.command
            } catch {
                Log.notice("warning: ignoring config key '\(key.stringValue)': \(error)")
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var typed = encoder.container(keyedBy: CodingKeys.self)
        try typed.encodeIfPresent(model, forKey: .model)
        try typed.encodeIfPresent(engine, forKey: .engine)
        try typed.encodeIfPresent(language, forKey: .language)
        try typed.encodeIfPresent(translate, forKey: .translate)
        try typed.encodeIfPresent(device, forKey: .device)
        try typed.encodeIfPresent(directory, forKey: .directory)
        try typed.encodeIfPresent(ifExists, forKey: .ifExists)
        try typed.encodeIfPresent(captureBackend, forKey: .captureBackend)
        try typed.encodeIfPresent(rate, forKey: .rate)
        try typed.encodeIfPresent(bits, forKey: .bits)
        try typed.encodeIfPresent(channels, forKey: .channels)
        try typed.encodeIfPresent(tracks, forKey: .tracks)
        try typed.encodeIfPresent(keepAwake, forKey: .keepAwake)
        try typed.encodeIfPresent(silenceThreshold, forKey: .silenceThreshold)
        try typed.encodeIfPresent(vad, forKey: .vad)
        try typed.encodeIfPresent(vadThreshold, forKey: .vadThreshold)
        try typed.encodeIfPresent(segmentPause, forKey: .segmentPause)
        try typed.encodeIfPresent(segmentWindow, forKey: .segmentWindow)
        try typed.encodeIfPresent(gain, forKey: .gain)
        try typed.encodeIfPresent(speakers, forKey: .speakers)
        try typed.encodeIfPresent(speakerMode, forKey: .speakerMode)
        try typed.encodeIfPresent(speakerLabels, forKey: .speakerLabels)
        try typed.encodeIfPresent(diarizeEngine, forKey: .diarizeEngine)
        try typed.encodeIfPresent(minSpeakers, forKey: .minSpeakers)
        try typed.encodeIfPresent(maxSpeakers, forKey: .maxSpeakers)
        try typed.encodeIfPresent(speakerThreshold, forKey: .speakerThreshold)
        try typed.encodeIfPresent(remoteControlPort, forKey: .remoteControlPort)

        var free = encoder.container(keyedBy: AnyKey.self)
        for binding in shortcutBindings {
            try free.encode(binding.command, forKey: AnyKey(stringValue: binding.configKey))
        }
    }
}
