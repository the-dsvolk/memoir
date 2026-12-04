import AudioToolbox
import AVFoundation
import CoreAudio

/// A microphone as a stream of 16 kHz mono Int16 chunks — the one chosen in Settings (`mic` in the
/// config), else the system default input (DESIGN.md §4.2).
///
/// Taps the input node in its hardware format and converts afterwards — the input node does no
/// format conversion, so asking `installTap` for 16 kHz directly crashes (DESIGN.md §4.2).
///
/// **Always bound to one device.** Left alone, `AVAudioEngine`'s input node runs on a private aggregate
/// of the default input *and* the default output, so a change of output alone — putting on AirPods while
/// the Yeti stays the mic — rebuilds that aggregate at another rate, and the engine stops itself. On
/// 2026-12-04 that cost the whole call's Me after 2½ minutes, with the Yeti still connected and still the
/// default input. So the input node is bound to the mic itself (the chosen one, else the current default
/// input), and following the default input is done here.
///
/// It looks after itself, like the system-audio tap: the engine (input node, tap, converter) is built
/// again when it stops itself and posts `AVAudioEngineConfigurationChange`, when the tap stops calling
/// back or the converter gives nothing (`TapWatchdog`), when the mic goes away or changes sample rate,
/// when the default input changes (if it follows the default), or when the chosen mic comes back. A
/// fresh engine every time — each restart is a clean start on the device. Holes are filled with
/// silence by the host clock, so Me stays in step with Them. Restarts and a health line every 30 s go to
/// the unified log (`Log.mic`), and `stats` ends up in `meeting.json` `mic`.
public final class MicCapture: @unchecked Sendable {
    public typealias Restart = SystemAudioCapture.Restart

    public struct Stats: Sendable {
        /// Audio that came from the mic.
        public var seconds: Double
        /// Silence put in for holes (restarts, stalls).
        public var filledSeconds: Double
        public var restarts: [Restart]
    }

    /// Seconds between health lines in the log.
    var statsInterval: Double = 30
    /// Wait before trying again when a restart couldn't open the mic.
    var reopenDelay: Double = 2
    /// After `AVAudioEngineConfigurationChange`, wait this long for Core Audio to settle — a headset
    /// connecting changes several things within a second — then restart once.
    var settleDelay: Double = 0.3

    /// Runs on each chunk, with the host time (s) of its first sample, before it's yielded — the echo gate.
    private let process: (@Sendable ([Int16], Double) -> [Int16])?
    /// The mic chosen in Settings: a device UID or name; nil or "" for the system default.
    private let device: String?
    /// Sees the raw audio, before `process` — for noticing a mic that sends nothing.
    private let silence: SilenceWatch?

    private let control = DispatchQueue(label: "memoir.mic.control", qos: .userInitiated)
    private let controlKey = DispatchSpecificKey<Bool>()

    /// What one engine is bound to.
    private struct Bound {
        var device: AudioInputDevice
        var format: String
        /// The device's nominal rate when it was opened (nil if unreadable): a change → rebuild.
        var rate: Double?
        /// The defaults when it was opened, to say what changed when the engine stops itself.
        var defaultInput: String
        var defaultOutput: String
    }

    // Control queue only.
    private var engine: AVAudioEngine?
    private var converter: PCMConverter?
    private var observer: NSObjectProtocol?
    private var bound: Bound?
    private var timer: DispatchSourceTimer?
    private var continuation: AsyncStream<[Int16]>.Continuation?
    private var watchdog = TapWatchdog()
    private var startedAt = 0.0
    private var lastStatsLog = 0.0
    private var nextReopen: Double?
    private var failedReopens = 0
    private var changePending = false
    private var stopped = false

    // Shared with the tap and other threads: under `lock`.
    private let lock = NSLock()
    private var generation = 0  // callbacks from an older tap are ignored
    private var health = Health()
    private var filler = GapFiller()
    private var totals = Totals()
    private var window = Totals()
    private var restarts: [Restart] = []
    private var current: (name: String, missing: String?) = ("default input", nil)

    private struct Health {
        var openedAt = 0.0
        var lastCallback = 0.0
        var lastSamples = 0.0
        var callbacks = 0  // since the engine was opened
    }

    private struct Totals {
        var samples = 0
        var filled = 0
        var callbacks = 0
    }

