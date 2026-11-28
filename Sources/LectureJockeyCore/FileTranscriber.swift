@preconcurrency import AVFoundation
import Foundation
import Speech

/// Transcribes a whole local media file (a QuickTime video, a podcast file) on this
/// Mac, much faster than real time, so its transcript is complete before you watch.
public enum FileTranscriber {
    /// The transcript key for a local file: its real path (symlinks resolved, so /tmp and
    /// /private/tmp agree) and size, so an edited file is transcribed again.
    public static func key(path: String) -> String {
        let real = realpath(path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? path
        let size = (try? FileManager.default.attributesOfItem(atPath: real)[.size] as? Int) ?? 0
        return "file:\(real)|\(size)"
    }

    /// Transcribes the file, handing over the transcript so far as sentences arrive (in
    /// order, from the start), so the opening minutes are usable within seconds.
    public static func transcribe(path: String, locale: Locale = Locale(identifier: "en-US"),
                                  progress: (@Sendable (Transcript) -> Void)? = nil) async throws -> Transcript {
        let url = URL(fileURLWithPath: path)
        let audio = try await readableAudio(for: url)
        defer { if audio.temporary { try? FileManager.default.removeItem(at: audio.url) } }

        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.audioTimeRange])
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await install.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let file = try AVAudioFile(forReading: audio.url)
        let duration = Double(file.length) / file.fileFormat.sampleRate
        let key = key(path: path), title = url.lastPathComponent
        let collect = Task { () -> [Transcript.Segment] in
            var out: [Transcript.Segment] = []
            var lastReport = Date.distantPast
            for try await r in transcriber.results where r.isFinal {
                let text = String(r.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                out.append(.init(start: r.range.start.seconds, end: r.range.end.seconds, text: text))
                // Partial transcript: covers the start up to the latest sentence so far.
                if let progress, Date().timeIntervalSince(lastReport) > 1 {
                    lastReport = Date()
                    progress(Transcript(key: key, title: title, duration: duration, source: .file, segments: out,
                                        covered: [[0, out.last!.end]]))
                }
            }
            return out
        }
        if let last = try await analyzer.analyzeSequence(from: file) { try await analyzer.finalizeAndFinish(through: last) }
        else { await analyzer.cancelAndFinishNow() }
        let segments = try await collect.value
        return Transcript(key: key, title: title, duration: duration, source: .file,
                          segments: segments, covered: segments.isEmpty ? [] : [[0, duration]])
    }

    /// AVAudioFile reads audio files and the audio of many MPEG-4 videos directly; for
    /// anything else the audio track is exported to a temporary .m4a with AVFoundation.
    static func readableAudio(for url: URL) async throws -> (url: URL, temporary: Bool) {
        if (try? AVAudioFile(forReading: url)) != nil { return (url, false) }
        let asset = AVURLAsset(url: url)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw FileTranscriptionError.noAudio(url.lastPathComponent)
        }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("lj-\(UUID().uuidString).m4a")
        try await export.export(to: out, as: .m4a)
        return (out, true)
    }
}

public enum FileTranscriptionError: Error, CustomStringConvertible {
    case noAudio(String)
    public var description: String {
        switch self { case .noAudio(let name): return "no audio track LectureJockey can read in \(name)" }
    }
}

/// Makes sure QuickTime's open file has a transcript: transcribes it once, in the
/// background, saving as it goes so the opening minutes are usable within seconds.
public final class FileTranscriptAgent: @unchecked Sendable {
    public let store: TranscriptStore
    private let quickTime: QuickTimeDriver
    private let queue = DispatchQueue(label: "lecturejockey.filetranscripts")
    private let log: @Sendable (String) -> Void
    private var inProgress: Set<String> = []
    private var failed: Set<String> = []

    public init(store: TranscriptStore = TranscriptStore(), quickTime: QuickTimeDriver = QuickTimeDriver(),
                log: @escaping @Sendable (String) -> Void) {
        self.store = store
        self.quickTime = quickTime
        self.log = log
    }

    /// Call when QuickTime comes to the front or gets a dictation.
    public func checkQuickTime() {
        queue.async { [self] in
            guard let doc = try? quickTime.document(), !doc.path.isEmpty else { return }
            let key = FileTranscriber.key(path: doc.path)
            if inProgress.contains(key) || failed.contains(key) { return }
            if let t = store.load(key), t.covered.first?.last ?? 0 >= t.duration - 2 { return }
            inProgress.insert(key)
            let path = doc.path, store = self.store, log = self.log
            log("file transcript: transcribing \((path as NSString).lastPathComponent)")
            Task.detached { [self] in
                let started = Date()
                do {
                    final class Once: @unchecked Sendable { var said = false }
                    let once = Once()
                    let t = try await FileTranscriber.transcribe(path: path) { partial in
                        try? store.save(partial)
                        if !once.said {
                            once.said = true
                            log(String(format: "file transcript: first lines ready after %.1f s", Date().timeIntervalSince(started)))
                        }
                    }
                    try store.save(t)
                    log(String(format: "file transcript: %@ done, %d lines in %.1f s", (path as NSString).lastPathComponent,
                               t.segments.count, Date().timeIntervalSince(started)))
                } catch {
                    log("file transcript: \((path as NSString).lastPathComponent) failed (\(error))")
                    queue.async { self.failed.insert(key) }
                }
                queue.async { self.inProgress.remove(key) }
            }
        }
    }
}
