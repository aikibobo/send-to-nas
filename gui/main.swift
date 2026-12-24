// Send to NAS — GUI progress window
//
// Watches ~/.local/share/send-to-nas/queue for .job files dropped by the
// `send-to-nas` engine, runs each batch, and renders live progress.
// The engine stays the single source of truth: it emits JSONL events and this
// app only renders them.

import SwiftUI
import Foundation

// MARK: - Formatting

/// "3.9G" / "6.8M" (du style) → "3.9 GB" / "6.8 MB"
func normalizeDU(_ s: String) -> String {
    guard let last = s.last, "GMKTB".contains(last) else { return s }
    let num = String(s.dropLast())
    switch last {
    case "G": return num + " GB"
    case "M": return num + " MB"
    case "K": return num + " KB"
    case "T": return num + " TB"
    default:  return num + " B"
    }
}

func fmtSize(bytes: Int, fallback: String) -> String {
    guard bytes > 0 else { return normalizeDU(fallback) }
    let f = ByteCountFormatter()
    f.countStyle = .binary
    f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
    return f.string(fromByteCount: Int64(bytes))
}

/// Byte rate → "38 MB/s"
func fmtRate(_ bps: Double) -> String {
    guard bps > 0 else { return "" }
    let gb = bps / 1_073_741_824, mb = bps / 1_048_576, kb = bps / 1024
    if gb >= 1 { return String(format: "%.1f GB/s", gb) }
    if mb >= 1 { return String(format: "%.0f MB/s", mb) }
    if kb >= 1 { return String(format: "%.0f KB/s", kb) }
    return String(format: "%.0f B/s", bps)
}

/// File rate — two decimals when slow, so big-file transfers still show a number
func fmtFileRate(_ fps: Double) -> String {
    guard fps > 0 else { return "" }
    if fps >= 10 { return String(format: "%.0f files/s", fps) }
    if fps >= 1  { return String(format: "%.1f files/s", fps) }
    return String(format: "%.2f files/s", fps)
}

/// Rate split into (number, unit) so the status bar can show a bare number with
/// the unit as its caption — otherwise the unit appears twice in the same box.
func splitRate(_ bps: Double) -> (value: String, unit: String) {
    guard bps > 0 else { return ("", "MB/s") }
    let gb = bps / 1_073_741_824, mb = bps / 1_048_576, kb = bps / 1024
    if gb >= 1 { return (String(format: "%.1f", gb), "GB/s") }
    if mb >= 1 { return (String(format: "%.0f", mb), "MB/s") }
    if kb >= 1 { return (String(format: "%.0f", kb), "KB/s") }
    return (String(format: "%.0f", bps), "B/s")
}

func splitFileRate(_ fps: Double) -> (value: String, unit: String) {
    guard fps > 0 else { return ("", "files/s") }
    if fps >= 10 { return (String(format: "%.0f", fps), "files/s") }
    if fps >= 1  { return (String(format: "%.1f", fps), "files/s") }
    return (String(format: "%.2f", fps), "files/s")
}

// MARK: - Model

enum ItemState: String {
    case waiting, renaming, transferring, verifying, trashing, done

    var symbol: String {
        switch self {
        case .waiting:      return "clock"
        case .renaming:     return "character.cursor.ibeam"
        case .transferring: return "arrow.up.circle"
        case .verifying:    return "magnifyingglass.circle"
        case .trashing:     return "trash.circle"
        case .done:         return "checkmark.circle.fill"
        }
    }
}

struct Item: Identifiable {
    let id = UUID()
    var idx: Int
    var name: String
    var human: String = ""
    var bytes: Int = 0
    var files: Int = 0
    var state: ItemState = .waiting
    var pct: Double = 0
    var result: String = ""        // moved | copied | kept | error
    var detail: String = ""
    var messages: String = ""

    var isProblem: Bool { result == "kept" || result == "error" }

    /// How much of this item is complete (0...1) — drives the segmented bar.
    var fraction: Double {
        switch state {
        case .waiting, .renaming: return 0
        case .transferring:       return pct / 100.0
        case .verifying, .trashing, .done: return 1
        }
    }

    var symbol: String {
        if state == .done { return isProblem ? "exclamationmark.triangle.fill" : "checkmark.circle.fill" }
        return state.symbol
    }

    var tint: Color {
        if state == .done { return isProblem ? .orange : .green }
        switch state {
        case .transferring: return .blue
        case .verifying:    return .purple
        case .trashing:     return .gray
        case .renaming:     return .teal
        default:            return Color.secondary.opacity(0.5)
        }
    }

    var statusText: String {
        switch state {
        case .waiting:      return "waiting to start"
        case .renaming:     return "shortening long filenames"
        case .transferring: return "transferring \(Int(pct))%"
        case .verifying:    return "verifying files at destination"
        case .trashing:     return "moving original to Trash"
        case .done:
            switch result {
            case "moved":  return "moved to Trash"
            case "copied": return "copied (kept local)"
            case "kept":   return "kept local — needs attention"
            default:       return "failed — nothing deleted"
            }
        }
    }

    /// Mouse-over explanation of what this state means.
    var help: String {
        switch state {
        case .waiting:
            return "Waiting — this folder hasn't started yet."
        case .renaming:
            return "Shortening filenames longer than 143 characters. The Archive share is encrypted, which caps filenames at 143 characters."
        case .transferring:
            return "Transferring to the NAS (\(Int(pct))% of \(human))."
        case .verifying:
            return "Verifying: counting every file at the destination to confirm it all arrived. Nothing is deleted until this passes. Large folders can take a while."
        case .trashing:
            return "Verified. Moving the local original to the Trash."
        case .done:
            switch result {
            case "moved":  return "Done — verified at the destination, local original moved to the Trash.\n\n\(detail)"
            case "copied": return "Done — verified at the destination, local original kept (copy mode).\n\n\(detail)"
            default:       return "Needs attention — the local original was KEPT, nothing was deleted.\n\n\(detail)\n\nClick for details."
            }
        }
    }
}

