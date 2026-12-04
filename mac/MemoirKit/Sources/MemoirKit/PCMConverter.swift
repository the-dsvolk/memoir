@preconcurrency import AVFoundation  // AVAudioFormat is Sendable only in newer SDKs (the Air builds with Swift 6.1 CLT)

public enum MemoirError: Error, CustomStringConvertible {
    case converter(String)
    case noInputDevice
    case microphoneDenied
    case server(code: String, message: String)
    case unexpectedMessage
    case coreAudio(what: String, status: OSStatus)
    case missingToken(String)
    case localNetworkBlocked(String)
    case protocolMismatch(server: Int, client: Int)
    case disconnected

    public var description: String {
        switch self {
        case .converter(let format): "can't convert from \(format) to 16 kHz mono"
        case .noInputDevice: "no audio input device"
        case .microphoneDenied: "microphone access denied — allow it for your terminal app in System Settings › Privacy & Security › Microphone"
        case .server(let code, let message): "server error \(code): \(message)"
        case .unexpectedMessage: "unexpected message from the server"
        case .coreAudio(let what, let status): "Core Audio couldn't \(what) (OSStatus \(status))"
        case .missingToken(let path): "no server token at \(path) — copy ~/.config/memoir/token from spark-0e81 (INSTALL.md)"
        case .localNetworkBlocked(let host): "can't reach \(host): macOS reports no network for this app — if the server is on "
            + "your LAN, allow Local Network access for it (or your terminal app) in System Settings › Privacy & Security › "
            + "Local Network, then restart it"
        case .protocolMismatch(let server, let client):
            "memoir-asr speaks protocol \(server) and this memoir \(client) — update the "
                + (server < client ? "server on the Spark (INSTALL.md › Server)" : "Mac app and CLI (INSTALL.md › Mac app)")
        case .disconnected: "not connected to the server right now (reconnecting)"
        }
    }
}

/// Converts any PCM buffer to 16 kHz mono Int16. Keeps resampler state between calls, so feed one
/// continuous stream per converter. Not thread-safe: use it from one thread (the audio tap); `stats`
/// can be read from anywhere.
///
/// It heals itself: an `AVAudioConverter` that fails, or stops giving output for audio it is given, is
/// built again (and the buffer converted again), so one bad call can't silence a source for the rest of
/// the meeting — a suspect in the 2026-12-03 call that lost Them after 30 minutes.
public final class PCMConverter: @unchecked Sendable {
    public static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: Double(Wire.sampleRate), channels: 1, interleaved: true)!

    public struct Stats: Sendable, Equatable {
        /// Calls that came back with `.error`.
        public var errors = 0
        /// Times the converter was built again.
        public var rebuilds = 0
        public var lastError: String?
    }

    /// Input buffers in a row with audio but no output before the converter is rebuilt.
    static let maxEmptyRun = 50

    public let inputFormat: AVAudioFormat
    private var converter: AVAudioConverter
    private let ratio: Double
    private var emptyRun = 0
    private let lock = NSLock()  // guards `counts` only
    private var counts = Stats()

    public init(inputFormat: AVAudioFormat) throws {
        self.inputFormat = inputFormat
        converter = try Self.make(inputFormat)
        ratio = Self.outputFormat.sampleRate / inputFormat.sampleRate
    }

    public var stats: Stats { lock.withLock { counts } }

    public func convert(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        switch attempt(buffer) {
        case .success(let samples):
            if samples.isEmpty, buffer.frameLength > 0 {
                emptyRun += 1
                if emptyRun >= Self.maxEmptyRun {
                    emptyRun = 0
                    rebuild(because: "no output for \(Self.maxEmptyRun) buffers in a row")
                }
            } else {
                emptyRun = 0
            }
            return samples
        case .failure(let error):
            lock.withLock {
                counts.errors += 1
                counts.lastError = error
            }
            rebuild(because: error)
            if case .success(let samples) = attempt(buffer) { return samples }
            return []
        }
    }

    private enum Outcome { case success([Int16]), failure(String) }

    private func attempt(_ buffer: AVAudioPCMBuffer) -> Outcome {
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else {
            return .failure("couldn't allocate a \(capacity)-frame output buffer")
        }
        nonisolated(unsafe) let input = buffer
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow  // not .endOfStream: keep the resampler primed
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error {
            return .failure(error.map { "\($0.domain) \($0.code): \($0.localizedDescription)" } ?? "conversion failed")
        }
        guard let channel = output.int16ChannelData else { return .failure("no Int16 output channel") }
        return .success(Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength))))
    }

    private func rebuild(because reason: String) {
        let format = inputFormat.description
        guard let fresh = try? Self.make(inputFormat) else {
            Log.converter.error("converter from \(format, privacy: .public) failed (\(reason, privacy: .public)) and couldn't be rebuilt")
            return
        }
        converter = fresh
        let n = lock.withLock { () -> Int in
            counts.rebuilds += 1
            return counts.rebuilds
        }
        Log.converter.error("converter rebuilt (#\(n)): \(reason, privacy: .public) — from \(format, privacy: .public)")
    }

    private static func make(_ format: AVAudioFormat) throws -> AVAudioConverter {
        guard let converter = AVAudioConverter(from: format, to: outputFormat) else {
            throw MemoirError.converter(format.description)
        }
        converter.downmix = true
        return converter
    }
}

public enum AudioFile {
    /// Reads any audio file AVFoundation can open and returns it as 16 kHz mono Int16.
    public static func load(_ url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(file.length)) else { return [] }
        try file.read(into: buffer)
        return try PCMConverter(inputFormat: file.processingFormat).convert(buffer)
    }
}
