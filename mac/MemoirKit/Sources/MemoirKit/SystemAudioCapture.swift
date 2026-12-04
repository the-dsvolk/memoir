import AVFoundation
import CoreAudio

/// Everything the Mac plays (except memoir itself) as a stream of 16 kHz mono Int16 chunks.
///
/// A Core Audio process tap (macOS 14.2+) inside a private aggregate device on the default output
/// (DESIGN.md §4.1). The audio is taken before the speakers, so speakers or headphones don't matter.
/// There is no API to check the permission: when "System Audio Recording" is denied, every call
/// succeeds and the buffers are silent.
///
/// **Sample rate.** The buffers come on the aggregate device's clock, which is the output device's —
/// 44.1 kHz on a Yeti's headphone jack, 24 kHz on AirPods while a call app uses their mic — but the tap
/// (and the aggregate's input stream) say 48 kHz whatever the output runs at. Read as 48 kHz, Them came
/// out at 92 % (Yeti) or 50 % (AirPods in a call) of real time, and a 14-minute call became 7 minutes of
/// sped-up transcript (2026-11-19, 2026-12-03). So the converter takes the aggregate device's rate, the
/// tap is rebuilt when the output's rate changes, and a meter checks the rate against the IO proc's host
/// times (`RateMeter`, `RateCheck`).
///
/// It looks after itself: a watchdog checks the tap every second and builds it again — tap, aggregate
/// device and converter — when it stops calling back, gives buffers the converter can't turn into audio,
/// sends only digital silence while another app is playing, changes format or rate, delivers audio at a
/// different rate than it is read at, or its output device goes away or stops being the default. Holes
/// (a restart, a stall) are filled with silence by the host clock, so Them stays in step with the mic.
/// Every 30 s a health line goes to the unified log (`Log.systemAudio`), and `stats` ends up in
/// `meeting.json` `system_audio`.
public final class SystemAudioCapture: @unchecked Sendable {
    public struct Restart: Sendable {
        /// Seconds since the capture started (≈ the meeting clock).
        public let t: Double
        public let reason: String
        /// False if the new tap couldn't be opened (it is retried every few seconds).
        public let ok: Bool
    }

    public struct Stats: Sendable {
        /// Audio that came from the tap.
        public var seconds: Double
        /// Of that, chunks of exact zeros.
        public var silentSeconds: Double
        /// Silence put in for holes (restarts, stalls).
        public var filledSeconds: Double
        public var converterErrors: Int
        public var converterRebuilds: Int
        public var restarts: [Restart]
        /// The rate the tap's buffers were read at (Hz), and the rate they really came at, measured from
        /// the IO proc's host times (nil until 10 s of steady callbacks).
        public var sampleRate: Double = 0
        public var measuredRate: Double? = nil
    }

    /// Seconds between health lines in the log.
    var statsInterval: Double = 30
    /// Wait before trying again when a restart couldn't open the tap.
    var reopenDelay: Double = 2
    /// Steady callbacks needed before the measured rate is trusted; doubles after each rate restart.
    var rateSpan: Double = 10
    var maxRateSpan: Double = 320

    /// Name of the output device the tap is attached to, and the tap's native format — for display.
    public private(set) var outputDeviceName = ""
    public private(set) var tapFormat = ""

    /// Sees each chunk, with the host time (s) of its first sample — the echo gate's reference.
    private let observe: (@Sendable ([Int16], Double) -> Void)?
    private let ioQueue = DispatchQueue(label: "memoir.system-audio", qos: .userInteractive)
    private let control = DispatchQueue(label: "memoir.system-audio.control", qos: .userInitiated)
    private let controlKey = DispatchSpecificKey<Bool>()

    private struct Tap {
        var tapID = AudioObjectID(kAudioObjectUnknown)
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        var procID: AudioDeviceIOProcID?
        var outputID = AudioDeviceID(kAudioObjectUnknown)
        var outputName = ""
        /// The rate the buffers are read at (the converter's input).
        var sampleRate = 0.0
        /// What Core Audio said when the tap was opened: the tap's format, the aggregate device's and
        /// the output device's nominal rates (0 if unreadable). A change in any of them → rebuild.
        var tapRate = 0.0
        var aggregateRate = 0.0
        var outputRate = 0.0
        var channels: UInt32 = 0
        var converter: PCMConverter?
    }