struct Batch: Identifiable {
    let id = UUID()
    var dest: String
    var count: Int
    var human: String
    var totalFiles: Int = 0
    var totalBytes: Int = 0
    var items: [Item] = []
    var finished = false
    var moved = 0
    var kept = 0
    var expanded = false               // new batches start collapsed
    var started = Date()
    var bytesPerSec: Double = 0        // instantaneous (>= 2s window)
    var filesPerSec: Double = 0
    var bytesPerSecAvg: Double = 0     // rolling 10s avg over ACTIVE transfer time
    var filesPerSecAvg: Double = 0
    var paused = false
    var queued = false                 // waiting for a free transfer slot
    var stopping = false
    var stopNote = ""

    var destShort: String { (dest as NSString).lastPathComponent }
    var sizeText: String { fmtSize(bytes: totalBytes, fallback: human) }

    var filesDone: Double { items.reduce(0) { $0 + Double($1.files) * $1.fraction } }
    var bytesDone: Double { items.reduce(0) { $0 + Double($1.bytes) * $1.fraction } }

    var progress: Double {
        guard totalFiles > 0 else { return finished ? 1 : 0 }
        return min(1, filesDone / Double(totalFiles))
    }
    var doneCount: Int { items.filter { $0.state == .done }.count }
    var hasProblem: Bool { items.contains { $0.isProblem } }

    var symbol: String {
        if finished { return hasProblem ? "exclamationmark.triangle.fill" : "checkmark.circle.fill" }
        if queued { return "clock" }
        if let a = items.first(where: { $0.state != .done && $0.state != .waiting }) { return a.state.symbol }
        return "arrow.up.circle"
    }
    var tint: Color {
        if finished { return hasProblem ? .orange : .green }
        if queued { return Color.secondary.opacity(0.6) }
        return .blue
    }
    var help: String {
        if finished {
            return hasProblem
                ? "Finished with \(kept) folder(s) kept local — expand and click the orange icons to see why."
                : "Finished — all \(moved) folder(s) verified at the destination and the originals moved to the Trash."
        }
        if queued { return "Queued — starts when a running batch finishes or is paused. Older batches get the slots first." }
        return "In progress — \(doneCount) of \(count) folders finished."
    }

    var rateNow: String { fmtRate(bytesPerSec) }
    var rateAvg: String { fmtRate(bytesPerSecAvg) }

    /// e.g. "38 MB/s (42 MB/s avg)"
    var rateText: String {
        let n = rateNow, a = rateAvg
        if n.isEmpty && a.isEmpty { return "" }
        if a.isEmpty { return n }
        if n.isEmpty { return "\(a) avg" }
        return "\(n) (\(a) avg)"
    }

    var statusText: String {
        if queued { return "queued — waiting for a free slot" }
        if stopping { return stopNote.isEmpty ? "stopping…" : stopNote }
        if paused { return "paused · \(doneCount)/\(count) folders" }
        var parts: [String] = []
        if finished {
            parts.append("\(moved) done")
            if kept > 0 { parts.append("\(kept) kept local") }
            if !stopNote.isEmpty { parts.append(stopNote) }
        } else {
            parts.append("\(doneCount)/\(count) folders")
            if totalFiles > 0 { parts.append("\(Int(filesDone))/\(totalFiles) files") }
            let r = rateText
            if !r.isEmpty { parts.append(r) }
        }
        return parts.joined(separator: " · ")
    }
}

/// A batch dropped by the Quick Action that still needs a destination.
struct PendingJob: Identifiable {
    let id = UUID()
    var paths: [String]
    var count: Int
    var human: String
    /// Private dir for this job's shared ssh master: picker, run and rollback reuse it.
    let sshDir = NAS.makeSocketDir()
}

/// Settings shared with the engine: ~/.config/send-to-nas/config (KEY=VALUE).
enum Config {
    static let values: [String: String] = {
        let path = ProcessInfo.processInfo.environment["SEND_TO_NAS_CONFIG"]
            ?? NSString(string: "~/.config/send-to-nas/config").expandingTildeInPath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[line.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            var v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if v.count >= 2, (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")) {
                v = String(v.dropFirst().dropLast())
            }
            out[k] = v
        }
        return out
    }()
    static func string(_ key: String, _ fallback: String) -> String {
        let v = values[key] ?? ""
        return v.isEmpty ? fallback : v
    }
}

/// Remote directory listing over ssh (folders only).
enum NAS {
    static let host = Config.string("NAS", "nas")
    static let root = Config.string("BASE", "/volume1/Archive")

    static let cipher = Config.string("CIPHER", "aes256-gcm@openssh.com")

    /// Every new ssh connection is one key approval in an agent that asks each
    /// time (1Password), so a job's picker, run and rollback share one master
    /// connection. Its socket lives in a private (0700) dir; empty = no sharing.
    static func makeSocketDir() -> String {
        var t = Array("/tmp/stn-ssh.XXXXXX".utf8CString)
        return t.withUnsafeMutableBufferPointer { b in
            mkdtemp(b.baseAddress!) != nil ? String(cString: b.baseAddress!) : ""
        }
    }

