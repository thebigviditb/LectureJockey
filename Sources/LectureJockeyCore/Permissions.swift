import Foundation

/// Asking again for a macOS permission that turned out not to be granted. Setup asks for
/// every permission once and assumes the answer was Allow; macOS never shows a prompt twice
/// on its own, so when LectureJockey later finds one missing it clears its own earlier
/// answer with Apple's `tccutil reset`, and the next use brings the prompt back.
public enum Permissions {
    /// TCC service names: "AppleEvents" (controlling Chrome or QuickTime), "AudioCapture"
    /// (System Audio Recording), "SpeechRecognition".
    public static let appleEvents = "AppleEvents"
    public static let audioCapture = "AudioCapture"
    /// Only LectureJockey's own answers are ever cleared.
    public static let appID = "io.github.thebigviditb.lecturejockey"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastAsked: [String: Date] = [:]

    /// Clears LectureJockey's own answer for `service` so macOS asks again. At most once per
    /// service every 10 minutes, so a declined prompt is not shown over and over. Only acts
    /// inside the installed LectureJockey app, never for another program. Returns whether it cleared one.
    @discardableResult
    public static func reask(_ service: String) -> Bool {
        guard Bundle.main.bundleIdentifier == appID else { return false }
        let bundle = appID
        let due = lock.withLock { () -> Bool in
            if let last = lastAsked[service], Date().timeIntervalSince(last) < 600 { return false }
            lastAsked[service] = Date()
            return true
        }
        guard due else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        p.arguments = ["reset", service, bundle]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// AppleScript's "not authorized to send Apple events" (-1743).
    public static func isAppleEventsDenial(_ message: String) -> Bool {
        message.contains("-1743") || message.localizedCaseInsensitiveContains("not authorized to send apple events")
    }
}