    /// A rate measured on a tap that Core Audio reported wrongly: used again while the same output
    /// reports the same rate, so a rebuild doesn't fall back to the wrong one.
    private struct RateOverride {
        var outputID: AudioDeviceID
        var aggregateRate: Double
        var rate: Double
    }

    // Control queue only.
    private var tap: Tap?
    private var timer: DispatchSourceTimer?
    private var continuation: AsyncStream<[Int16]>.Continuation?
    private var watchdog = TapWatchdog()
    private var startedAt = 0.0
    private var lastStatsLog = 0.0
    private var nextReopen: Double?
    private var failedReopens = 0
    private var stopped = false
    private var closedConverters = PCMConverter.Stats()  // summed over taps already closed
    private var rateOverride: RateOverride?
    private var currentRateSpan: Double?  // nil: rateSpan
    private var sampleRate = 0.0  // of the last tap opened, for stats after it's closed
    private var measuredRate: Double?

    // Shared with the audio callback: under `lock`.
    private let lock = NSLock()
    private var generation = 0  // callbacks from an older tap are ignored
    private var health = Health()
    private var meter = RateMeter()
    private var filler = GapFiller()
    private var totals = Totals()
    private var window = Totals()
    private var restarts: [Restart] = []

    private struct Health {
        var openedAt = 0.0
        var lastCallback = 0.0
        var lastSamples = 0.0
        var callbacks = 0  // since the tap was opened
        var silentSince: Double?
    }

    private struct Totals {
        var samples = 0
        var silent = 0
        var filled = 0
        var callbacks = 0
        var peak: Int32 = 0
        var sumsq = 0.0
    }

    public init(observe: (@Sendable ([Int16], Double) -> Void)? = nil) {
        self.observe = observe
        control.setSpecific(key: controlKey, value: true)
    }

    deinit { stop() }