    /// Same options as the engine; the cipher must match because the master decides it.
    static func muxArgs(_ dir: String) -> [String] {
        guard !dir.isEmpty else { return [] }
        return ["-c", cipher, "-o", "ControlMaster=auto", "-o", "ControlPath=\(dir)/cm",
                "-o", "ControlPersist=300"]
    }

    /// Close the job's master and remove its socket dir. Safe to call twice.
    static func closeMaster(_ dir: String) {
        guard !dir.isEmpty else { return }
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-o", "ControlPath=\(dir)/cm", "-O", "exit", host]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil { p.waitUntilExit() }
            try? FileManager.default.removeItem(atPath: dir + "/cm")
            rmdir(dir)
        }
    }

    static func listFolders(_ path: String, sshDir: String, done: @escaping ([String]) -> Void) {
        DispatchQueue.global().async {
            let q = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-o", "BatchMode=yes", "-o", "LogLevel=ERROR",
                           "-o", "ConnectTimeout=10"] + muxArgs(sshDir) + [host,
                           "cd \(q) 2>/dev/null && ls -1p 2>/dev/null | grep '/$' | sed 's:/$::'"]
            let pipe = Pipe()
            p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            var names: [String] = []
            if (try? p.run()) != nil {
                let d = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                names = (String(data: d, encoding: .utf8) ?? "")
                    .split(separator: "\n").map(String.init)
                    .filter { $0 != "@eaDir" && $0 != "#recycle" && !$0.isEmpty }
            }
            DispatchQueue.main.async { done(names) }
        }
    }
}

let idleQuitKey = "idleQuitMinutes"
let idleQuitDefault = 30

final class AppModel: ObservableObject {
    @Published var batches: [Batch] = []
    @Published var pendingJobs: [PendingJob] = []

    private let queueDir = NSString(string: "~/.local/share/send-to-nas/queue").expandingTildeInPath
    private let eventsDir = NSString(string: "~/.local/share/send-to-nas/events").expandingTildeInPath
    private let manifestRoot = NSString(string: "~/.local/share/send-to-nas/manifests").expandingTildeInPath
    let logPath = NSString(string: "~/.local/share/send-to-nas/transfers.log").expandingTildeInPath

    private var seenJobs = Set<String>()
    private var readers: [UUID: (handle: FileHandle, buf: String)] = [:]
    private var history: [UUID: [(t: Date, b: Double, f: Double, active: Bool)]] = [:]
    private var procs: [UUID: Process] = [:]
    private var manifests: [UUID: String] = [:]
    private var controls: [UUID: String] = [:]
    private var sshDirs: [UUID: String] = [:]
    private var queuedWork: [UUID: (paths: [String], dest: String)] = [:]
    private var timer: Timer?
    /// Last moment the app had something to do or show; the idle quit counts from here.
    private var lastBusy = Date()

    private let sampleEvery: TimeInterval = 0.5
    private let avgWindow: TimeInterval = 10.0
    /// Two concurrent transfers measured fastest (+15% large files, +19% small).
    /// Beyond that they only contend, so extra batches queue — which also means
    /// older batches keep their slots and finish first.
    private let maxConcurrent = 2

    func start() {
        guard timer == nil else { return }           // a reopened window calls this again
        for d in [queueDir, eventsDir, manifestRoot] {
            try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.scanQueue()
            self?.drainEvents()
            self?.updateRates()
            self?.quitIfIdle()
        }
    }

    // MARK: Idle quit

    /// Quit after `idleQuitMinutes` (Settings, 0 = never) with nothing to do. A running,
    /// queued or paused batch, an open destination picker, or a finished batch that
    /// still shows a problem all count as busy. The engine relaunches the app with
    /// `open -a` on the next Send to NAS, so quitting loses nothing.
    private func quitIfIdle() {
        let busy = !pendingJobs.isEmpty || batches.contains { !$0.finished || $0.hasProblem }
        if busy { lastBusy = Date(); return }
        let minutes = UserDefaults.standard.object(forKey: idleQuitKey) as? Int ?? idleQuitDefault
        guard minutes > 0, Date().timeIntervalSince(lastBusy) >= Double(minutes) * 60 else { return }
        NSApp.terminate(nil)
    }

    // MARK: Queue intake

