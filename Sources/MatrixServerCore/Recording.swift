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
    /// When the recordings of one target together exceed this many bytes its oldest are deleted;
    /// nil sets no limit. The budget is each target's own: a recording somebody starts of one
    /// target can only ever push out older recordings of that same target, never those of a
    /// target the configuration says is always recorded, or of another tenant's.
    public let maxBytes: Int64?
    /// Nothing is written while the volume has less free space than this (or than a twentieth of
    /// its size, if that is less); nil never checks.
    public let minFreeBytes: Int64?
    /// The directory is the server's own (`recordings` in its state directory), so one that is
    /// already there is made private. A directory the configuration names is the owner's: it is
    /// created private if it is missing, and otherwise left with the permissions it was given.
    public let ownsDirectory: Bool
    /// Free and total bytes of the volume holding a path, or nil if that cannot be told (and so is
    /// not held against the recording). Replaceable for tests. Called on `queue`.
    public var volumeSpace: (URL) -> (free: Int64, total: Int64)? = RecordingStore.spaceOnVolume
    /// How often (seconds) the free space is looked at while a file is being written.
    public var spaceCheckInterval: TimeInterval = 5
    /// Something the server's owner should know about the directory. Called on `queue`.
    public var warn: (String) -> Void = { _ in }
    let queue = DispatchQueue(label: "matrix.recording", qos: .utility)
    // Guarded by `queue`: files being written, which pruning leaves alone.
    private var active = Set<String>()
    private var prepared = false

    public init(directory: URL, maxAge: TimeInterval? = nil, maxBytes: Int64? = nil, minFreeBytes: Int64? = nil, ownsDirectory: Bool = false) {
        self.directory = directory; self.maxAge = maxAge; self.maxBytes = maxBytes; self.minFreeBytes = minFreeBytes; self.ownsDirectory = ownsDirectory
    }

    public convenience init(config: RecordingConfig?, stateDirectory: URL) {
        let c = config ?? RecordingConfig()
        let dir = c.dir.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? stateDirectory.appendingPathComponent("recordings")
        self.init(directory: dir, maxAge: c.maxAgeDays > 0 ? c.maxAgeDays * 86_400 : nil,
                  maxBytes: c.maxGB > 0 ? Int64(c.maxGB * 1_073_741_824) : nil,
                  minFreeBytes: c.minFreeGB > 0 ? Int64(c.minFreeGB * 1_073_741_824) : nil, ownsDirectory: c.dir == nil)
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

    /// The target a file is a recording of, if its name is one `newFile` gives:
    /// `<target>_<display>_<yyyymmdd>T<hhmmss>Z.mp4`, with `_<n>` before the extension for a second
    /// file in the same second. Nil for any other name: such a file is somebody else's, whatever
    /// its extension, and retention neither counts nor deletes it.
    public static func target(ofRecordingNamed name: String) -> String? {
        guard name.hasSuffix(".mp4") else { return nil }
        let parts = name.dropLast(4).split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count == 3 || parts.count == 4 else { return nil }
        func component(_ p: Substring) -> Bool { !p.isEmpty && String(p) == fileNameComponent(String(p)) }
        func digits(_ p: Substring) -> Bool { !p.isEmpty && p.utf8.allSatisfy { (48...57).contains($0) } }
        let time = parts[2]
        guard component(parts[0]), component(parts[1]), time.utf8.count == 16, time.hasSuffix("Z"),
              time.dropFirst(8).first == "T", digits(time.prefix(8)), digits(time.dropFirst(9).prefix(6)) else { return nil }
        if parts.count == 4, !digits(parts[3]) { return nil }
        return String(parts[0])
    }

    /// The name of a new recording, for example `office_0_20261209T142501Z.mp4`. Call on `queue`.
    func newFile(target: String, display: String, date: Date = Date()) throws -> URL {
        if !prepared {
            // A recording shows whatever was on the screen, passwords being typed included: the
            // directory is its owner's alone before the first file exists in it. One the
            // configuration points at that already exists may be shared on purpose (a group's
            // archive, a mounted volume): its permissions are its owner's business, so say what
            // they are and leave them.
            let fm = FileManager.default
            if ownsDirectory || !fm.fileExists(atPath: directory.path) {
                try PrivateFile.prepare(directory: directory)
            } else if let mode = (try? fm.attributesOfItem(atPath: directory.path)[.posixPermissions]) as? NSNumber, mode.intValue & 0o077 != 0 {
                warn("the recordings directory \(directory.path) is open to other accounts (mode \(String(mode.intValue & 0o777, radix: 8))) and is left that way; recordings show everything on screen, so chmod 700 it unless others are meant to read them")
            }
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
        // Only files this recorder names the way it does, and only real files. The directory may be
        // one the owner keeps other video in, and a link placed here must not get something else deleted.
        var byTarget = [String: [File]]()
        for url in found {
            guard let target = RecordingStore.target(ofRecordingNamed: url.lastPathComponent),
                  let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            byTarget[target, default: []].append(File(name: url.lastPathComponent, bytes: Int64(v.fileSize ?? 0), modified: v.contentModificationDate ?? now))
        }
        // Each target against its own budget (see `maxBytes`).
        let doomed = byTarget.keys.sorted().flatMap { RecordingStore.filesToDelete(byTarget[$0]!, keeping: active, maxAge: maxAge, maxBytes: maxBytes, now: now) }
        return doomed.filter { (try? fm.removeItem(at: directory.appendingPathComponent($0))) != nil }
    }

    /// Free and total bytes of the volume `url` is on (or will be on, once it exists).
    public static func spaceOnVolume(_ url: URL) -> (free: Int64, total: Int64)? {
        var at = url
        while !FileManager.default.fileExists(atPath: at.path), at.path != "/" { at.deleteLastPathComponent() }
        guard let v = try? at.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey]),
              let free = v.volumeAvailableCapacity, let total = v.volumeTotalCapacity else { return nil }
        return (Int64(free), Int64(total))
    }

    /// The least free space recording needs on a volume of `total` bytes: `minimum`, or a
    /// twentieth of the volume where that is less (a small volume is not held to a large one's margin).
    public static func spaceFloor(minimum: Int64, total: Int64) -> Int64 { min(minimum, total / 20) }

    /// Why nothing should be written just now, in words: the volume is nearly full. Nil while
    /// there is room. Old recordings are given up first if that helps. Call on `queue`.
    func spaceProblem(now: Date = Date()) -> String? {
        guard let minimum = minFreeBytes else { return nil }
        func short() -> (free: Int64, floor: Int64)? {
            guard let space = volumeSpace(directory) else { return nil }
            let floor = RecordingStore.spaceFloor(minimum: minimum, total: space.total)
            return space.free < floor ? (space.free, floor) : nil
        }
        guard short() != nil else { return nil }
        prune(now: now)
        guard let s = short() else { return nil }
        func gigabytes(_ n: Int64) -> String { String(format: "%.1f GB", Double(n) / 1_073_741_824) }
        return "the disk that holds the recordings has \(gigabytes(s.free)) free, and recording needs \(gigabytes(s.floor))"
    }

    /// `spaceProblem`, asked on the store's queue and answered there, for callers on another.
    public func checkSpace(_ answer: @escaping (String?) -> Void) { queue.async { answer(self.spaceProblem()) } }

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
    /// next keyframe, which it asks for here. Called on the store's queue. After a failure that
    /// follows closely on another it waits before asking, longer each time (`retryDelay`): a
    /// keyframe is the most expensive frame there is, every viewer of the stream is sent it, and a
    /// disk that will not take one will not take the next either.
    public var onNeedKeyframe: (() -> Void)?
    /// The recorder has given up and records nothing more: the disk is nearly full, or writing
    /// keeps failing. Called once, on the store's queue, with the reason in words.
    public var onStopped: ((String) -> Void)?
    /// The first wait between attempts after failures in a row; it doubles from there.
    public var retryBase: TimeInterval = 1
    /// This many failures to write in a row (with no healthy spell between) end the recording.
    public static let maxWriteFailures = 5

    /// How long to wait before asking for the keyframe that follows failure number `failures` in a
    /// row: not at all after the first (a hiccup), then `base` seconds, doubling, to at most a minute.
    public static func retryDelay(failures: Int, base: TimeInterval = 1) -> TimeInterval {
        failures <= 1 ? 0 : min(60, base * pow(2, Double(min(failures, 32) - 2)))
    }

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
    private var lastPrune = Date.distantPast, lastFailureLogged = Date.distantPast, lastSpaceCheck = Date.distantPast
    private var finished = false
    /// Failures in a row, and how many of them were the disk refusing a write; when the last one
    /// was, and until when frames are let go by without trying again.
    private var failures = 0, writeFailures = 0
    private var lastFailure = Date.distantPast, waitingUntil = Date.distantPast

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

    /// Frames were lost and the file cannot go on from here: wait for a keyframe, and ask for one,
    /// at once the first time and after a growing wait when failures follow each other.
    /// - Parameter writing: the disk refused the frame or the file; enough of those end the recording.
    private func skipToKeyframe(_ why: String, writing: Bool = false) {
        awaitingKeyframe = true
        let now = Date()
        guard !finished, now >= waitingUntil else { return }        // already waiting out an earlier failure
        // Said once in a while, not for every frame of a disk that stays full.
        if now.timeIntervalSince(lastFailureLogged) > 30 { lastFailureLogged = now; log("recording of \(target) display \(display): \(why)") }
        failures += 1; lastFailure = now
        if writing { writeFailures += 1 }
        if writeFailures >= StreamRecorder.maxWriteFailures { stop("writing failed \(writeFailures) times in a row (\(why))"); return }
        let delay = StreamRecorder.retryDelay(failures: failures, base: retryBase)
        guard delay > 0 else { onNeedKeyframe?(); return }
        waitingUntil = now.addingTimeInterval(delay)
        let attempt = failures
        store.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.finished, self.awaitingKeyframe, self.failures == attempt else { return }
            self.onNeedKeyframe?()
        }
    }

    /// Give up: complete what there is, write nothing more, and say why.
    private func stop(_ why: String) {
        guard !finished else { return }
        finished = true
        closeFile()
        onStopped?(why)
    }

    private func write(_ frame: EncodedFrame, stream: UInt16, codec: VideoCodec) {
        guard !finished else { return }
        let now = Date()
        // Waiting out a failure: whatever comes meanwhile is let go, keyframes included.
        if now < waitingUntil { awaitingKeyframe = true; return }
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
                guard let format = builder.formatDescription else { awaitingKeyframe = true; return }
                // Not onto a disk that is nearly full: the machine needs what is left more than the recording does.
                if let problem = store.spaceProblem(now: now) { stop(problem); return }
                lastSpaceCheck = now
                do { try openFile(format: format, at: frame.ptsMicros) }
                catch { skipToKeyframe("cannot start a file: \(error is MediaError ? "\(error)" : error.localizedDescription)", writing: true); return }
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
            // Going well for a while after the last failure: the next one is a first one again.
            if failures > 0, now.timeIntervalSince(lastFailure) > StreamRecorder.retryDelay(failures: failures, base: retryBase) + 10 * retryBase { failures = 0; writeFailures = 0 }
        } else {
            let why = writer.error.map { "\($0.localizedDescription)" } ?? "unknown error"
            closeFile()
            skipToKeyframe("cannot write: \(why)", writing: true)
            return
        }
        if now.timeIntervalSince(lastPrune) > 60 { lastPrune = now; logPruned(store.prune()) }
        if now.timeIntervalSince(lastSpaceCheck) > store.spaceCheckInterval {
            lastSpaceCheck = now
            if let problem = store.spaceProblem(now: now) { stop(problem) }
        }
    }

    private func openFile(format: CMFormatDescription, at pts: UInt64) throws {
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
        } catch {
            if let url { store.release(url); try? FileManager.default.removeItem(at: url) }
            url = nil; writer = nil; input = nil
            throw error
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