    public func start() throws -> AsyncStream<[Int16]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [Int16].self, bufferingPolicy: .unbounded)
        try onControl {
            self.continuation = continuation
            startedAt = Self.now
            lastStatsLog = startedAt
            do {
                tap = try open()
            } catch {
                continuation.finish()
                self.continuation = nil
                throw error
            }
            let timer = DispatchSource.makeTimerSource(queue: control)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
        let device = outputDeviceName, format = tapFormat
        Log.systemAudio.notice("system audio: tap started on \(device, privacy: .public) (\(format, privacy: .public))")
        return stream
    }

    public func stop() {
        onControl {
            guard !stopped else { return }
            stopped = true
            timer?.cancel()
            timer = nil
            logStats(now: Self.now)
            lock.withLock { generation += 1 }
            if let tap { close(tap) }
            tap = nil
            let s = statsLocked()
            Log.systemAudio.notice("system audio: stopped — \(s.seconds, format: .fixed(precision: 1), privacy: .public) s of audio, \(s.silentSeconds, format: .fixed(precision: 1), privacy: .public) s digital silence, \(s.filledSeconds, format: .fixed(precision: 1), privacy: .public) s filled, \(s.restarts.count, privacy: .public) restarts, \(s.converterErrors, privacy: .public) converter errors")
            continuation?.finish()
            continuation = nil
        }
    }

    /// What happened to the capture so far — for `meeting.json`.
    public var stats: Stats { onControl { statsLocked() } }

    // MARK: - Watchdog

    private func tick() {
        guard !stopped else { return }
        let now = Self.now
        if let current = tap {
            let h = lock.withLock { health }
            let observation = TapWatchdog.Observation(
                now: now, lastCallback: h.lastCallback, lastSamples: h.lastSamples, callbacks: h.callbacks,
                silentSince: h.silentSince,
                othersPlaying: h.silentSince == nil ? nil : CoreAudioProperty.playingProcess(),
                deviceProblem: deviceProblem(current),
                converterRebuilds: current.converter?.stats.rebuilds ?? 0)
            if let reason = watchdog.check(observation) ?? rateProblem(current) {
                restart(because: reason, now: now)
            }
        } else if let due = nextReopen, now >= due {
            restart(because: "the last restart couldn't open the tap", now: now, reopening: true)
        }
        if now - lastStatsLog >= statsInterval { logStats(now: now) }
    }

    /// Why the tap's device can't be trusted any more, if it can't.
    private func deviceProblem(_ tap: Tap) -> String? {
        if let current = try? CoreAudioProperty.get(AudioObjectID(kAudioObjectSystemObject),
                                                    kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID()),
           current != tap.outputID {
            let name = (try? CoreAudioProperty.string(current, kAudioObjectPropertyName)) ?? "device \(current)"
            return "the default output changed from \(tap.outputName) to \(name)"
        }
        let alive = try? CoreAudioProperty.get(tap.aggregateID, kAudioDevicePropertyDeviceIsAlive, UInt32(0))
        if alive != 1 { return "the tap's aggregate device is gone" }
        if let format = try? CoreAudioProperty.get(tap.tapID, kAudioTapPropertyFormat, AudioStreamBasicDescription()),
           format.mSampleRate != tap.tapRate || format.mChannelsPerFrame != tap.channels {
            return "the tap's format changed from \(Int(tap.tapRate)) Hz \(tap.channels) ch to "
                + "\(Int(format.mSampleRate)) Hz \(format.mChannelsPerFrame) ch"
        }
        // AirPods go from 48 to 24 kHz when a call app opens their mic, without changing the device.
        for (device, opened) in [(tap.aggregateID, tap.aggregateRate), (tap.outputID, tap.outputRate)] where opened > 0 {
            if let now = Self.nominalRate(device), now != opened {
                return "the output's sample rate changed from \(Int(opened)) to \(Int(now)) Hz"
            }
        }
        return nil
    }

    /// Why the tap's buffers are read at the wrong rate, if they are: compares the rate they really come
    /// at (frames per second of host time) with the converter's. Remembers the measured rate for the
    /// rebuild, and waits twice as long before the next verdict, so a rate it can't pin down doesn't
    /// restart the tap every 10 s.
    private func rateProblem(_ tap: Tap) -> String? {
        let span = currentRateSpan ?? rateSpan
        guard let measured = lock.withLock({ meter.rate(over: span) }) else { return nil }
        measuredRate = measured
        guard let actual = RateCheck.actualRate(measured: measured, readAt: tap.sampleRate) else {
            currentRateSpan = nil
            return nil
        }
        currentRateSpan = min(2 * span, maxRateSpan)
        rateOverride = RateOverride(outputID: tap.outputID, aggregateRate: tap.aggregateRate, rate: actual)
        return String(format: "the tap delivers %.0f Hz but was read as %.0f Hz (now read as %.0f Hz)",
                      measured, tap.sampleRate, actual)
    }

    static func nominalRate(_ device: AudioObjectID) -> Double? {
        guard let rate = try? CoreAudioProperty.get(device, kAudioDevicePropertyNominalSampleRate, Float64(0)),
              rate > 0 else { return nil }
        return rate
    }

    private func restart(because reason: String, now: Double, reopening: Bool = false) {
        if let old = tap {
            lock.withLock { generation += 1 }
            close(old)
            tap = nil
        }
        do {
            tap = try open()
            nextReopen = nil
            let note = reopening ? " (after \(failedReopens) failed attempts)" : ""
            failedReopens = 0
            record(Restart(t: now - startedAt, reason: reason + note, ok: true))
            let n = lock.withLock { restarts.count }
            let device = outputDeviceName, format = tapFormat
            Log.systemAudio.error("system audio: restarted the tap (#\(n, privacy: .public)): \(reason, privacy: .public)\(note, privacy: .public) — now on \(device, privacy: .public), \(format, privacy: .public)")
        } catch {
            nextReopen = now + reopenDelay
            failedReopens += 1
            if !reopening { record(Restart(t: now - startedAt, reason: reason, ok: false)) }
            if failedReopens == 1 || failedReopens % 30 == 0 {
                Log.systemAudio.error("system audio: couldn't restart the tap (\(reason, privacy: .public)): \(String(describing: error), privacy: .public) — trying again every \(self.reopenDelay, privacy: .public) s")
            }
        }
    }

    private func record(_ restart: Restart) {
        lock.withLock { restarts.append(restart) }
    }

    private func logStats(now: Double) {
        let span = now - lastStatsLog
        lastStatsLog = now
        let (w, restartCount) = lock.withLock { () -> (Totals, Int) in
            defer { window = Totals() }
            return (window, restarts.count)
        }
        let rate = Double(Wire.sampleRate)
        let seconds = Double(w.samples) / rate
        let silent = w.samples > 0 ? 100 * Double(w.silent) / Double(w.samples) : 0
        let peak = Self.dbfs(peak: w.peak)
        let level = Self.dbfs(sumsq: w.sumsq, count: w.samples)
        let filled = Double(w.filled) / rate
        let converter = converterStats()
        let device = tap?.outputName ?? "no tap", format = tapFormat
        let measured = measuredRate.map { String(format: ", measured %.0f Hz", $0) } ?? ""
        Log.systemAudio.notice("system audio: last \(span, format: .fixed(precision: 0), privacy: .public) s — \(seconds, format: .fixed(precision: 1), privacy: .public) s audio in \(w.callbacks, privacy: .public) callbacks, \(silent, format: .fixed(precision: 0), privacy: .public)% digital silence, peak \(peak, format: .fixed(precision: 0), privacy: .public) dBFS, level \(level, format: .fixed(precision: 0), privacy: .public) dBFS, \(filled, format: .fixed(precision: 1), privacy: .public) s filled; converter errors \(converter.errors, privacy: .public), rebuilds \(converter.rebuilds, privacy: .public); restarts \(restartCount, privacy: .public); \(device, privacy: .public), \(format, privacy: .public)\(measured, privacy: .public)")
    }

    private func converterStats() -> PCMConverter.Stats {
        var s = closedConverters
        if let current = tap?.converter?.stats {
            s.errors += current.errors
            s.rebuilds += current.rebuilds
            s.lastError = current.lastError ?? s.lastError
        }
        return s
    }

    private func statsLocked() -> Stats {
        let converter = converterStats()
        let rate = Double(Wire.sampleRate)
        let (readAt, measured) = (sampleRate, measuredRate)
        return lock.withLock {
            Stats(seconds: Double(totals.samples) / rate, silentSeconds: Double(totals.silent) / rate,
                  filledSeconds: Double(totals.filled) / rate, converterErrors: converter.errors,
                  converterRebuilds: converter.rebuilds, restarts: restarts, sampleRate: readAt,
                  measuredRate: measured)
        }
    }

    // MARK: - The tap

    /// Builds a tap, its aggregate device, a converter and the IO proc, and starts them. Control queue.
    private func open() throws -> Tap {
        let gen = lock.withLock { () -> Int in
            generation += 1
            let now = Self.now
            health = Health(openedAt: now, lastCallback: now, lastSamples: now, callbacks: 0,
                            silentSince: health.silentSince)
            meter = RateMeter()
            return generation
        }
        var built = Tap()
        do {
            let ownProcess = CoreAudioProperty.processObject(pid: getpid())
            let description = CATapDescription(stereoGlobalTapButExcludeProcesses: ownProcess.map { [$0] } ?? [])
            description.name = "memoir"
            description.isPrivate = true
            description.muteBehavior = .unmuted  // keep playing to the speakers
            try check(AudioHardwareCreateProcessTap(description, &built.tapID), "create the process tap")

            var asbd = try CoreAudioProperty.get(built.tapID, kAudioTapPropertyFormat, AudioStreamBasicDescription())
            built.tapRate = asbd.mSampleRate
            built.channels = asbd.mChannelsPerFrame

            built.outputID = try CoreAudioProperty.get(AudioObjectID(kAudioObjectSystemObject),
                                                       kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID())
            let outputUID = try CoreAudioProperty.string(built.outputID, kAudioDevicePropertyDeviceUID)
            built.outputName = (try? CoreAudioProperty.string(built.outputID, kAudioObjectPropertyName)) ?? outputUID
            built.outputRate = Self.nominalRate(built.outputID) ?? 0

            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "memoir-tap",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: true,  // required for TapAutoStart
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                                  kAudioSubTapUIDKey: description.uuid.uuidString]],
            ]
            try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &built.aggregateID),
                      "create the aggregate device")

            // The buffers have the aggregate device's rate, not the tap's (see the type's comment).
            built.aggregateRate = Self.nominalRate(built.aggregateID) ?? 0
            let override = rateOverride.flatMap {
                $0.outputID == built.outputID && $0.aggregateRate == built.aggregateRate ? $0.rate : nil
            }
            built.sampleRate = override ?? RateCheck.bufferRate(tap: built.tapRate, aggregate: built.aggregateRate,
                                                                output: built.outputRate)
            asbd.mSampleRate = built.sampleRate
            guard let format = AVAudioFormat(streamDescription: &asbd) else {
                throw MemoirError.converter("tap format \(asbd)")
            }

            let converter = try PCMConverter(inputFormat: format)
            built.converter = converter
            guard let continuation else { throw MemoirError.disconnected }
            try check(AudioDeviceCreateIOProcIDWithBlock(&built.procID, built.aggregateID, ioQueue) {
                [weak self] _, input, inputTime, _, _ in
                self?.received(input, at: inputTime, generation: gen, format: format, converter: converter,
                               to: continuation)
            }, "create the IO proc")
            try check(AudioDeviceStart(built.aggregateID, built.procID), "start the aggregate device")
        } catch {
            close(built)
            throw error
        }
        outputDeviceName = built.outputName
        sampleRate = built.sampleRate
        tapFormat = "\(Int(built.sampleRate)) Hz, \(built.channels) ch"
            + (built.tapRate != built.sampleRate ? " (the tap says \(Int(built.tapRate)) Hz)" : "")
        return built
    }

    private func close(_ tap: Tap) {
        if let procID = tap.procID {
            AudioDeviceStop(tap.aggregateID, procID)
            AudioDeviceDestroyIOProcID(tap.aggregateID, procID)
        }
        if tap.aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(tap.aggregateID) }
        if tap.tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap.tapID) }
        if let s = tap.converter?.stats {
            closedConverters.errors += s.errors
            closedConverters.rebuilds += s.rebuilds
            closedConverters.lastError = s.lastError ?? closedConverters.lastError
        }
    }

    /// The IO proc, on the audio queue.
    private func received(_ input: UnsafePointer<AudioBufferList>, at inputTime: UnsafePointer<AudioTimeStamp>,
                          generation gen: Int, format: AVAudioFormat, converter: PCMConverter,
                          to continuation: AsyncStream<[Int16]>.Continuation) {
        let samples: [Int16]
        var frames = 0
        if let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) {
            frames = Int(buffer.frameLength)
            samples = converter.convert(buffer)
        } else {
            samples = []
        }
        let now = Self.now
        let stamp = inputTime.pointee
        let hostValid = stamp.mFlags.contains(.hostTimeValid)
        let host = HostTime.seconds(hostValid ? stamp.mHostTime : nil)
        var peak: Int32 = 0
        var sumsq = 0.0
        for sample in samples {
            let v = Int32(sample)
            peak = max(peak, abs(v))
            sumsq += Double(v * v)
        }
        var firstAfter: Double?
        let fill = lock.withLock { () -> Int? in
            guard gen == generation else { return nil }
            if health.callbacks == 0 { firstAfter = now - health.openedAt }
            health.lastCallback = now
            health.callbacks += 1
            window.callbacks += 1
            totals.callbacks += 1
            if hostValid { meter.add(frames: frames, at: host) }
            guard !samples.isEmpty else { return nil }
            health.lastSamples = now
            if peak == 0 {
                if health.silentSince == nil { health.silentSince = now }
            } else {
                health.silentSince = nil
            }
            let fill = filler.silenceBefore(chunkAt: host, samples: samples.count)
            for i in [0, 1] {
                var t = i == 0 ? totals : window
                t.samples += samples.count
                if peak == 0 { t.silent += samples.count }
                t.filled += fill
                t.peak = max(t.peak, peak)
                t.sumsq += sumsq
                if i == 0 { totals = t } else { window = t }
            }
            return fill
        }
        if let firstAfter {
            Log.systemAudio.notice("system audio: first callback from the tap \(firstAfter, format: .fixed(precision: 2), privacy: .public) s after it opened")
        }
        guard let fill else { return }
        if fill > 0 { continuation.yield([Int16](repeating: 0, count: fill)) }
        observe?(samples, host)
        continuation.yield(samples)
    }

    private func check(_ status: OSStatus, _ what: String) throws {
        if status != noErr { throw MemoirError.coreAudio(what: what, status: status) }
    }

    /// Runs `body` on the control queue — inline if already there (e.g. `deinit` from a timer tick).
    private func onControl<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: controlKey) == true { return try body() }
        return try control.sync(execute: body)
    }

    static var now: Double { ProcessInfo.processInfo.systemUptime }

    static func dbfs(peak: Int32) -> Double {
        peak > 0 ? 20 * log10(Double(peak) / 32768) : -120
    }

    static func dbfs(sumsq: Double, count: Int) -> Double {
        guard count > 0, sumsq > 0 else { return -120 }
        return max(-120, 10 * log10(sumsq / Double(count) / (32768 * 32768)))
    }
}