    private func scanQueue() {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: queueDir) else { return }
        for f in files.sorted() where f.hasSuffix(".request") { acceptRequest(f) }
        for f in files.sorted() where f.hasSuffix(".job") {
            let full = (queueDir as NSString).appendingPathComponent(f)
            if seenJobs.contains(full) { continue }
            seenJobs.insert(full)
            guard let data = FileManager.default.contents(atPath: full),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            try? FileManager.default.removeItem(atPath: full)
            if let paths = obj["paths"] as? [String], !paths.isEmpty {
                let job = PendingJob(paths: paths,
                                     count: obj["count"] as? Int ?? paths.count,
                                     human: obj["human"] as? String ?? "")
                if let d = obj["dest"] as? String, !d.isEmpty {
                    startJob(job, dest: d)          // destination supplied — skip the picker
                } else {
                    pendingJobs.append(job)
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
    }

    /// A selection from the Finder right-click item: {"paths":[…]}. The extension is
    /// sandboxed and cannot run the engine, so the app does; the engine then writes
    /// the .job file exactly as it does for the Quick Action.
    private func acceptRequest(_ name: String) {
        let full = (queueDir as NSString).appendingPathComponent(name)
        guard let data = FileManager.default.contents(atPath: full) else { return }
        // Remove it first: a request that cannot be removed would run on every tick.
        guard (try? FileManager.default.removeItem(atPath: full)) != nil,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let paths = obj["paths"] as? [String], !paths.isEmpty else { return }
        lastBusy = Date()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: NSString(string: "~/.local/bin/send-to-nas").expandingTildeInPath)
        p.arguments = paths
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { NSLog("Send to NAS: could not start the engine: \(error)") }
    }

    /// Destination chosen — queue or run the engine for this job.
    func startJob(_ job: PendingJob, dest: String) {
        pendingJobs.removeAll { $0.id == job.id }
        var batch = Batch(dest: dest, count: job.count, human: job.human)
        sshDirs[batch.id] = job.sshDir
        if runningCount >= maxConcurrent {
            batch.queued = true
            batches.append(batch)                    // newest at the bottom
            queuedWork[batch.id] = (job.paths, dest)
        } else {
            batches.append(batch)
            spawn(batchID: batch.id, paths: job.paths, dest: dest)
        }
    }

    /// Paused batches do not hold a slot — that is the point of pausing.
    private var runningCount: Int {
        batches.filter { !$0.finished && !$0.queued && !$0.paused }.count
    }

    private func spawn(batchID: UUID, paths: [String], dest: String) {
        let evPath = (eventsDir as NSString).appendingPathComponent("\(batchID.uuidString).jsonl")
        let outPath = (eventsDir as NSString).appendingPathComponent("\(batchID.uuidString).out")
        FileManager.default.createFile(atPath: evPath, contents: nil)
        FileManager.default.createFile(atPath: outPath, contents: nil)
        let mf = (manifestRoot as NSString).appendingPathComponent(batchID.uuidString)
        let ctl = mf + ".stop"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: NSString(string: "~/.local/bin/send-to-nas").expandingTildeInPath)
        p.arguments = paths
        var env = ProcessInfo.processInfo.environment
        env["SEND_TO_NAS_DEST"] = dest
        env["SEND_TO_NAS_EVENTS"] = evPath
        env["SEND_TO_NAS_MANIFEST"] = mf
        env["SEND_TO_NAS_CONTROL"] = ctl
        if let d = sshDirs[batchID], !d.isEmpty { env["SEND_TO_NAS_SSH_DIR"] = d }
        p.environment = env
        // The master outlives the engine so a Cancel's rollback reuses it; close it
        // when the engine ends, unless a stop is under way (finishStopped closes it then).
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self,
                      !(self.batches.first(where: { $0.id == batchID })?.stopping ?? false) else { return }
                self.closeSSH(batchID)
            }
        }
        manifests[batchID] = mf; controls[batchID] = ctl; procs[batchID] = p
        if let oh = FileHandle(forWritingAtPath: outPath) { p.standardOutput = oh; p.standardError = oh }
        do { try p.run() } catch {
            try? "FAILED TO LAUNCH: \(error)".write(toFile: outPath, atomically: true, encoding: .utf8)
            return
        }
        if let h = FileHandle(forReadingAtPath: evPath) { readers[batchID] = (h, "") }
    }

    /// Start the oldest queued batch when a slot frees up.
    private func pumpQueue() {
        guard runningCount < maxConcurrent,
              let i = batches.firstIndex(where: { $0.queued && !$0.finished }),
              let work = queuedWork[batches[i].id] else { return }
        let id = batches[i].id
        batches[i].queued = false
        queuedWork[id] = nil
        spawn(batchID: id, paths: work.paths, dest: work.dest)
    }

    func cancelJob(_ job: PendingJob) {
        pendingJobs.removeAll { $0.id == job.id }
        NAS.closeMaster(job.sshDir)
    }

    private func closeSSH(_ id: UUID) {
        if let d = sshDirs.removeValue(forKey: id) { NAS.closeMaster(d) }
    }

    /// Rollback reuses the batch's master while it is still open.
    private func rollbackEnv(_ id: UUID) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        if let d = sshDirs[id], !d.isEmpty { env["SEND_TO_NAS_SSH_DIR"] = d }
        return env
    }

    /// Combined live figures for the status bar, as (number, unit) pairs.
    var agg: (bNow: (value: String, unit: String), bAvg: (value: String, unit: String),
              fNow: (value: String, unit: String), fAvg: (value: String, unit: String)) {
        let a = batches.filter { !$0.finished }
        guard !a.isEmpty else {
            return (("", "MB/s"), ("", "MB/s"), ("", "files/s"), ("", "files/s"))
        }
        return (splitRate(a.reduce(0.0) { $0 + $1.bytesPerSec }),
                splitRate(a.reduce(0.0) { $0 + $1.bytesPerSecAvg }),
                splitFileRate(a.reduce(0.0) { $0 + $1.filesPerSec }),
                splitFileRate(a.reduce(0.0) { $0 + $1.filesPerSecAvg }))
    }

    // MARK: Batch control

    /// All descendant pids (the worker spawns tar / pv / ssh).
    private func descendants(of root: pid_t) -> [pid_t] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,ppid="]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        var kids: [pid_t: [pid_t]] = [:]
        for line in (String(data: d, encoding: .utf8) ?? "").split(separator: "\n") {
            let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { pid_t($0) }
            if f.count == 2 { kids[f[1], default: []].append(f[0]) }
        }
        var out: [pid_t] = [], stack = [root]
        while let x = stack.popLast() {
            let cs = kids[x] ?? []
            out.append(contentsOf: cs); stack.append(contentsOf: cs)
        }
        return out
    }

    private func signalTree(_ id: UUID, _ sig: Int32) {
        guard let p = procs[id], p.isRunning else { return }
        let root = p.processIdentifier
        for c in descendants(of: root).reversed() { kill(c, sig) }
        kill(root, sig)
    }

    func togglePause(_ b: Batch) {
        guard let i = batches.firstIndex(where: { $0.id == b.id }), !batches[i].finished else { return }
        if batches[i].paused {
            signalTree(b.id, SIGCONT)
            batches[i].paused = false
            history[b.id] = []                 // don't let paused time pollute the average
        } else {
            signalTree(b.id, SIGSTOP)
            batches[i].paused = true
            batches[i].bytesPerSec = 0; batches[i].filesPerSec = 0
            pumpQueue()                        // hand the slot to a waiting batch
        }
    }

    /// mode "current" = Cancel (undo only the in-flight folder)
    /// mode "all"     = Abort and revert (undo the whole batch)
    func stopBatch(_ b: Batch, mode: String) {
        guard let i = batches.firstIndex(where: { $0.id == b.id }), !batches[i].stopping else { return }
        batches[i].stopping = true
        batches[i].stopNote = mode == "all" ? "reverting the whole batch…" : "cancelling…"
        if batches[i].paused { signalTree(b.id, SIGCONT); batches[i].paused = false }
        if let ctl = controls[b.id] { FileManager.default.createFile(atPath: ctl, contents: nil) }
        signalTree(b.id, SIGTERM)
        let bid = b.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.signalTree(bid, SIGKILL)
        }
        guard let mf = manifests[b.id] else { finishStopped(bid, note: "stopped"); return }
        let env = rollbackEnv(bid)
        DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: NSString(string: "~/.local/bin/send-to-nas-rollback").expandingTildeInPath)
            p.arguments = [mf, mode, "--apply"]
            p.environment = env
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
            var out = ""
            if (try? p.run()) != nil {
                let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
                out = String(data: d, encoding: .utf8) ?? ""
            }
            let summary = out.split(separator: "\n").last.map(String.init) ?? "stopped"
            DispatchQueue.main.async { self?.finishStopped(bid, note: summary) }
        }
    }

    private func finishStopped(_ id: UUID, note: String) {
        guard let i = batches.firstIndex(where: { $0.id == id }) else { return }
        batches[i].stopping = false
        batches[i].finished = true
        batches[i].stopNote = note
        readers[id]?.handle.closeFile(); readers[id] = nil
        procs[id] = nil; queuedWork[id] = nil; history[id] = nil
        closeSSH(id)
        pumpQueue()
    }

    /// Dry-run the rollback so the confirmation dialog can show real numbers.
    func previewRollback(_ b: Batch, mode: String,
                         done: @escaping (_ files: Int, _ folders: Int, _ restore: Int, _ keep: Int) -> Void) {
        guard let mf = manifests[b.id] else { done(0, 0, 0, 0); return }
        let env = rollbackEnv(b.id)
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: NSString(string: "~/.local/bin/send-to-nas-rollback").expandingTildeInPath)
            p.arguments = [mf, mode]                     // no --apply → dry run
            p.environment = env
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            var out = ""
            if (try? p.run()) != nil {
                let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
                out = String(data: d, encoding: .utf8) ?? ""
            }
            var kv: [String: Int] = [:]
            for line in out.split(separator: "\n") where line.hasPrefix("SUMMARY ") {
                for pair in line.dropFirst(8).split(separator: " ") {
                    let f = pair.split(separator: "=")
                    if f.count == 2 { kv[String(f[0])] = Int(f[1]) ?? 0 }
                }
            }
            DispatchQueue.main.async {
                done(kv["delete_files"] ?? 0, kv["delete_folders"] ?? 0,
                     kv["restore"] ?? 0, kv["keep_existing"] ?? 0)
            }
        }
    }

    // MARK: Events

    private func drainEvents() {
        for (bid, var r) in readers {
            let data = r.handle.availableData
            guard !data.isEmpty || !r.buf.isEmpty else { continue }
            r.buf += String(data: data, encoding: .utf8) ?? ""
            var lines = r.buf.components(separatedBy: "\n")
            r.buf = lines.removeLast()
            readers[bid] = r
            for line in lines where !line.isEmpty { apply(line: line, to: bid) }
        }
    }

    /// Instantaneous rate over a >= 2s window (pv only reports on whole-percent
    /// changes, so a 0.5s window often sees no movement at all), plus a rolling
    /// average measured over ACTIVE transfer time only — verifying, trashing and
    /// the next folder's conflict scan move no bytes and would otherwise drag the
    /// average permanently below the real transfer rate.
    private func updateRates() {
        let now = Date()
        for i in batches.indices where !batches[i].finished {
            let id = batches[i].id
            let b = batches[i].bytesDone, f = batches[i].filesDone
            let active = batches[i].items.contains { $0.state == .transferring } && !batches[i].paused
            var h = history[id] ?? []
            if let last = h.last, now.timeIntervalSince(last.t) < sampleEvery { continue }
            h.append((now, b, f, active))
            h.removeAll { now.timeIntervalSince($0.t) > avgWindow + 0.5 }
            history[id] = h
            guard h.count >= 2 else { continue }

            let last = h[h.count - 1]
            var j = h.count - 2
            while j > 0 && last.t.timeIntervalSince(h[j].t) < 2.0 { j -= 1 }
            let dt = last.t.timeIntervalSince(h[j].t)
            if dt > 0 {
                batches[i].bytesPerSec = max(0, (last.b - h[j].b) / dt)
                batches[i].filesPerSec = max(0, (last.f - h[j].f) / dt)
            }

            var db = 0.0, df = 0.0, dtActive = 0.0
            for k in 1..<h.count where h[k].active || h[k - 1].active {
                db += h[k].b - h[k - 1].b
                df += h[k].f - h[k - 1].f
                dtActive += h[k].t.timeIntervalSince(h[k - 1].t)
            }
            if dtActive >= 1.0 {
                batches[i].bytesPerSecAvg = max(0, db / dtActive)
                batches[i].filesPerSecAvg = max(0, df / dtActive)
            }
        }
    }

    private func apply(line: String, to bid: UUID) {
        guard let d = line.data(using: .utf8),
              let e = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let t = e["t"] as? String, let state = e["state"] as? String,
              let bi = batches.firstIndex(where: { $0.id == bid }) else { return }

        if t == "batch" {
            if state == "start" {
                batches[bi].totalFiles = e["files"] as? Int ?? 0
                batches[bi].totalBytes = e["bytes"] as? Int ?? 0
                if let names = e["items"] as? [String] {
                    batches[bi].items = names.enumerated().map { Item(idx: $0.offset + 1, name: $0.element) }
                    let per = batches[bi].totalFiles / max(1, names.count)
                    for k in batches[bi].items.indices { batches[bi].items[k].files = per }
                }
            } else if state == "end" {
                batches[bi].finished = true
                batches[bi].moved = e["moved"] as? Int ?? 0
                batches[bi].kept = e["kept"] as? Int ?? 0
                batches[bi].bytesPerSec = 0; batches[bi].filesPerSec = 0
                batches[bi].bytesPerSecAvg = 0; batches[bi].filesPerSecAvg = 0
                if batches[bi].hasProblem { batches[bi].expanded = true }
                readers[bid]?.handle.closeFile(); readers[bid] = nil
                history[bid] = nil; procs[bid] = nil
                pumpQueue()
            }
            return
        }

        guard let idx = e["idx"] as? Int else { return }
        guard let ii = batches[bi].items.firstIndex(where: { $0.idx == idx }) else {
            if state == "start" {
                batches[bi].items.append(Item(idx: idx, name: e["name"] as? String ?? "?",
                                              human: e["human"] as? String ?? "",
                                              bytes: e["bytes"] as? Int ?? 0,
                                              files: e["files"] as? Int ?? 0))
            }
            return
        }
        switch state {
        case "start":
            batches[bi].items[ii].name = e["name"] as? String ?? batches[bi].items[ii].name
            batches[bi].items[ii].human = e["human"] as? String ?? ""
            batches[bi].items[ii].bytes = e["bytes"] as? Int ?? 0
            batches[bi].items[ii].files = e["files"] as? Int ?? 0
        case "renaming":     batches[bi].items[ii].state = .renaming
        case "transferring": batches[bi].items[ii].state = .transferring
        case "progress":
            batches[bi].items[ii].state = .transferring
            batches[bi].items[ii].pct = e["pct"] as? Double ?? Double(e["pct"] as? Int ?? 0)
        case "verifying":    batches[bi].items[ii].state = .verifying
        case "trashing":     batches[bi].items[ii].state = .trashing
        case "done":
            batches[bi].items[ii].state = .done
            batches[bi].items[ii].pct = 100
            batches[bi].items[ii].result = e["result"] as? String ?? ""
            batches[bi].items[ii].detail = e["detail"] as? String ?? ""
            batches[bi].items[ii].messages = e["messages"] as? String ?? ""
        default: break
        }
    }
}

