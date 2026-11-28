import Foundation
import Testing
@testable import LectureJockeyCore

struct QuickTimeTests {
    @Test func readsTheFrontDocument() throws {
        let d = try #require(QuickTimeDriver.parse("/Users/x/Lecture 1.mp4\ttrue\t2.0\t10.5\t46.8", wantedRate: 1))
        #expect(d.path == "/Users/x/Lecture 1.mp4")
        #expect(d.state == .init(playing: true, rate: 2, time: 10.5, duration: 46.8, activeElement: ""))
    }

    @Test func aPausedDocumentReportsTheSpeedItWillResumeAt() throws {
        // QuickTime reports rate 0 when paused; the driver remembers the speed asked for.
        let d = try #require(QuickTimeDriver.parse("/a.mov\tfalse\t0.0\t3.0\t60", wantedRate: 1.5))
        #expect(d.state.rate == 1.5)
        #expect(!d.state.playing)
    }

    @Test func nothingOpenIsNil() {
        #expect(QuickTimeDriver.parse("", wantedRate: 1) == nil)
        #expect(QuickTimeDriver.parse("/a.mov\ttrue\tx\t1\t2", wantedRate: 1) == nil)
    }

    @Test func numbersUseADecimalPointInEveryLocale() {
        #expect(QuickTimeDriver.number(10.5) == "10.500")
        #expect(QuickTimeDriver.number(0) == "0.000")
    }

    @Test func dictationsIntoQuickTimeAreAccepted() {
        #expect(Gate.supportedApps.contains(QuickTimeDriver.bundleID))
    }

    @Test func fileKeysResolveSymlinksAndIncludeTheSize() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lj-key-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("talk.m4a")
        try Data(repeating: 1, count: 1234).write(to: file)
        let link = dir.appendingPathComponent("link.m4a")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(FileTranscriber.key(path: link.path) == FileTranscriber.key(path: file.path), "a symlink and its target are one file")
        #expect(FileTranscriber.key(path: file.path).hasSuffix("talk.m4a|1234"))
    }
}

struct PermissionsTests {
    @Test func recognizesAppleScriptsNotAuthorizedError() {
        #expect(Permissions.isAppleEventsDenial("execution error: Not authorized to send Apple events to Google Chrome. (-1743)"))
        #expect(Permissions.isAppleEventsDenial("Google Chrome got an error: -1743"))
        #expect(!Permissions.isAppleEventsDenial("Executing JavaScript through AppleScript is turned off."))
    }

    @Test func neverClearsAnotherProgramsPermissions() {
        // The test runner is not LectureJockey.app, so reask must do nothing here.
        #expect(Bundle.main.bundleIdentifier != Permissions.appID)
        #expect(!Permissions.reask(Permissions.audioCapture))
    }
}
