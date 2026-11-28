import AppKit
import Foundation
import LectureJockeyCore
import ServiceManagement

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
    usage:
      lecturejockey watch [--dry-run] [--verbose] [--no-duck] [--no-llm] [--no-transcripts] [--no-live] [--dip-level PERCENT]
                                        act on Wispr Flow dictations while a video plays;
                                        lowers the video (default 10%) while Wispr records on speakers
      lecturejockey parse <text>        show what a phrase parses to
      lecturejockey interpret [--transcript KEY] <text>
                                        what the model would do with a phrase (does not touch the player)
      lecturejockey do <text>           apply a phrase to Chrome's front tab now
      lecturejockey state               show the front tab's video state
      lecturejockey audio               show the output device and whether a mic is in use
      lecturejockey tap-test [PERCENT] [SECONDS]
                                        lower all of Chrome's audio (default 10%, 4 s) to hear a level
      lecturejockey transcript fetch    save the transcript of the YouTube video playing (or in front)
      lecturejockey transcript list     list saved transcripts
      lecturejockey transcript show KEY print a saved transcript with timestamps
      lecturejockey transcript file PATH transcribe a local media file
      lecturejockey log [LINES]         the background app's log
      lecturejockey audio-access        check System Audio Recording (inaudible test signal)
      lecturejockey login-item on|off|status   start the app at login (run from the installed app)
    """

/// "--dip-level 25" -> 0.25. Percent of the signal level, so 10 = 20 dB quieter.
func dipLevel(_ args: [String]) -> Double {
    guard let i = args.firstIndex(of: "--dip-level"), i + 1 < args.count else { return Ducker.Config().level }
    guard let p = Double(args[i + 1]), (1...100).contains(p) else { fail("--dip-level takes a percent from 1 to 100") }
    return p / 100
}

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    print("\(f.string(from: Date()))  \(s)")
}

func describe(_ v: ChromeDriver.VideoState?) -> String {
    guard let v else { return "no video" }
    return String(format: "%@ rate=%gx t=%.1fs/%.0fs focus=%@",
                  v.playing ? "playing" : "paused", v.rate, v.time, v.duration, v.activeElement)
}

func fail(_ s: String) -> Never {
    FileHandle.standardError.write(Data("lecturejockey: \(s)\n".utf8))
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn_") }

// Launched as LectureJockey.app (at login, or from Finder) with no arguments: watch, and
// write the log to ~/Library/Logs/LectureJockey/lecturejockey.log instead of a terminal.
let launchedAsApp = Bundle.main.bundleURL.pathExtension == "app"
let logFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/LectureJockey/lecturejockey.log")
if launchedAsApp && args.isEmpty {
    args = ["watch"]
    if isatty(STDOUT_FILENO) == 0 {
        try? FileManager.default.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Keep one older log once this one passes 5 MB.
        if let size = try? FileManager.default.attributesOfItem(atPath: logFile.path)[.size] as? Int, size > 5_000_000 {
            let old = logFile.deletingPathExtension().appendingPathExtension("old.log")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: logFile, to: old)
        }
        freopen(logFile.path, "a", stdout)
        freopen(logFile.path, "a", stderr)
        setvbuf(stdout, nil, _IOLBF, 0)
    }
}
guard let sub = args.first else { print(usage); exit(2) }
args.removeFirst()
let driver = ChromeDriver()
let router = PlayerRouter(chrome: driver)
/// Objects the watcher needs for as long as it runs. Swift may free a local right after
/// its last use, which silently cancelled the SIGTERM handler and the mic monitor.
var keepAlive: [AnyObject] = []

switch sub {
case "parse":
    let text = args.joined(separator: " ")
    print(CommandParser.parse(text)?.summary ?? "not a command")

case "state":
    do {
        if let t = try router.resolve() { print("[\(t.driver.name)] \(describe(t.video))") } else { print("no video") }
    } catch { fail("\(error)") }

case "interpret":
    // What the model would do with a phrase, without touching the player.
    // --transcript KEY uses a saved transcript (position 0, paused); otherwise the video in front.
    var words = args
    var context: CommandInterpreter.Context?
    if let i = words.firstIndex(of: "--transcript"), i + 1 < words.count {
        guard let t = TranscriptStore().load(words[i + 1]) else { fail("no transcript \(words[i + 1])") }
        context = .init(title: t.title, duration: t.duration, position: 0, rate: 1, playing: true, transcript: t)
        words.removeSubrange(i...(i + 1))
    }
    let text = words.joined(separator: " ")
    do {
        if context == nil {
            guard let target = try router.resolve() else { fail("no video; pass --transcript KEY") }
            context = CommandInterpreter.context(for: target)
        }
        guard let interpreter = try CommandInterpreter.fromEnvironment() else { fail("LJ_BACKEND=none: no model configured") }
        let r = try interpreter.interpret(text, context: context!)
        print("calls: \(r.calls.joined(separator: ", "))")
        print("-> \(r.commands.isEmpty ? "nothing" : r.commands.map(\.summary).joined(separator: ", "))\(r.notes.isEmpty ? "" : "  (\(r.notes.joined(separator: "; ")))")")
        print("\(r.latencyMs) ms, tokens in \(r.usage.inputTokens) (cache read \(r.usage.cacheReadTokens), write \(r.usage.cacheWriteTokens)), out \(r.usage.outputTokens), model \(interpreter.model)")
    } catch { fail("\(error)") }

case "audio":
    let mics = DispatchQueue(label: "probe")
    let m = MicMonitor(queue: mics) { _ in }
    mics.sync { m.start() }
    print("output: \(AudioDevices.outputName()) builtInSpeakers=\(AudioDevices.outputIsBuiltInSpeakers()) micInUse=\(m.anyRunning)")

case "transcript":
    let store = TranscriptStore()
    func clock(_ s: Double) -> String {
        let t = Int(s)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
    switch args.first {
    case "fetch":
        do {
            let tabs = try ChromeTabs.all().filter { YouTubeTranscript.videoID(from: $0.url) != nil }
            let playing = try tabs.first { try ChromeTabs.run(TranscriptAgent.isPlayingJS, in: $0) == "playing" }
            guard let tab = playing ?? tabs.first else { fail("no YouTube video open in Chrome") }
            let started = Date()
            let t = try YouTubeTranscript().fetch(from: tab)
            try store.save(t)
            print("\(t.key) \"\(t.title)\": \(t.segments.count) lines, \(t.wordCount) words, \(clock(t.duration)) long, in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            print(store.url(for: t.key).path)
        } catch { fail("\(error)") }
    case "list":
        for t in store.all().sorted(by: { $0.updatedAt > $1.updatedAt }) {
            print("\(t.key)  \(t.source.rawValue)  \(t.segments.count) lines  \(clock(t.duration))  \(t.title)")
        }
    case "show":
        guard args.count > 1, let t = store.load(args[1]) else { fail("no transcript \(args.dropFirst().first ?? "")") }
        print("\(t.title) (\(t.source.rawValue), \(clock(t.duration)))")
        for s in t.segments { print("[\(clock(s.start))] \(s.text)") }
    case "file":
        // Transcribe a local media file whole, saving as it goes.
        guard args.count > 1 else { fail("usage: transcript file PATH") }
        let path = URL(fileURLWithPath: args[1]).standardizedFileURL.path
        let done = DispatchSemaphore(value: 0)
        let started = Date()
        Task.detached {
            do {
                final class First: @unchecked Sendable { var shown = false }
                let first = First()
                let t = try await FileTranscriber.transcribe(path: path) { partial in
                    try? store.save(partial)
                    if !first.shown, let s = partial.segments.first {
                        first.shown = true
                        print(String(format: "first lines saved after %.1f s, covering 0:00-%@: ", Date().timeIntervalSince(started),
                                     CommandInterpreter.clock(partial.covered.first?.last ?? 0)) + s.text.prefix(60))
                    }
                }
                try store.save(t)
                print(String(format: "%@: %d lines, %d words, %@ long, transcribed in %.1f s", t.key, t.segments.count, t.wordCount,
                             CommandInterpreter.clock(t.duration), Date().timeIntervalSince(started)))
            } catch { print("error: \(error)") }
            done.signal()
        }
        done.wait()
    default:
        print(usage); exit(2)
    }

case "listen":
    // Transcribes Chrome's audio for a while and prints each line with its video time.
    let seconds = args.first.flatMap(Double.init) ?? 30
    guard let np = router.nowPlaying else { fail("needs media-control (brew install media-control)") }
    final class ClockBox: @unchecked Sendable {
        let lock = NSLock()
        var clock = PlaybackClock()
        func add(_ s: [String: Any]) { var c = PlaybackClock(); c.add(nowPlaying: s); lock.withLock { c.anchors.forEach { clock.add($0) } } }
        func video(_ d: Date) -> Double? { lock.withLock { clock.videoTime(at: d) } }
    }
    let box = ClockBox()
    let stream = NowPlayingStream(executable: np.executable)
    stream.start { box.add($0) }
    let transcriber = LiveTranscriber()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        do {
            let started = Date()
            try await transcriber.start(onHeard: { h in
                let v = box.video(h.start).map { CommandInterpreter.clock($0) } ?? "paused"
                print(String(format: "[%@] (+%.1fs heard) %@", v, h.start.timeIntervalSince(started), h.text))
            }, onError: { print("error: \($0)") })
            print("listening to Chrome for \(Int(seconds)) s")
            try await Task.sleep(for: .seconds(seconds))
            await transcriber.stop()
        } catch { print("cannot listen: \(error)") }
        done.signal()
    }
    done.wait()
    stream.stop()

case "tap-test":
    // Lowers all of Chrome's audio for a few seconds, as a dictation over an embedded player would.
    let percent = args.first.flatMap(Double.init) ?? Ducker.Config().level * 100
    let seconds = args.dropFirst().first.flatMap(Double.init) ?? 4
    guard (1...100).contains(percent) else { fail("percent must be 1 to 100") }
    let tap = ChromeAudioTap()
    do {
        try tap.start(gain: percent / 100)
        print("Chrome audio at \(Int(percent))% (\(String(format: "%.0f", 20 * log10(percent / 100))) dB) for \(seconds)s on \(AudioDevices.outputName())")
        Thread.sleep(forTimeInterval: seconds)
        tap.stop()
        print("restored")
    } catch { tap.stop(); fail("\(error)") }

case "do":
    let text = args.joined(separator: " ")
    guard let c = CommandParser.parse(text) else { fail("not a command: \(text)") }
    do {
        guard let t = try router.resolve() else { fail("no video") }
        guard t.driver.supports(c) else { fail("\(c.summary) is not possible for this embedded player") }
        print("[\(t.driver.name)] \(c.summary) -> \(describe(try t.driver.apply(c)))")
    } catch { fail("\(error)") }

case "login-item":
    // Start LectureJockey.app at login (System Settings > General > Login Items).
    guard launchedAsApp else { fail("run this from the installed app: ~/Applications/LectureJockey.app/Contents/MacOS/lecturejockey login-item on") }
    let service = SMAppService.mainApp
    do {
        switch args.first {
        case "on": try service.register(); print("LectureJockey will start at login")
        case "off": try service.unregister(); print("LectureJockey will not start at login")
        default: break
        }
    } catch { fail("\(error)") }
    switch service.status {
    case .enabled: print("login item: on")
    case .requiresApproval: print("login item: waiting for approval in System Settings > General > Login Items")
    case .notRegistered: print("login item: off")
    case .notFound: print("login item: not found (is the app in ~/Applications?)")
    @unknown default: print("login item: unknown")
    }

case "permissions":
    // Asks for every macOS permission LectureJockey uses, one after another, so they are
    // all granted during setup instead of interrupting a video later. Run it inside the
    // app so macOS asks on LectureJockey's behalf:
    //   open -n -W --stdout /tmp/lj.txt --stderr /tmp/lj.txt ~/Applications/LectureJockey.app --args permissions
    if !launchedAsApp { print("note: run this through the app (see SETUP.md), or macOS asks on behalf of your terminal instead") }
    var allGood = true
    func report(_ name: String, _ ok: Bool, _ detail: String) {
        if !ok { allGood = false }
        print("\(ok ? "ok  " : "FAIL") \(name): \(detail)")
    }
    func denied(_ error: Error) -> Bool { "\(error)".contains("-1743") || "\(error)".localizedCaseInsensitiveContains("not authorized") }

    // 1. Wispr Flow's history (macOS may ask about reading another app's data).
    do { _ = try WisprHistory(path: WisprHistory.defaultPath).latestTimestamp(); report("Wispr Flow history", true, "readable") }
    catch { report("Wispr Flow history", false, "\(error)") }

    // 2. Controlling Chrome.
    if FileManager.default.fileExists(atPath: "/Applications/Google Chrome.app") {
        do { _ = try ChromeTabs.frontURL(); report("Control Google Chrome", true, "allowed") }
        catch { report("Control Google Chrome", false, denied(error) ? "not allowed: System Settings > Privacy & Security > Automation > LectureJockey > Google Chrome" : "\(error)") }
    } else { print("skip Control Google Chrome: Chrome is not installed") }

    // 3. Controlling QuickTime (opened briefly if it is not running, then quit again).
    let quickTimeWasRunning = QuickTimeDriver.isRunning
    do {
        _ = try AppleScript.runPublic("tell application id \"\(QuickTimeDriver.bundleID)\" to count documents")
        report("Control QuickTime Player", true, "allowed")
    } catch { report("Control QuickTime Player", false, denied(error) ? "not allowed: System Settings > Privacy & Security > Automation > LectureJockey > QuickTime Player" : "\(error)") }
    if !quickTimeWasRunning { _ = try? AppleScript.runPublic("tell application id \"\(QuickTimeDriver.bundleID)\" to quit") }

    // System Audio Recording: bring up the prompt, then confirm it once with a very faint test
    // signal (macOS offers no way to read this setting). The only sound LectureJockey ever makes.
    do {
        try AudioListener.requestPermission()
        var granted = AudioListener.isPermissionGranted()
        if !granted {
            print("     waiting for System Audio Recording: click Allow if macOS is asking")
            let deadline = Date().addingTimeInterval(45)
            while !granted, Date() < deadline { Thread.sleep(forTimeInterval: 3); granted = AudioListener.isPermissionGranted() }
        }
        report("System Audio Recording", granted, granted ? "allowed" : "not allowed: System Settings > Privacy & Security > Screen & System Audio Recording > System Audio Recording Only > LectureJockey")
    } catch { report("System Audio Recording", false, "\(error)") }

    // 4. Speech recognition, and the on-device speech model (downloaded now, not mid-lecture).
    // The test clip is transcribed from its file; it is never played.
    let clip = FileManager.default.temporaryDirectory.appendingPathComponent("lj-permission-check.aiff")
    let say = Process()
    say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    say.arguments = ["-o", clip.path, "LectureJockey is ready."]
    try? say.run(); say.waitUntilExit()
    let speechDone = DispatchSemaphore(value: 0)
    final class Box: @unchecked Sendable { var result: Result<Transcript, Error>? }
    let box = Box()
    Task.detached { do { box.result = .success(try await FileTranscriber.transcribe(path: clip.path)) } catch { box.result = .failure(error) }; speechDone.signal() }
    speechDone.wait()
    try? FileManager.default.removeItem(at: clip)
    switch box.result {
    case .success(let t): report("Speech recognition", !t.segments.isEmpty, t.segments.isEmpty ? "the recognizer returned nothing" : "works (heard: \"\(t.segments.map(\.text).joined(separator: " "))\")")
    case .failure(let e): report("Speech recognition", false, "\(e)")
    case nil: report("Speech recognition", false, "did not finish")
    }
    print(allGood ? "all permissions granted" : "some permissions are missing (see above)")
    exit(allGood ? 0 : 1)

case "audio-access":
    // Whether System Audio Recording works, checked with a signal too quiet to hear.
    print(AudioListener.isPermissionGranted() ? "System Audio Recording works" : "System Audio Recording is not granted")

case "log":
    // The background app's log.
    let lines = args.first.flatMap(Int.init) ?? 40
    guard let text = try? String(contentsOf: logFile, encoding: .utf8) else { fail("no log yet at \(logFile.path)") }
    print(text.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines + 1).joined(separator: "\n"))

case "watch":
    // One watcher at a time: two would carry out every command twice.
    let lockPath = Settings.file.deletingLastPathComponent().appendingPathComponent("watch.lock").path
    try? FileManager.default.createDirectory(atPath: (lockPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let lockFD = open(lockPath, O_CREAT | O_RDWR, 0o644)
    guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
        fail("LectureJockey is already running (the app, or another terminal). Its log: lecturejockey log")
    }
    let dryRun = args.contains("--dry-run")
    let noDuck = args.contains("--no-duck")
    do {
        let dbPath = ProcessInfo.processInfo.environment["LJ_WISPR_DB"] ?? WisprHistory.defaultPath
        let watcher = try Watcher(history: try WisprHistory(path: dbPath))
        if args.contains("--verbose") { watcher.onWrite = { log("write event: \($0)") } }

        // Lower the video while Wispr records over the built-in speakers.
        var dipConfig = Ducker.Config()
        dipConfig.level = dipLevel(args)
        let ducker = Ducker(
            volume: ChromeVolume(driver: driver, nowPlaying: router.nowPlaying, log: { log($0) }),
            speakersActive: { AudioDevices.outputIsBuiltInSpeakers() },
            config: dipConfig,
            log: { log($0) }
        )
        let micQueue = DispatchQueue(label: "lecturejockey.mic")
        let mic = MicMonitor(queue: micQueue) { running in ducker.micChanged(running: running) }
        if !noDuck && !dryRun {
            micQueue.sync { mic.start() }
            watcher.onRecordingStart = { ducker.recordingStarted($0) }
            watcher.onRecordingEnd = { ducker.recordingFinished($0) }
        }
        // Never leave a video at 10% on exit.
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let signals = [SIGINT, SIGTERM].map { sig in
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { ducker.restoreNow(); exit(0) }
            source.resume()
            return source
        }

        // Claude (Haiku on Bedrock) handles phrasings no grammar rule covers. Without AWS credentials, grammar only.
        let interpreter: CommandInterpreter? = {
            guard !args.contains("--no-llm") else { return nil }
            do { return try CommandInterpreter.fromEnvironment() } catch { log("model off: \(error)"); return nil }
        }()

        // Save each YouTube video's transcript once, as soon as it starts playing.
        // Everything else is transcribed on this Mac as it plays.
        let transcripts = TranscriptAgent(log: { log($0) })
        let live = LiveTranscriptAgent(log: { log($0) })
        let liveOn = !args.contains("--no-live")
        let nowPlayingStream = router.nowPlaying.map { NowPlayingStream(executable: $0.executable) }

        // Background work (transcripts, live listening) runs only while Wispr Flow does:
        // without Wispr there are no commands to serve.
        let wisprID = "com.electron.wispr-flow"
        let wisprRunning: @Sendable () -> Bool = { !NSRunningApplication.runningApplications(withBundleIdentifier: wisprID).isEmpty }
        let transcriptsOn = !args.contains("--no-transcripts")
        let startMedia: @Sendable () -> Void = {
            guard transcriptsOn else { return }
            nowPlayingStream?.start { state in
                transcripts.nowPlayingChanged(state)
                if liveOn { live.nowPlayingChanged(state) }
            }
        }
        let stopMedia: @Sendable () -> Void = {
            nowPlayingStream?.stop()
            live.stopAll("Wispr Flow quit")
        }
        if wisprRunning() { startMedia() }

        log("watching \(watcher.history.path)\(dryRun ? " (dry run)" : "")\(noDuck || dryRun ? "" : ", volume dip to \(Int(dipConfig.level * 100))% on built-in speakers (output now: \(AudioDevices.outputName()))"), model \(interpreter.map { $0.model } ?? "off"), Now Playing fallback \(router.nowPlaying == nil ? "off (brew install media-control)" : "on"), YouTube transcripts \(nowPlayingStream == nil || args.contains("--no-transcripts") ? "off" : "on"), live transcripts \(nowPlayingStream == nil || args.contains("--no-transcripts") || !liveOn ? "off" : "on")")
        log("Wispr Flow is \(wisprRunning() ? "running" : "not running: waiting for it")")
        // QuickTime files are transcribed whole when QuickTime comes to the front.
        let files = FileTranscriptAgent(log: { log($0) })
        let center = NSWorkspace.shared.notificationCenter
        let observers = [
            center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.bundleIdentifier == QuickTimeDriver.bundleID, wisprRunning() { files.checkQuickTime() }
            },
            center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.bundleIdentifier == wisprID { log("Wispr Flow started"); startMedia() }
            },
            center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.bundleIdentifier == wisprID { log("Wispr Flow quit: pausing until it starts again"); stopMedia() }
            },
        ]
        _ = lockFD
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == QuickTimeDriver.bundleID, wisprRunning() { files.checkQuickTime() }

        // Where each jump came from, for "go back to where I was".
        let history = PositionHistory()

        keepAlive += signals as [AnyObject]
        keepAlive += observers.map { $0 as AnyObject }
        keepAlive.append(mic)
        if let nowPlayingStream { keepAlive.append(nowPlayingStream) }
        watcher.run { d in
            let heard = "\"\(d.text.prefix(80))\" app=\(d.app) url=\(d.url)"
            func execute(_ requested: Command, on target: (driver: PlayerDriver, video: ChromeDriver.VideoState)?, via: String) throws {
                let player = target.map { " [\($0.driver.name)]" } ?? ""
                let video = target.map { PositionHistory.videoID(driver: $0.driver.name, duration: $0.video.duration) } ?? ""
                // A return becomes a jump to the recorded position, and uses that position up.
                var command = requested
                var returning: PositionHistory.Point?
                if requested == .returnToPrevious {
                    guard let point = history.peek(video: video) else { log("skip: no earlier position to go back to\(player)  \(heard)"); return }
                    returning = point
                    command = .seekTo(point.time)
                }
                switch Gate.check(command, video: target?.video, supported: target?.driver.supports(command) ?? true) {
                case .skip(let why):
                    log("skip: \(why)\(player)  \(heard)")
                case .ask:
                    break // check() never asks
                case .run:
                    guard let target else { return }
                    let label = returning == nil ? command.summary : "back to where you were, \(CommandInterpreter.clock(returning!.time))"
                    if dryRun {
                        log("would run \(label) (\(via))\(player)  \(describe(target.video))")
                        return
                    }
                    let after = try target.driver.apply(command)
                    if returning != nil { _ = history.popReturn(video: video) }
                    else if PositionHistory.isJump(command) { history.recordJump(from: target.video.time, video: video) }
                    log("\(label) (\(via))\(player) -> \(describe(after))  \(heard)")
                }
            }
            if d.app == QuickTimeDriver.bundleID { files.checkQuickTime() }
            do {
                switch Gate.precheck(d) {
                case .skip(let why):
                    // Only show the text for things that looked like commands; the rest is private dictation.
                    log(why == "not a command" ? "skip: not a command (\(d.app))" : "skip: \(why)  \(heard)")
                case .run(let command):
                    try execute(command, on: try router.resolve(app: d.app), via: "grammar")
                case .ask:
                    guard let interpreter else { log("skip: not a command (\(d.app))"); return }
                    // Only a dictation into Chrome while it has a video is sent to the model.
                    guard let target = try router.resolve(app: d.app) else { log("skip: not a command, no video (\(d.app))"); return }
                    let context = CommandInterpreter.context(for: target, history: history, nowPlaying: router.nowPlaying)
                    let r = try interpreter.interpret(d.text, context: context)
                    let via = "model \(r.latencyMs) ms\(context.transcript == nil ? "" : ", transcript")"
                    guard !r.commands.isEmpty else {
                        // The model said it is not a command: log why, not the private dictation.
                        log("skip: \(r.notes.joined(separator: "; ")) (\(via))")
                        return
                    }
                    if !r.notes.isEmpty { log("note: \(r.notes.joined(separator: "; "))") }
                    var current: (driver: PlayerDriver, video: ChromeDriver.VideoState)? = target
                    for command in r.commands {
                        try execute(command, on: current, via: via)
                        // The next command checks against the state after this one.
                        current = try router.resolve(app: d.app)
                    }
                }
            } catch {
                log("error: \(error)")
            }
        }
    } catch { fail("\(error)") }

default:
    print(usage); exit(2)
}