    /// The device in use, once started (it can change: a restart follows the default input).
    public var deviceName: String { lock.withLock { current.name } }
    /// Set when the chosen mic isn't connected and the system default is used instead.
    public var missingDevice: String? { lock.withLock { current.missing } }

    public init(device: String? = nil, silence: SilenceWatch? = nil,
                process: (@Sendable ([Int16], Double) -> [Int16])? = nil) {
        self.device = device
        self.silence = silence
        self.process = process
        control.setSpecific(key: controlKey, value: true)
    }

    deinit { stop() }

    /// Asks for microphone access. For a command-line tool macOS asks on behalf of the terminal app.
    public static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }

    public func start() throws -> AsyncStream<[Int16]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [Int16].self, bufferingPolicy: .unbounded)
        try onControl {
            self.continuation = continuation
            startedAt = Self.now
            lastStatsLog = startedAt
            do {
                try open(continuation)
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
        let name = deviceName, format = onControl { bound?.format ?? "?" }
        Log.mic.notice("mic: started on \(name, privacy: .public) (\(format, privacy: .public))")
        return stream
    }

    public func stop() {
        onControl {
            guard !stopped else { return }
            stopped = true
            timer?.cancel()
            timer = nil
            logStats(now: Self.now)
            close()
            let s = stats
            Log.mic.notice("mic: stopped — \(s.seconds, format: .fixed(precision: 1), privacy: .public) s of audio, \(s.filledSeconds, format: .fixed(precision: 1), privacy: .public) s filled, \(s.restarts.count, privacy: .public) restarts")
            continuation?.finish()
            continuation = nil
        }
    }

    /// What happened to the capture so far — for `meeting.json`.
    public var stats: Stats { lock.withLock { statsLocked() } }

    // MARK: - Engine

    private func open(_ continuation: AsyncStream<[Int16]>.Continuation) throws {
        var chosen: AudioInputDevice?
        var missing: String?
        if let device, !device.isEmpty {
            chosen = AudioDevices.find(device)
            if chosen == nil { missing = device }
        }
        guard let target = chosen ?? AudioDevices.defaultInput() else { throw MemoirError.noInputDevice }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        guard let unit = input.audioUnit else { throw MemoirError.noInputDevice }
        var id = target.id
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else {
            throw MemoirError.coreAudio(what: "select the microphone \(target.name)", status: status)
        }
        // The device's own format: after switching devices the node's output format still describes the
        // default input, and a tap in that format gets no audio (seen with a C920: 2 ch at 16 kHz).
        let hardware = input.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate,
                                         channels: hardware.channelCount)
        else { throw MemoirError.noInputDevice }
        let converter = try PCMConverter(inputFormat: format)
        let now = Self.now
        let gen = lock.withLock { () -> Int in
            generation += 1
            health = Health(openedAt: now, lastCallback: now, lastSamples: now)
            return generation
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, when in
            self?.received(buffer, at: when, generation: gen, converter: converter, to: continuation)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        // Only after start: a change while starting is the watchdog's (the tap then never calls back).
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                          queue: nil) { [weak self] _ in self?.configurationChanged() }
        self.engine = engine
        self.converter = converter
        bound = Bound(device: target, format: "\(Int(hardware.sampleRate)) Hz \(hardware.channelCount) ch",
                      rate: SystemAudioCapture.nominalRate(target.id),
                      defaultInput: Self.defaultName(kAudioHardwarePropertyDefaultInputDevice),
                      defaultOutput: Self.defaultName(kAudioHardwarePropertyDefaultOutputDevice))
        lock.withLock { current = (target.name, missing) }
    }

    private func close() {
        lock.withLock { generation += 1 }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        converter = nil
        bound = nil
    }

    private func received(_ buffer: AVAudioPCMBuffer, at when: AVAudioTime, generation gen: Int,
                          converter: PCMConverter, to continuation: AsyncStream<[Int16]>.Continuation) {
        var samples = converter.convert(buffer)
        let now = Self.now
        let host = HostTime.seconds(when.isHostTimeValid ? when.hostTime : nil)
        let fill = lock.withLock { () -> Int? in
            guard gen == generation else { return nil }
            health.lastCallback = now
            health.callbacks += 1
            totals.callbacks += 1
            window.callbacks += 1
            guard !samples.isEmpty else { return nil }
            health.lastSamples = now
            let fill = filler.silenceBefore(chunkAt: host, samples: samples.count)
            for i in [0, 1] {
                var t = i == 0 ? totals : window
                t.samples += samples.count
                t.filled += fill
                if i == 0 { totals = t } else { window = t }
            }
            return fill
        }
        guard let fill else { return }
        if fill > 0 { continuation.yield([Int16](repeating: 0, count: fill)) }
        silence?.observe(samples)
        if let process { samples = process(samples, host) }
        continuation.yield(samples)
    }

    // MARK: - Watchdog

    /// The engine says its configuration changed — usually it has stopped itself (its device changed rate
    /// or channels, or went away). Restart only if it really stopped: a new engine on a device another
    /// engine just let go of gets this ~0.1 s after starting while it runs on, and restarting for that
    /// restarts forever (seen live, every 0.56 s). A change that leaves the engine running with no audio is
    /// the watchdog's; one that changes the mic's rate, `deviceProblem`'s.
    private func configurationChanged() {
        let gen = lock.withLock { generation }
        control.async { [weak self] in
            guard let self, !stopped, !changePending else { return }
            changePending = true
            control.asyncAfter(deadline: .now() + settleDelay) { [weak self] in
                guard let self else { return }
                changePending = false
                // Stopped, or already restarted (the watchdog, or a late notification from an old engine).
                guard !stopped, lock.withLock({ generation }) == gen else { return }
                let now = Self.now
                let flowing = lock.withLock { health.callbacks > 0 && now - health.lastCallback < 1 }
                if engine?.isRunning == true, flowing {
                    Log.mic.notice("mic: audio configuration change, but the engine is still running — left alone")
                    return
                }
                let defaults = (input: Self.defaultName(kAudioHardwarePropertyDefaultInputDevice),
                                output: Self.defaultName(kAudioHardwarePropertyDefaultOutputDevice))
                let reason = Self.describeChange(input: (bound?.defaultInput ?? "?", defaults.input),
                                                 output: (bound?.defaultOutput ?? "?", defaults.output))
                restart(because: reason, now: now)
            }
        }
    }

    private func tick() {
        guard !stopped else { return }
        let now = Self.now
        if engine != nil {
            let h = lock.withLock { health }
            let observation = TapWatchdog.Observation(
                now: now, lastCallback: h.lastCallback, lastSamples: h.lastSamples, callbacks: h.callbacks,
                silentSince: nil, othersPlaying: nil, deviceProblem: deviceProblem(),
                converterRebuilds: converter?.stats.rebuilds ?? 0)
            if let reason = watchdog.check(observation) { restart(because: reason, now: now) }
        } else if let due = nextReopen, now >= due {
            restart(because: "the last restart couldn't open the microphone", now: now, reopening: true)
        }
        if now - lastStatsLog >= statsInterval { logStats(now: now) }
    }

    /// Why the mic should be opened again on another (or the same) device, if it should.
    private func deviceProblem() -> String? {
        guard let bound else { return nil }
        let alive = (try? CoreAudioProperty.get(bound.device.id, kAudioDevicePropertyDeviceIsAlive, UInt32(0))) == 1
        let chosen = device.flatMap { $0.isEmpty ? nil : $0 }
        let missing = lock.withLock { current.missing }
        let rate = bound.rate.flatMap { opened in SystemAudioCapture.nominalRate(bound.device.id).map { (opened, $0) } }
        return Self.deviceProblem(bound: bound.device, alive: alive, rate: rate,
                                  followsDefault: chosen == nil || missing != nil,
                                  defaultInput: AudioDevices.defaultInput(),
                                  chosenBack: missing.flatMap { AudioDevices.find($0) })
    }

    /// Pure logic for `deviceProblem()`: the device the engine is bound to, whether it's still there, its
    /// nominal rate when opened and now (nil if unreadable), whether the capture follows the default input
    /// (no mic chosen, or the chosen one is missing), the default input now, and the chosen mic if it's
    /// missing but connected again.
    static func deviceProblem(bound: AudioInputDevice, alive: Bool, rate: (opened: Double, now: Double)? = nil,
                              followsDefault: Bool, defaultInput: AudioInputDevice?,
                              chosenBack: AudioInputDevice?) -> String? {
        if !alive { return "\(bound.name) went away" }
        if let rate, rate.now != rate.opened {
            return "\(bound.name)'s sample rate changed from \(Int(rate.opened)) to \(Int(rate.now)) Hz"
        }
        if let back = chosenBack { return "\(back.name) is connected again" }
        if followsDefault, let now = defaultInput, now.id != bound.id {
            return "the default input changed from \(bound.name) to \(now.name)"
        }
        return nil
    }

    /// The reason for a restart after `AVAudioEngineConfigurationChange`, with the defaults that changed.
    static func describeChange(input: (from: String, to: String), output: (from: String, to: String)) -> String {
        var changed: [String] = []
        if input.from != input.to { changed.append("default input \(input.from) → \(input.to)") }
        if output.from != output.to { changed.append("default output \(output.from) → \(output.to)") }
        let what = changed.isEmpty ? "" : " (\(changed.joined(separator: ", ")))"
        return "the engine stopped on an audio configuration change\(what)"
    }

    private func restart(because reason: String, now: Double, reopening: Bool = false) {
        guard let continuation else { return }
        close()
        do {
            try open(continuation)
            nextReopen = nil
            let note = reopening ? " (after \(failedReopens) failed attempts)" : ""
            failedReopens = 0
            let name = deviceName, format = bound?.format ?? "?"
            let n = lock.withLock { () -> Int in
                restarts.append(Restart(t: now - startedAt, reason: reason + note + " — now on \(name)", ok: true))
                return restarts.count
            }
            Log.mic.error("mic: restarted (#\(n, privacy: .public)): \(reason, privacy: .public)\(note, privacy: .public) — now on \(name, privacy: .public), \(format, privacy: .public)")
        } catch {
            nextReopen = now + reopenDelay
            failedReopens += 1
            if !reopening {
                lock.withLock { restarts.append(Restart(t: now - startedAt, reason: reason, ok: false)) }
            }
            if failedReopens == 1 || failedReopens % 30 == 0 {
                Log.mic.error("mic: couldn't restart (\(reason, privacy: .public)): \(String(describing: error), privacy: .public) — trying again every \(self.reopenDelay, privacy: .public) s")
            }
        }
    }

    private func logStats(now: Double) {
        let span = now - lastStatsLog
        lastStatsLog = now
        let (w, restartCount, name) = lock.withLock { () -> (Totals, Int, String) in
            defer { window = Totals() }
            return (window, restarts.count, current.name)
        }
        let rate = Double(Wire.sampleRate)
        let format = bound?.format ?? "closed"
        Log.mic.notice("mic: last \(span, format: .fixed(precision: 0), privacy: .public) s — \(Double(w.samples) / rate, format: .fixed(precision: 1), privacy: .public) s audio in \(w.callbacks, privacy: .public) callbacks, \(Double(w.filled) / rate, format: .fixed(precision: 1), privacy: .public) s filled; restarts \(restartCount, privacy: .public); \(name, privacy: .public), \(format, privacy: .public)")
    }

    private func statsLocked() -> Stats {
        let rate = Double(Wire.sampleRate)
        return Stats(seconds: Double(totals.samples) / rate, filledSeconds: Double(totals.filled) / rate,
                     restarts: restarts)
    }

    private static func defaultName(_ selector: AudioObjectPropertySelector) -> String {
        guard let id = try? CoreAudioProperty.get(AudioObjectID(kAudioObjectSystemObject), selector, AudioDeviceID()),
              id != kAudioObjectUnknown else { return "none" }
        return (try? CoreAudioProperty.string(id, kAudioObjectPropertyName)) ?? "device \(id)"
    }

    /// Runs `body` on the control queue — inline if already there (e.g. `deinit` from a timer tick).
    private func onControl<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: controlKey) == true { return try body() }
        return try control.sync(execute: body)
    }

    static var now: Double { ProcessInfo.processInfo.systemUptime }
}

/// Capture timestamps on one clock: the host clock (mach_absolute_time), in seconds — what the mic's
/// `AVAudioTime` and the system tap's `AudioTimeStamp` both carry.
enum HostTime {
    static func seconds(_ hostTime: UInt64?) -> Double {
        AVAudioTime.seconds(forHostTime: hostTime ?? mach_absolute_time())
    }
}
