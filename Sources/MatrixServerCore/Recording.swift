import Foundation
import AVFoundation
import CoreMedia
import MatrixProtocol
import MatrixCrypto
import MatrixMedia

/// Where recordings are kept, and how many. Everything that touches the files runs on `queue`,
/// never on the server's own.
public final class RecordingStore {
    public let directory: URL
    /// Recordings older than this (seconds) are deleted; nil keeps them whatever their age.
    public let maxAge: TimeInterval?
    /// When the recordings together exceed this many bytes the oldest are deleted; nil sets no limit.
    public let maxBytes: Int64?
    let queue = DispatchQueue(label: "matrix.recording", qos: .utility)
    // Guarded by `queue`: files being written, which pruning leaves alone.
    private var active = Set<String>()
    private var prepared = false

    public init(directory: URL, maxAge: TimeInterval? = nil, maxBytes: Int64? = nil) {
        self.directory = directory; self.maxAge = maxAge; self.maxBytes = maxBytes
    }

    public convenience init(config: RecordingConfig?, stateDirectory: URL) {
        let c = config ?? RecordingConfig()
        let dir = c.dir.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? stateDirectory.appendingPathComponent("recordings")
        self.init(directory: dir, maxAge: c.maxAgeDays > 0 ? c.maxAgeDays * 86_400 : nil,
                  maxBytes: c.maxGB > 0 ? Int64(c.maxGB * 1_073_741_824) : nil)
    }

    /// A file or directory name made from an identifier in the configuration: nothing in it can
    /// name another directory or hide the file.
    static func fileNameComponent(_ raw: String) -> String {
        let kept = raw.unicodeScalars.prefix(40).map { u -> Character in
            let c = Character(u)
            return u.isASCII && (c.isLetter || c.isNumber || c == "-" || c == ".") ? c : "-"
        }
        let name = String(kept).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return name.isEmpty ? "x" : name
    }

    /// The name of a new recording, for example `office_0_20261209T142501Z.mp4`. Call on `queue`.
    func newFile(target: String, display: String, date: Date = Date()) throws -> URL {
        if !prepared {
            // A recording shows whatever was on the screen, passwords being typed included: the
            // directory is its owner's alone before the first file exists in it.
            try PrivateFile.prepare(directory: directory)
            prepared = true
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let stem = "\(RecordingStore.fileNameComponent(target))_\(RecordingStore.fileNameComponent(display))_\(f.string(from: date))"
        var url = directory.appendingPathComponent(stem + ".mp4"), n = 1
        while FileManager.default.fileExists(atPath: url.path) || active.contains(url.lastPathComponent) {
            n += 1
            url = directory.appendingPathComponent("\(stem)_\(n).mp4")             // sorts after the one it follows
        }
        active.insert(url.lastPathComponent)
        return url
    }

    /// The file is complete (or abandoned), and from now on is deleted when its turn comes. Call on `queue`.
    func release(_ url: URL) { active.remove(url.lastPathComponent) }

    public struct File: Equatable, Sendable {
        public var name: String
        public var bytes: Int64
        public var modified: Date
        public init(name: String, bytes: Int64, modified: Date) { self.name = name; self.bytes = bytes; self.modified = modified }
    }

    /// Which of `files` to delete: everything older than `maxAge`, then the oldest until what is
    /// left fits in `maxBytes`. Files in `keeping` are never chosen, though their size counts.
    public static func filesToDelete(_ files: [File], keeping: Set<String> = [], maxAge: TimeInterval?, maxBytes: Int64?, now: Date) -> [String] {
        var doomed = [String]()
        var total = files.reduce(Int64(0)) { $0 + $1.bytes }
        for f in files.sorted(by: { $0.modified < $1.modified }) where !keeping.contains(f.name) {
            let tooOld = maxAge.map { now.timeIntervalSince(f.modified) > $0 } ?? false
            let tooMuch = maxBytes.map { total > $0 } ?? false
            guard tooOld || tooMuch else { continue }
            doomed.append(f.name); total -= f.bytes
        }
        return doomed
    }

    /// Delete what the limits no longer allow. Call on `queue`. Returns the names deleted.
    @discardableResult
    func prune(now: Date = Date()) -> [String] {
        guard maxAge != nil || maxBytes != nil else { return [] }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let found = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        // Only recordings, and only real files: a link placed here must not get something else deleted.
        let files = found.compactMap { url -> File? in
            guard url.pathExtension == "mp4", let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return nil }
            return File(name: url.lastPathComponent, bytes: Int64(v.fileSize ?? 0), modified: v.contentModificationDate ?? now)
        }
        let doomed = RecordingStore.filesToDelete(files, keeping: active, maxAge: maxAge, maxBytes: maxBytes, now: now)
        return doomed.filter { (try? fm.removeItem(at: directory.appendingPathComponent($0))) != nil }
    }