/// Keeps a stream on the host clock: when a chunk starts later than the previous one ended (a restart,
/// a stall), says how much silence to put in first, so the source stays in step with the others.
struct GapFiller {
    /// Smaller holes are left alone (clock jitter).
    var minGap = 0.25
    /// Larger ones are taken for a bad timestamp and ignored.
    var maxGap = 900.0
    private(set) var expectedNext: Double?

    /// Samples of silence to insert before a chunk of `samples` samples whose first one is at `time` (host s).
    mutating func silenceBefore(chunkAt time: Double, samples: Int) -> Int {
        let rate = Double(Wire.sampleRate)
        defer { expectedNext = time + Double(samples) / rate }
        guard let expected = expectedNext else { return 0 }
        let gap = time - expected
        guard gap >= minGap, gap <= maxGap else { return 0 }
        return Int((gap * rate).rounded())
    }
}

/// How many frames per second the tap really delivers, from the IO proc's host times: the frames of
/// every chunk but the last, over the host time from the first chunk to the last. A stall or a clock
/// jump starts the measurement again (a hole isn't a slower rate).
struct RateMeter {
    /// A chunk this much later than the one before (or earlier than it) starts a new measurement.
    var maxStep = 0.5
    private var start: Double?
    private var last = 0.0
    private var frames = 0  // up to, not including, the last chunk
    private var lastFrames = 0