// MARK: - Bars and readouts

/// Explicit Rectangle fills (not ProgressView) so colours stay vivid when the
/// window loses focus.
struct PlainBar: View {
    var value: Double
    var color: Color
    var height: CGFloat = 6
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.22))
                Capsule().fill(color).frame(width: max(0, min(1, value)) * g.size.width)
            }
        }
        .frame(height: height)
    }
}

/// One block per folder, width ∝ its file count, colour ∝ its state.
struct SegmentedBar: View {
    let items: [Item]
    var height: CGFloat = 7
    var body: some View {
        let denom = max(1.0, items.reduce(0.0) { $0 + Double(max($1.files, 1)) })
        GeometryReader { g in
            HStack(spacing: 1) {
                ForEach(items) { it in
                    let w = g.size.width * (Double(max(it.files, 1)) / denom)
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.secondary.opacity(0.22))
                        Rectangle().fill(it.tint).frame(width: max(0, w * it.fraction))
                    }
                    .frame(width: max(0, w - 1))
                    .help("\(it.name) — \(it.statusText)")
                }
            }
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }
}

/// Fixed-width readout so numbers never shift position as they change.
struct StatBox: View {
    let value: String
    let caption: String
    var width: CGFloat = 88
    var body: some View {
        VStack(spacing: 1) {
            Text(value.isEmpty ? "—" : value)
                .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                .foregroundColor(value.isEmpty ? .secondary : .primary)
                .lineLimit(1).minimumScaleFactor(0.8)
            Text(caption).font(.system(size: 8)).foregroundColor(.secondary)
        }
        .frame(width: width)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.12)))
    }
}