    /// Run `prune` on the store's queue and wait for it, for callers that are on neither queue.
    @discardableResult
    public func pruneNow(now: Date = Date()) -> [String] { queue.sync { prune(now: now) } }
}

/// Writes one display's encoded video to fragmented MP4 files, as it was sent to viewers: the
/// frames are stored, not encoded again. A file begins at a keyframe; a new one begins when the
/// stream or its format changes (another encoder, another picture size) and every `segment`
/// seconds, so that retention can delete a long recording a part at a time. Fragments are written
/// every two seconds, so a file cut short by a crash still plays up to there.
///
/// `append` may be called from any thread; the writing happens on the store's queue.
public final class StreamRecorder {
    public let store: RecordingStore
    public let target: String, display: String
    public let segment: TimeInterval
    /// Reports files begun and finished, and failures. Called on the store's queue.
    public var log: (String) -> Void = { _ in }
    /// The recorder had to skip frames (the disk fell behind, a write failed) and resumes at the
    /// next keyframe. Called on the store's queue.
    public var onNeedKeyframe: (() -> Void)?

    private let lock = NSLock()
    // Guarded by `lock`: frames handed over and not yet written, and whether some were refused.
    private var backlog = 0, overflowed = false
    /// More frames than this waiting for the disk means it cannot keep up; they are dropped
    /// instead of piling up in memory.
    static let maxBacklog = 240

    // Everything below is used on the store's queue only.
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var url: URL?
    private var builder: SampleBufferBuilder?
    private var stream: UInt16?, codec: VideoCodec?
    private var awaitingKeyframe = true
    private var fileStart: UInt64 = 0, lastPts: UInt64 = 0, frames = 0
    private var lastPrune = Date.distantPast, lastFailureLogged = Date.distantPast
    private var finished = false

    public init(store: RecordingStore, target: String, display: String, segment: TimeInterval = 600) {
        self.store = store; self.target = target; self.display = display; self.segment = segment
    }

    /// Record one frame of `stream`. Frames of one stream must arrive in order.
    public func append(_ frame: EncodedFrame, stream: UInt16, codec: VideoCodec) {
        lock.lock()
        guard backlog < StreamRecorder.maxBacklog else { overflowed = true; lock.unlock(); return }
        backlog += 1
        lock.unlock()
        store.queue.async { [self] in
            lock.lock(); backlog -= 1; let lost = overflowed; overflowed = false; lock.unlock()
            if lost { skipToKeyframe("the disk is not keeping up; frames were dropped") }
            write(frame, stream: stream, codec: codec)
        }
    }

    /// Complete the file being written. Nothing is recorded after this. `done` is called on the
    /// store's queue once the file is whole.
    public func finish(_ done: (() -> Void)? = nil) {
        store.queue.async { [self] in
            finished = true
            closeFile()
            done?()
        }
    }

    /// `finish`, waiting (for at most `timeout` seconds) until the file is whole.
    public func finishAndWait(timeout: TimeInterval = 10) {
        let sem = DispatchSemaphore(value: 0)
        finish { sem.signal() }
        _ = sem.wait(timeout: .now() + timeout)
    }

    private func skipToKeyframe(_ why: String) {
        awaitingKeyframe = true
        // Said once in a while, not for every frame of a disk that stays full.
        if Date().timeIntervalSince(lastFailureLogged) > 30 { lastFailureLogged = Date(); log("recording of \(target) display \(display): \(why)") }
        onNeedKeyframe?()
    }