    mutating func add(frames n: Int, at time: Double) {
        if start != nil, time > last, time - last <= maxStep {
            frames += lastFrames
        } else {
            start = time
            frames = 0
        }
        last = time
        lastFrames = n
    }

    /// Frames per second, once the current run of callbacks covers `span` seconds.
    func rate(over span: Double) -> Double? {
        guard let start, last - start >= span else { return nil }
        return Double(frames) / (last - start)
    }
}

/// Which rate the tap's buffers have, and whether a measured rate says otherwise.
enum RateCheck {
    /// Measured this far (relative) from the rate the buffers are read at → they're read wrong. The
    /// errors seen are 8 % (44.1 kHz read as 48) and 50 % (24 kHz read as 48); clock drift is < 0.1 %.
    static let tolerance = 0.03
    static let standardRates: [Double] = [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000,
                                          88200, 96000, 176400, 192000]

    /// The rate to read the tap's buffers at: the aggregate device's (it runs on the output device's
    /// clock), else the output device's, else what the tap says.
    static func bufferRate(tap: Double, aggregate: Double, output: Double) -> Double {
        if aggregate > 0 { return aggregate }
        if output > 0 { return output }
        return tap
    }

    /// The rate the buffers really have if `measured` is clearly not `readAt` — the nearest standard
    /// rate (within 2 %), else the measured one to 10 Hz — or nil if `readAt` is right.
    static func actualRate(measured: Double, readAt: Double) -> Double? {
        guard measured > 0, readAt > 0, abs(measured / readAt - 1) > tolerance else { return nil }
        if let standard = standardRates.min(by: { abs($0 - measured) < abs($1 - measured) }),
           abs(standard / measured - 1) <= 0.02 {
            return standard
        }
        return (measured / 10).rounded() * 10
    }
}