// MARK: - Views

struct ItemRow: View {
    let item: Item
    @State private var showDetail = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(item.name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(fmtSize(bytes: item.bytes, fallback: item.human))
                        .font(.system(size: 10)).foregroundColor(.secondary)
                }
                PlainBar(value: item.fraction, color: item.tint)
                Text(item.state == .done && !item.detail.isEmpty ? item.detail : item.statusText)
                    .font(.system(size: 10)).foregroundColor(.secondary)
                    .lineLimit(1).truncationMode(.tail)
            }
            Button { showDetail = true } label: {
                Image(systemName: item.symbol).foregroundColor(item.tint).font(.system(size: 15))
            }
            .buttonStyle(.plain)
            .help(item.help)
            .popover(isPresented: $showDetail) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.name).font(.headline).textSelection(.enabled)
                    Text(item.help).font(.system(size: 11)).textSelection(.enabled)
                    if !item.messages.isEmpty {
                        Divider()
                        Text(item.isProblem ? "Files that could not be stored:" : "Messages:")
                            .font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)
                        ScrollView {
                            Text(item.messages).font(.system(size: 10, design: .monospaced))
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 220)
                    }
                }.padding(12).frame(width: 470)
            }
        }
        .padding(.vertical, 3)
        .padding(.leading, 22)
    }
}