    private func write(_ frame: EncodedFrame, stream: UInt16, codec: VideoCodec) {
        guard !finished else { return }
        if stream != self.stream || codec != self.codec {
            // Another encoder took over (a new picture size, a new codec): its frames do not follow
            // on from the last file's, so they start a file of their own.
            closeFile()
            self.stream = stream; self.codec = codec
            builder = SampleBufferBuilder(codec: codec)
            awaitingKeyframe = true
        }
        if awaitingKeyframe && !frame.isKeyframe { return }
        guard let builder else { return }
        let sample: CMSampleBuffer, formatChanged: Bool
        do { (sample, formatChanged) = try builder.makeSampleBuffer(annexB: frame.data, ptsMicros: frame.ptsMicros) }
        catch { skipToKeyframe("unreadable frame: \(error)"); return }
        // Time must move forwards within a file; a frame that does not is a restarted source's first.
        let outOfOrder = writer != nil && frame.ptsMicros <= lastPts
        if frame.isKeyframe {
            let due = frame.ptsMicros >= fileStart && Double(frame.ptsMicros - fileStart) / 1e6 >= segment
            if writer == nil || formatChanged || due || outOfOrder {
                closeFile()
                guard let format = builder.formatDescription, openFile(format: format, at: frame.ptsMicros) else {
                    awaitingKeyframe = true; return                  // tried again at the next keyframe
                }
            }
            awaitingKeyframe = false
        } else if outOfOrder {
            skipToKeyframe("frame out of order"); return
        }
        guard let writer, let input else { return }
        guard input.isReadyForMoreMediaData else { skipToKeyframe("the disk is not keeping up; frames were dropped"); return }
        // Without this every frame counts as a keyframe, and seeking lands on pictures that cannot be decoded.
        if !frame.isKeyframe, let all = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(all) > 0 {
            let attachments = unsafeBitCast(CFArrayGetValueAtIndex(all, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(attachments, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if input.append(sample) {
            lastPts = frame.ptsMicros; frames += 1
        } else {
            let why = writer.error.map { "\($0.localizedDescription)" } ?? "unknown error"
            closeFile()
            skipToKeyframe("cannot write: \(why)")
        }
        if Date().timeIntervalSince(lastPrune) > 60 { lastPrune = Date(); logPruned(store.prune()) }
    }

    private func openFile(format: CMFormatDescription, at pts: UInt64) -> Bool {
        do {
            let url = try store.newFile(target: target, display: display)
            self.url = url
            let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
            w.movieFragmentInterval = CMTime(value: 2, timescale: 1)
            // No output settings: the samples are stored as they are.
            let i = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
            i.expectsMediaDataInRealTime = true
            guard w.canAdd(i) else { throw MediaError.source("the file cannot hold this video format") }
            w.add(i)
            guard w.startWriting() else { throw w.error ?? MediaError.source("the file could not be started") }
            // The directory already keeps everyone else out; the file says the same for itself.
            PrivateFile.tighten(url)
            w.startSession(atSourceTime: CMTime(value: Int64(clamping: pts), timescale: 1_000_000))
            writer = w; input = i; fileStart = pts; lastPts = pts; frames = 0
            log("recording \(target) display \(display) to \(url.lastPathComponent)")
            logPruned(store.prune()); lastPrune = Date()
            return true
        } catch {
            if let url { store.release(url); try? FileManager.default.removeItem(at: url) }
            url = nil; writer = nil; input = nil
            if Date().timeIntervalSince(lastFailureLogged) > 30 { lastFailureLogged = Date(); log("recording of \(target) display \(display): cannot start a file: \(error)") }
            return false
        }
    }

    private func closeFile() {
        guard let writer, let input, let url else { return }
        self.writer = nil; self.input = nil; self.url = nil
        if writer.status == .writing {
            input.markAsFinished()
            let sem = DispatchSemaphore(value: 0)
            writer.finishWriting { sem.signal() }
            _ = sem.wait(timeout: .now() + 10)
        }
        store.release(url)
        if frames == 0 {
            try? FileManager.default.removeItem(at: url)             // nothing in it: not a recording
        } else {
            let seconds = Double(lastPts - fileStart) / 1e6
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            log("recorded \(url.lastPathComponent): \(String(format: "%.0f", seconds)) s, \(String(format: "%.1f", Double(size) / 1e6)) MB\(writer.status == .completed ? "" : " (incomplete: \(writer.error?.localizedDescription ?? "not finished"))")")
        }
        logPruned(store.prune()); lastPrune = Date()
    }

    private func logPruned(_ names: [String]) {
        if !names.isEmpty { log("deleted \(names.count) old recording\(names.count == 1 ? "" : "s") to stay within the limits") }
    }
}
