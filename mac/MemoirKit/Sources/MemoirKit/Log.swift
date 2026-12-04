import os

/// memoir's unified-log channels. Read them with
/// `log show --last 2h --info --predicate 'subsystem == "io.github.the-dsvolk.memoir"'`
/// (or `log stream …` live). Numbers and reasons are logged as public so they survive redaction.
enum Log {
    static let subsystem = "io.github.the-dsvolk.memoir"
    /// System audio (Them): the tap's health every 30 s, restarts and why.
    static let systemAudio = Logger(subsystem: subsystem, category: "system-audio")
    /// Microphone (Me): a health line every 30 s, restarts and why.
    static let mic = Logger(subsystem: subsystem, category: "mic")
    /// Sample-rate conversion: errors and rebuilds.
    static let converter = Logger(subsystem: subsystem, category: "converter")
}