struct BatchRow: View {
    @Binding var batch: Batch
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: batch.expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary).frame(width: 12)

                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(batch.destShort).font(.system(size: 13, weight: .semibold))
                            .lineLimit(1).truncationMode(.middle)
                        Text("· \(batch.count) folders · \(batch.sizeText)")
                            .font(.system(size: 11)).foregroundColor(.secondary)
                        Spacer()
                    }
                    if batch.items.isEmpty {
                        PlainBar(value: batch.progress, color: batch.tint, height: 7)
                    } else {
                        SegmentedBar(items: batch.items)
                    }
                    Text(batch.statusText).font(.system(size: 10)).foregroundColor(.secondary)
                }

                if !batch.finished {
                    HStack(spacing: 4) {
                        Button { model.togglePause(batch) } label: {
                            Image(systemName: batch.paused ? "play.circle" : "pause.circle")
                                .font(.system(size: 15)).foregroundColor(batch.paused ? .green : .secondary)
                        }
                        .buttonStyle(.plain).disabled(batch.stopping || batch.queued)
                        .help(batch.paused
                              ? "Resume — picks up exactly where it left off, even if another batch is now running."
                              : "Pause this batch. The transfer stops within a second or two (a few MB already in flight still lands), and its slot is handed to any queued batch. Click again to resume.")

                        Button { confirmStop(mode: "current") } label: {
                            Image(systemName: "stop.circle").font(.system(size: 15)).foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain).disabled(batch.stopping)
                        .help("Cancel this batch. Folders already transferred remain at the destination (trashed at origin). The in-flight folder is deleted from the destination and remains intact at origin. Folders after it never start.")

                        Button { confirmStop(mode: "all") } label: {
                            Image(systemName: "arrow.uturn.backward.circle").font(.system(size: 15)).foregroundColor(.red)
                        }
                        .buttonStyle(.plain).disabled(batch.stopping)
                        .help("Abort and revert the ENTIRE batch: every folder is restored at origin and everything this batch wrote is deleted from the destination. Files that were already there are never touched.")
                    }
                }

                Image(systemName: batch.symbol).foregroundColor(batch.tint).font(.system(size: 16))
                    .help(batch.help)
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.easeInOut(duration: 0.15)) { batch.expanded.toggle() } }

            if batch.expanded {
                ForEach(batch.items) { it in ItemRow(item: it) }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(NSColor.controlBackgroundColor)))
    }

    /// Pause the batch, dry-run the rollback, then show exactly what will happen.
    private func confirmStop(mode: String) {
        let wasPaused = batch.paused
        if !wasPaused { model.togglePause(batch) }        // freeze so the preview is accurate
        let doneN = batch.doneCount
        let notStarted = max(0, batch.count - doneN - 1)
        model.previewRollback(batch, mode: mode) { files, folders, restore, keep in
            let a = NSAlert()
            var t = ""
            if mode == "all" {
                a.messageText = "Abort and revert the whole batch?"
                a.alertStyle = .critical
                a.addButton(withTitle: "Abort and Revert")
                t += "\(restore) folder(s) will be restored at origin.\n\n"
                t += "\(files) file(s)"
                if folders > 0 { t += " and \(folders) folder(s)" }
                t += " written by this batch will be deleted from destination."
                if keep > 0 { t += "\n\n\(keep) file(s) already at destination are left untouched." }
                t += "\n\nOriginals are restored before anything is deleted."
            } else {
                a.messageText = "Cancel this batch?"
                a.alertStyle = .warning
                a.addButton(withTitle: "Cancel Batch")
                if doneN > 0 {
                    t += "\(doneN) transferred folder(s) remain at destination (trashed at origin).\n\n"
                }
                t += "The in-flight folder with \(files) file(s) will be deleted from destination, and remains intact at origin."
                if notStarted > 0 { t += "\n\n\(notStarted) folder(s) will not be started." }
            }
            a.informativeText = t
            a.addButton(withTitle: "Keep Going")
            if a.runModal() == .alertFirstButtonReturn {
                model.stopBatch(batch, mode: mode)
            } else if !wasPaused {
                model.togglePause(batch)                   // resume — they backed out
            }
        }
    }
}

// MARK: - Destination picker (Finder-style column browser)

struct Column: Identifiable {
    let id = UUID()
    var path: String
    var entries: [String] = []
    var selected: String? = nil
    var loading = true
}

struct DestinationPicker: View {
    let job: PendingJob
    var onSend: (String) -> Void
    var onCancel: () -> Void

    @State private var columns: [Column] = []