/// Decides when the system-audio tap has to be built again. Pure logic: the capture feeds it one
/// observation a second.
struct TapWatchdog {
    struct Observation {
        var now: Double
        /// When the IO proc last ran (or the tap was opened).
        var lastCallback: Double
        /// When the converter last gave audio (or the tap was opened).
        var lastSamples: Double
        /// IO proc calls since the tap was opened.
        var callbacks: Int
        /// Since when every chunk has been exact zeros; nil if the last one had sound.
        var silentSince: Double?
        /// Another app playing audio (its name), nil if none — only looked up while silent.
        var othersPlaying: String?
        /// The output device changed or went away, or the tap's format or the output's rate changed.
        var deviceProblem: String?
        /// Converter rebuilds since the tap was opened.
        var converterRebuilds: Int
    }

    /// No callbacks (or no audio from them) for this long → restart. Doubles while restarts don't help.
    var stallLimit = 3.0
    var maxStallLimit = 60.0
    /// A tap that hasn't called back even once gets at least this long.
    var startupGrace = 10.0
    /// Exact zeros for this long while another app plays → restart. Doubles while it stays silent:
    /// a muted call can play pure silence, and a restart that changes nothing shouldn't repeat often.
    var silenceLimit = 20.0
    var maxSilenceLimit = 320.0
    /// This many converter rebuilds on one tap → restart (the tap's buffers may not match its format).
    var converterLimit = 3

