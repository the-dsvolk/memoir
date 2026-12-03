import AVFoundation
import Foundation
import Testing
@testable import MemoirKit

// The 2026-12-03 call lost Them after 30 minutes while Teams kept playing: the tap, the converter and
// the server each could have gone quiet. These cover the client side's self-healing.

// MARK: - GapFiller (holes from a restart or a stall become silence, so Them stays on the mic's clock)

@Test func gapFillerFillsHolesByHostTime() {
    var filler = GapFiller()
    let chunk = 1600  // 0.1 s
    #expect(filler.silenceBefore(chunkAt: 100.0, samples: chunk) == 0)  // first chunk: nothing to compare
    #expect(filler.silenceBefore(chunkAt: 100.1, samples: chunk) == 0)  // back to back
    #expect(filler.silenceBefore(chunkAt: 100.21, samples: chunk) == 0)  // 10 ms jitter is left alone
    #expect(filler.silenceBefore(chunkAt: 102.31, samples: chunk) == 32000)  // a 2 s restart → 2 s of silence
    #expect(filler.silenceBefore(chunkAt: 102.35, samples: chunk) == 0)  // overlap: nothing
    #expect(filler.silenceBefore(chunkAt: 5000, samples: chunk) == 0)  // an absurd jump is a bad timestamp
}

// MARK: - TapWatchdog (when to build the tap again)

private func healthy(at now: Double) -> TapWatchdog.Observation {
    .init(now: now, lastCallback: now - 0.01, lastSamples: now - 0.01, callbacks: 100, silentSince: nil,
          othersPlaying: nil, deviceProblem: nil, converterRebuilds: 0)
}

@Test func watchdogLeavesAHealthyTapAlone() {
    var dog = TapWatchdog()
    for t in 0 ..< 600 { #expect(dog.check(healthy(at: Double(t))) == nil) }
}

@Test func watchdogRestartsAStalledTapWithBackoff() {
    var dog = TapWatchdog()
    var o = healthy(at: 10)
    o.lastCallback = 8
    #expect(dog.check(o) == nil)  // 2 s: not yet
    o.now = 11
    #expect(dog.check(o)?.contains("no callbacks") == true)  // 3 s
    // Reopened at 11 and never called back: a new tap gets 10 s (startup), then the backoff (6, 12, 24 s…)
    // once it's longer than that.
    o = .init(now: 20, lastCallback: 11, lastSamples: 11, callbacks: 0, silentSince: nil, othersPlaying: nil,
              deviceProblem: nil, converterRebuilds: 0)
    #expect(dog.check(o) == nil)  // 9 s
    o.now = 21
    #expect(dog.check(o) != nil)  // 10 s
    o.lastCallback = 21; o.lastSamples = 21; o.now = 32
    #expect(dog.check(o) == nil)  // 11 s < 12 s
    o.now = 33
    #expect(dog.check(o) != nil)
    // Audio again: back to 3 s.
    #expect(dog.check(healthy(at: 40)) == nil)
    o = healthy(at: 50)
    o.lastCallback = 47
    #expect(dog.check(o) != nil)
}

@Test func watchdogRestartsWhenTheConverterGivesNothing() {
    var dog = TapWatchdog()
    var o = healthy(at: 100)
    o.lastSamples = 96  // callbacks keep coming, no audio out of them
    #expect(dog.check(o)?.contains("converter gave no audio") == true)
    o = healthy(at: 200)
    o.converterRebuilds = 3
    #expect(dog.check(o)?.contains("rebuilt 3 times") == true)
}

/// A tap that keeps calling back with exact zeros since `since`.
private func silent(at now: Double, since: Double, playing: String? = "com.microsoft.teams2") -> TapWatchdog.Observation {
    var o = healthy(at: now)
    o.silentSince = since
    o.othersPlaying = playing
    return o
}

@Test func watchdogRestartsOnDigitalSilenceOnlyWhileSomethingPlays() {
    var dog = TapWatchdog()
    #expect(dog.check(silent(at: 100, since: 50, playing: nil)) == nil)  // nothing playing: a quiet Mac is fine
    #expect(dog.check(silent(at: 100, since: 50))?.contains("com.microsoft.teams2") == true)
    // Still silent after the restart: next after 40 s more, then 80 s more.
    #expect(dog.check(silent(at: 139, since: 50)) == nil)
    #expect(dog.check(silent(at: 140, since: 50)) != nil)
    #expect(dog.check(silent(at: 219, since: 50)) == nil)
    #expect(dog.check(silent(at: 220, since: 50)) != nil)
    // Sound again resets it to 20 s.
    #expect(dog.check(healthy(at: 300)) == nil)
    #expect(dog.check(silent(at: 320, since: 301)) == nil)
    #expect(dog.check(silent(at: 321, since: 301)) != nil)
}

@Test func watchdogSilenceBackoffIsCapped() {
    var dog = TapWatchdog()
    var restarts: [Double] = []
    for t in stride(from: 1.0, through: 2000, by: 1) where dog.check(silent(at: t, since: 0)) != nil {
        restarts.append(t)
    }
    #expect(restarts == [20, 60, 140, 300, 620, 940, 1260, 1580, 1900])  // capped at 320 s apart
}

@Test func watchdogRestartsWhenTheDeviceChanges() {
    var dog = TapWatchdog()
    var o = healthy(at: 5)
    o.deviceProblem = "the default output changed from AirPods to MacBook Air Speakers"
    #expect(dog.check(o) == o.deviceProblem)
}

// MARK: - PCMConverter (still converts; counts nothing when nothing goes wrong)

@Test func converterResamplesAndStaysHealthy() throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    let converter = try PCMConverter(inputFormat: format)
    var out = 0
    for _ in 0 ..< 100 {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        buffer.frameLength = 480
        for ch in 0 ..< 2 {
            for i in 0 ..< 480 { buffer.floatChannelData![ch][i] = Float(sin(Double(i) / 10)) * 0.5 }
        }
        out += converter.convert(buffer).count
    }
    #expect(abs(out - 16000) < 200)  // 1 s at 48 kHz → about 1 s at 16 kHz
    #expect(converter.stats == PCMConverter.Stats())
}

// MARK: - meeting.json

@Test func storeRecordsSystemAudioHealth() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("memoir-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try MeetingStore(saveDir: dir, name: "Sync", sources: [.me, .them], client: "test")
    let stats = SystemAudioCapture.Stats(
        seconds: 3600.04, silentSeconds: 12.34, filledSeconds: 0.5, converterErrors: 1, converterRebuilds: 1,
        restarts: [.init(t: 1812.26, reason: "only digital silence for 20 s while com.microsoft.teams2 is playing", ok: true)])
    try store.setSystemAudio(device: "Dmitry’s AirPods Max", stats: stats)
    let data = try Data(contentsOf: store.folder.appendingPathComponent("meeting.json"))
    let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let system = try #require(json["system_audio"] as? [String: Any])
    #expect(system["device"] as? String == "Dmitry’s AirPods Max")
    #expect(system["audio_s"] as? Double == 3600)
    #expect(system["silent_s"] as? Double == 12.3)
    #expect(system["converter_errors"] as? Int == 1)
    let restarts = try #require(system["restarts"] as? [[String: Any]])
    #expect(restarts.first?["t"] as? Double == 1812.3)
    #expect(restarts.first?["ok"] as? Bool == true)
}