    private var destination: String {
        for c in columns.reversed() {
            if let s = c.selected { return c.path + "/" + s }
        }
        return columns.first?.path ?? NAS.root
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Send \(job.count) item\(job.count == 1 ? "" : "s") to…")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Click a folder to choose it · double-click to send · ➤ opens it")
                        .font(.system(size: 11)).foregroundColor(.secondary)
                }
                Spacer()
                Text(normalizeDU(job.human)).font(.system(size: 11)).foregroundColor(.secondary)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack(spacing: 0) {
                        ForEach(Array(columns.enumerated()), id: \.element.id) { ci, col in
                            columnView(index: ci, col: col)
                            Divider()
                        }
                    }
                    .onChange(of: columns.count) { _ in
                        if let last = columns.last { withAnimation { proxy.scrollTo(last.id, anchor: .trailing) } }
                    }
                }
            }
            .frame(height: 320)

            Divider()
            HStack(spacing: 10) {
                Image(systemName: "folder.fill").foregroundColor(.accentColor)
                Text(destination).font(.system(size: 11, design: .monospaced))
                    .lineLimit(1).truncationMode(.head).textSelection(.enabled)
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }.keyboardShortcut(.cancelAction)
                Button("Send") { onSend(destination) }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .frame(width: 780)
        .onAppear { if columns.isEmpty { load(path: NAS.root, atIndex: 0) } }
    }

    private func columnView(index ci: Int, col: Column) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if col.loading {
                    HStack { ProgressView().controlSize(.small)
                        Text("Loading…").font(.system(size: 11)).foregroundColor(.secondary) }
                        .padding(8)
                } else if col.entries.isEmpty {
                    Text("No subfolders").font(.system(size: 11))
                        .foregroundColor(.secondary).padding(8)
                }
                ForEach(col.entries, id: \.self) { name in
                    let isSel = col.selected == name
                    HStack(spacing: 6) {
                        Image(systemName: "folder").font(.system(size: 11))
                            .foregroundColor(isSel ? .white : .accentColor)
                        Text(name).font(.system(size: 12)).lineLimit(1)
                            .foregroundColor(isSel ? .white : .primary)
                        Spacer(minLength: 4)
                        Button { open(name, atColumn: ci) } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(isSel ? .white : .secondary)
                                .padding(.vertical, 3).padding(.horizontal, 2)
                        }
                        .buttonStyle(.plain)
                        .help("Open \(name) to choose a subfolder")
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(isSel ? Color.accentColor : Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        select(name, atColumn: ci)
                        onSend(col.path + "/" + name)
                    }
                    .onTapGesture(count: 1) { select(name, atColumn: ci) }
                }
            }
        }
        .frame(width: 240)
        .id(col.id)
    }

    private func select(_ name: String, atColumn ci: Int) {
        guard ci < columns.count else { return }
        columns[ci].selected = name
        if columns.count > ci + 1 { columns.removeSubrange((ci + 1)...) }
        for i in columns.indices where i != ci { columns[i].selected = nil }
    }

    private func open(_ name: String, atColumn ci: Int) {
        select(name, atColumn: ci)
        load(path: columns[ci].path + "/" + name, atIndex: ci + 1)
    }

    private func load(path: String, atIndex idx: Int) {
        if columns.count > idx { columns.removeSubrange(idx...) }
        columns.append(Column(path: path))
        let myIdx = columns.count - 1
        NAS.listFolders(path, sshDir: job.sshDir) { names in
            guard myIdx < columns.count, columns[myIdx].path == path else { return }
            columns[myIdx].entries = names
            columns[myIdx].loading = false
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if model.batches.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.timemachine")
                        .font(.system(size: 34)).foregroundColor(.secondary)
                    Text("No transfers yet").font(.headline)
                    Text("Right-click files in Finder → Send to NAS")
                        .font(.system(size: 11)).foregroundColor(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach($model.batches) { $b in BatchRow(batch: $b, model: model) }
                    }.padding(10)
                }
            }
            Divider()
            HStack(spacing: 8) {
                Text("\(model.batches.filter { !$0.finished }.count) active")
                    .font(.system(size: 11)).foregroundColor(.secondary)
                Spacer()
                let a = model.agg
                StatBox(value: a.bNow.value, caption: a.bNow.unit)
                StatBox(value: a.bAvg.value, caption: a.bAvg.unit + " avg")
                StatBox(value: a.fNow.value, caption: a.fNow.unit, width: 96)
                StatBox(value: a.fAvg.value, caption: a.fAvg.unit + " avg", width: 96)
                Spacer()
                Button("Open Log") { NSWorkspace.shared.open(URL(fileURLWithPath: model.logPath)) }
                    .font(.system(size: 11))
                Button("Clear Finished") { model.batches.removeAll { $0.finished && !$0.hasProblem } }
                    .font(.system(size: 11))
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
        .frame(minWidth: 660, minHeight: 340)
        .sheet(isPresented: Binding(get: { model.pendingJobs.first != nil }, set: { _ in })) {
            if let job = model.pendingJobs.first {
                DestinationPicker(job: job,
                                  onSend: { dest in model.startJob(job, dest: dest) },
                                  onCancel: { model.cancelJob(job) })
            }
        }
    }
}

@main
struct SendToNASApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("Send to NAS") {
            ContentView(model: model).onAppear { model.start() }
        }
        Settings { SettingsView() }
    }
}

/// Send to NAS → Settings… (⌘,)
struct SettingsView: View {
    @AppStorage(idleQuitKey) private var idleQuit = idleQuitDefault

    var body: some View {
        Form {
            Picker("Quit when idle for", selection: $idleQuit) {
                Text("Never").tag(0)
                ForEach([5, 15, 30, 60, 120], id: \.self) { Text("\($0) minutes").tag($0) }
            }
            Text("Idle means no transfer running, queued or paused, and no problem left on screen. The next Send to NAS opens the app again.")
                .font(.system(size: 11)).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20).frame(width: 380)
    }
}
