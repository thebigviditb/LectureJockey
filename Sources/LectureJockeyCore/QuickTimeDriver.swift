import Foundation

/// Controls QuickTime Player's front document through AppleScript: position, speed,
/// play and pause, and its volume for the dictation dip. QuickTime does not report to
/// macOS Now Playing, so this asks QuickTime directly.
///
/// QuickTime has no paused speed: setting a rate starts playback and `play` resumes at
/// 1x. So the speed asked for while paused is remembered and applied on the next play.
public final class QuickTimeDriver: PlayerDriver, @unchecked Sendable {
    public static let bundleID = "com.apple.QuickTimePlayerX"
    public var name: String { "quicktime" }

    private let lock = NSLock()
    private var wantedRate: Double = 1

    public init() {}

    public func supports(_ command: Command) -> Bool { true }

    /// The front document's file and state, or nil when QuickTime has nothing open.
    public struct Document: Sendable, Equatable {
        public let path: String
        public let state: ChromeDriver.VideoState
    }

    public func document() throws -> Document? {
        guard Self.isRunning else { return nil }
        let out = try AppleScript.run("""
            tell application id "\(Self.bundleID)"
                if (count of documents) = 0 then return ""
                set d to front document
                set p to ""
                try
                    set p to POSIX path of (file of d as alias)
                end try
                return p & (character id 9) & ((playing of d) as text) & (character id 9) & ((rate of d) as text) & (character id 9) & ((current time of d) as text) & (character id 9) & ((duration of d) as text)
            end tell
            """)
        return Self.parse(out, wantedRate: lock.withLock { wantedRate })
    }

    static func parse(_ out: String, wantedRate: Double) -> Document? {
        let f = out.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard f.count == 5, let rate = Double(f[2]), let time = Double(f[3]), let duration = Double(f[4]) else { return nil }
        let playing = f[1] == "true"
        return Document(path: f[0], state: .init(playing: playing, rate: playing && rate > 0 ? rate : wantedRate,
                                                 time: time, duration: duration, activeElement: ""))
    }

    public func state() throws -> ChromeDriver.VideoState? { try document()?.state }

    @discardableResult
    public func apply(_ command: Command) throws -> ChromeDriver.VideoState? {
        guard let doc = try document() else { return nil }
        let s = doc.state
        let end = s.duration > 0 ? s.duration : .infinity
        func seek(_ t: Double) throws {
            try tell("set current time of d to \(Self.number(max(0, min(end, t))))")
        }
        switch command {
        case .seek(let by): try seek(s.time + by)
        case .seekTo(let t): try seek(t)
        case .seekToFraction(let f): try seek(s.duration * f)
        case .setRate(let r): try setRate(min(4, max(0.25, r)), playing: s.playing)
        case .changeRate(let d): try setRate(min(4, max(0.25, ((s.rate + d) * 100).rounded() / 100)), playing: s.playing)
        case .pause: try tell("pause d")
        case .play: try tell("set rate of d to \(Self.number(lock.withLock { wantedRate }))")
        case .returnToPrevious: throw DriverError.unresolved(command)
        }
        return try state()
    }

    private func setRate(_ r: Double, playing: Bool) throws {
        lock.withLock { wantedRate = r }
        // Setting a rate on a paused document would start it; keep it paused.
        if playing { try tell("set rate of d to \(Self.number(r))") }
    }

    // MARK: - Volume, for the dictation dip

    /// Lowers the playing document to `level` if louder; returns the previous volume, or nil.
    public func duck(to level: Double) throws -> Double? {
        let out = try AppleScript.run("""
            tell application id "\(Self.bundleID)"
                if (count of documents) = 0 then return ""
                set d to front document
                if not (playing of d) then return ""
                set v to audio volume of d
                if v <= \(Self.number(level)) then return ""
                set audio volume of d to \(Self.number(level))
                return (v as text)
            end tell
            """)
        return Double(out)
    }

    /// Puts the volume back, unless it was changed meanwhile.
    public func restore(previous: Double, level: Double) throws {
        try tell("if (audio volume of d) - \(Self.number(level)) < 0.005 and (audio volume of d) - \(Self.number(level)) > -0.005 then set audio volume of d to \(Self.number(previous))")
    }

    // MARK: - Helpers

    private func tell(_ statement: String) throws {
        _ = try AppleScript.run("""
            tell application id "\(Self.bundleID)"
                if (count of documents) = 0 then return ""
                set d to front document
                \(statement)
            end tell
            """)
    }

    /// AppleScript reads "." decimals regardless of the Mac's language.
    static func number(_ v: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), v)
    }

    /// Asking a closed QuickTime would launch it, so check first.
    public static var isRunning: Bool {
        (try? AppleScript.run("application id \"\(bundleID)\" is running")) == "true"
    }
}