    private var stall: Double?
    private var silence: Double?
    private var lastSilenceRestart: Double?

    mutating func check(_ o: Observation) -> String? {
        if o.callbacks > 0, o.now - o.lastSamples < stallLimit { stall = nil }
        if o.silentSince == nil {
            silence = nil
            lastSilenceRestart = nil
        }
        if let problem = o.deviceProblem { return problem }
        let backoff = stall ?? stallLimit
        // A new tap can take a few seconds to deliver its first buffer (seen at a CLI start).
        let stallAfter = o.callbacks == 0 ? max(backoff, startupGrace) : backoff
        if o.now - o.lastCallback >= stallAfter {
            stall = min(2 * backoff, maxStallLimit)
            return String(format: "no callbacks from the tap for %.0f s", o.now - o.lastCallback)
        }
        if o.now - o.lastSamples >= stallAfter {
            stall = min(2 * backoff, maxStallLimit)
            return String(format: "the tap calls back but the converter gave no audio for %.0f s", o.now - o.lastSamples)
        }
        if o.converterRebuilds >= converterLimit {
            return "the converter had to be rebuilt \(o.converterRebuilds) times"
        }
        if let since = o.silentSince, let player = o.othersPlaying {
            let limit = silence ?? silenceLimit
            let from = max(since, lastSilenceRestart ?? since)
            if o.now - from >= limit {
                silence = min(2 * limit, maxSilenceLimit)
                lastSilenceRestart = o.now
                return String(format: "only digital silence for %.0f s while %@ is playing", o.now - since, player)
            }
        }
        return nil
    }
}

enum CoreAudioProperty {
    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func get<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                        _ initial: T) throws -> T {
        var address = address(selector)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        guard status == noErr else { throw MemoirError.coreAudio(what: "read property \(selector)", status: status) }
        return value
    }

    /// CFString properties come back retained (+1).
    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        guard status == noErr, let value else { throw MemoirError.coreAudio(what: "read property \(selector)", status: status) }
        return value.takeRetainedValue() as String
    }

    static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var address = address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown),
                                  count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    /// The Core Audio process object for a PID, or nil if that process isn't known to Core Audio.
    static func processObject(pid: pid_t) -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    /// Another process playing audio right now (its bundle ID, or its PID), or nil if none.
    static func playingProcess() -> String? {
        let me = getpid()
        for process in objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            guard (try? get(process, kAudioProcessPropertyIsRunningOutput, UInt32(0))) == 1 else { continue }
            let pid = (try? get(process, kAudioProcessPropertyPID, pid_t(0))) ?? 0
            if pid == me { continue }
            if let id = try? string(process, kAudioProcessPropertyBundleID), !id.isEmpty { return id }
            return "pid \(pid)"
        }
        return nil
    }
}
