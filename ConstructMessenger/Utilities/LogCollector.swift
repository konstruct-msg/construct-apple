//
//  LogCollector.swift
//  Construct Messenger
//
//  Collects logs to file for debugging and support
//  Created on 31.01.2026
//

import Foundation

/// Collects logs to a rotating file buffer for debugging
class LogCollector: @unchecked Sendable {  // `recent` behind `recentLock`, file work on `queue`, the rest immutable
    static let shared = LogCollector()
    
    // MARK: - Configuration
    
    /// Maximum log file size (5 MB)
    private let maxFileSize: Int64 = 5 * 1024 * 1024
    
    /// Number of rotated log files to keep
    private let maxRotatedFiles = 3
    
    /// Log directory
    private let logDirectory: URL
    
    /// Current log file
    private let currentLogFile: URL

    private var crashReports: URL {
        logDirectory.appendingPathComponent(CrashDiagnosticsCollector.crashFileURL.lastPathComponent)
    }
    
    /// Whether this build has a log at all.
    /// PRIVACY: the App Store build has none — no file, no lines in memory, and `Log` writes nothing
    /// to the system log either. Beta has one the person turns on (`LogRecording`).
    #if DEBUG || INTERNAL_TOOLS
    static let isAvailable = true
    #else
    static let isAvailable = false
    #endif

    private let queue = DispatchQueue(label: "cc.konstruct.logcollector", qos: .utility)
    private let defaults: UserDefaults
    private let unset: LogRecording
    private let now: @Sendable () -> Date
    /// When the current file was begun. Only `queue` touches it after `init`.
    private var sessionStarted: Date

    // MARK: - Initialization

    private convenience init() {
        self.init(
            directory: CrashDiagnosticsCollector.crashFileURL.deletingLastPathComponent(),
            defaults: .standard, unset: Self.isAvailable ? LogRecording.unset : .off
        )
    }

    init(directory: URL, defaults: UserDefaults, unset: LogRecording, now: @escaping @Sendable () -> Date = { Date() }) {
        logDirectory = directory
        currentLogFile = directory.appendingPathComponent("current.log")
        self.defaults = defaults
        self.unset = unset
        self.now = now
        sessionStarted = now()
        let stored = defaults.object(forKey: LogRecording.key) == nil ? nil : defaults.double(forKey: LogRecording.key)
        current = Self.isAvailable ? LogRecording.read(stored, now: now(), unset: unset) : .off

        let on = current.isOn(at: now())
        Self.prepare(logDirectory, enabled: on)
        Self.removeArchives(in: FileManager.default.temporaryDirectory)
        if on {
            Self.removeOld(in: logDirectory, now: now())
            preservePreviousSession()
            writeSystemInfo()
        }
    }

    // MARK: - Recording

    /// What the person chose, as it stands now. Behind `recentLock` with the lines, so that a line
    /// is either among those handed to a new file or written to it after them.
    private var current: LogRecording

    var recording: LogRecording {
        recentLock.withLock { current.isOn(at: now()) ? current : .off }
    }

    /// Whether lines go to disk. A crash report asks too: it quotes the log.
    var isRecording: Bool { recording != .off }

    /// Turning recording on begins the file with the lines memory holds; turning it off deletes
    /// what is on disk and in memory. `completion` runs on the main queue once that is done.
    func setRecording(_ new: LogRecording, completion: (@MainActor @Sendable () -> Void)? = nil) {
        guard Self.isAvailable else { return }
        defaults.set(new.stored, forKey: LogRecording.key)
        recentLock.withLock {
            let wasOn = current.isOn(at: now())
            current = new
            if !new.isOn(at: now()) {
                recent.removeAll()
                queue.async { self.removeFiles() }
            } else if !wasOn {
                let held = recent
                queue.async { self.beginFile(with: held) }
            }
        }
        if let completion { queue.async { Task { @MainActor in completion() } } }
    }

    /// The account is gone from this device: its log and the choice to keep one go with it.
    func reset() {
        if unset.isOn(at: now()) { clearLogs() } else { setRecording(.off) }
        defaults.removeObject(forKey: LogRecording.key)
    }

    private func beginFile(with held: [String]) {
        Self.prepare(logDirectory, enabled: true)
        writeSystemInfo()
        write("=== \(held.count) lines from before recording was turned on ===\n" + held.joined(separator: "\n") + "\n=== Recording ===\n")
    }

    private func removeFiles() {
        Self.prepare(logDirectory, enabled: false)
        Self.removeArchives(in: FileManager.default.temporaryDirectory)
    }

    /// Files whose newest line is too old to keep. A session's file is closed after a day, so one
    /// last written two days ago holds nothing younger than that and nothing older than three.
    static func removeOld(in directory: URL, now: Date) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for entry in entries {
            let isCrashStore = entry.lastPathComponent == CrashDiagnosticsCollector.crashFileURL.lastPathComponent
            let keep = LogRecording.limit - (isCrashStore ? 0 : sessionLimit)
            guard let written = (try? fm.attributesOfItem(atPath: entry.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(written) > keep else { continue }
            try? fm.removeItem(at: entry)
        }
    }

    private static let sessionLimit: TimeInterval = 86_400

    /// The directory while recording, out of the phone's backup: who wrote to whom and when does
    /// not go to iCloud with it. While not recording there is none. That covers a term that ended
    /// while the app was closed, and the App Store build: a tester who moves to the App Store version keeps the container, and the
    /// log of the beta would stay in it with no screen left to clear it from.
    static func prepare(_ directory: URL, enabled: Bool) {
        let fm = FileManager.default
        guard enabled else {
            try? fm.removeItem(at: directory)
            return
        }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var directory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
    }

    static let archivePrefix = "construct-logs-"

    /// Copies made for sharing. One is removed when the share sheet is done with it; what a crash,
    /// a chat draft or the Mac's picker left goes at the next launch or when logs are cleared.
    static func removeArchives(in directory: URL) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.lastPathComponent.hasPrefix(archivePrefix) {
            try? fm.removeItem(at: entry)
        }
    }

    /// Roll the previous session aside before starting a new one.
    ///
    /// `writeSystemInfo()` writes the session header with `.atomic`, which replaces the file. It
    /// runs from `init`, so until 2026-08-18 every launch destroyed the log of the session before
    /// it — and a crash or a force-quit is exactly when the interesting session is the previous
    /// one. Diagnosing why offline messages went missing that day needed the window from 14:08 to
    /// 14:20, and it had been overwritten by the relaunch that went looking for it.
    ///
    /// `rotateLogFile()` already existed and was wired only to the size limit. Reusing it here
    /// keeps the last three sessions, and `getAllLogFiles()` already exports `1.log`–`3.log`, so
    /// the previous session now travels with the report without any change to the share path.
    private func preservePreviousSession() {
        let size = (try? FileManager.default.attributesOfItem(atPath: currentLogFile.path))?[.size] as? Int64
        guard Self.shouldPreserveSession(existingSize: size) else { return }
        rotateLogFile()
    }

    /// Whether a previous session's file is worth keeping.
    ///
    /// Empty or absent means nothing was recorded, and rotating it would push a real session out
    /// of the three-file window for nothing — three launches that write no logs would otherwise
    /// erase every log we have.
    static func shouldPreserveSession(existingSize: Int64?) -> Bool {
        (existingSize ?? 0) > 0
    }
    
    // MARK: - Logging
    
    /// The most recent lines, held in memory as well as written.
    ///
    /// The file write below is asynchronous, so the lines a crash most needs are exactly the ones
    /// still in `queue` when the process dies. Both uncaught-exception reports of 2026-09-04 cut
    /// off mid-sentence for that reason, and the four-file ring then rotated the rest away on
    /// relaunch. This ring is read synchronously by `CrashDiagnosticsCollector`.
    /// While recording is off it is the whole log.
    private let recentLock = NSLock()
    private var recent: [String] = []
    /// Enough for what led up to a failure just seen; some 300 KB. Trimmed a quarter at a time.
    static let recentCapacity = 2000

    /// The last `count` lines, newest last. Safe from any thread, including a dying one.
    func recentLines(_ count: Int) -> [String] {
        recentLock.lock()
        defer { recentLock.unlock() }
        return Array(recent.suffix(count))
    }

    /// Keep a line in memory, and on disk while recording.
    func append(level: String, category: String, message: String) {
        guard Self.isAvailable else { return }
        let at = now()
        let line = "[\(ISO8601DateFormatter().string(from: at))] [\(level)] [\(category)] \(message)"

        recentLock.withLock {
            recent.append(line)
            if recent.count > Self.recentCapacity * 5 / 4 { recent.removeFirst(recent.count - Self.recentCapacity) }

            if current.isOn(at: at) {
                queue.async { self.record(line + "\n", at: at) }
            } else if current != .off {
                // The term is over. Stored as off, so a clock moved back does not bring it back.
                current = .off
                queue.async {
                    self.defaults.set(LogRecording.off.stored, forKey: LogRecording.key)
                    self.removeFiles()
                }
            }
        }
    }

    private func record(_ line: String, at: Date) {
        let size = (try? FileManager.default.attributesOfItem(atPath: currentLogFile.path))?[.size] as? Int64 ?? 0
        if size > maxFileSize {
            rotateLogFile()
        } else if at.timeIntervalSince(sessionStarted) > Self.sessionLimit {
            rotateLogFile()
            Self.removeOld(in: logDirectory, now: at)
            writeSystemInfo()
        }
        write(line)
    }

    private func write(_ text: String) {
        let data = Data(text.utf8)
        if let handle = try? FileHandle(forWritingTo: currentLogFile) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: currentLogFile, options: .atomic)
        }
    }

    // MARK: - Log Rotation
    
    private func rotateLogFile() {
        // Rotate existing files: current.log → 1.log → 2.log → 3.log (deleted)
        for i in stride(from: maxRotatedFiles - 1, through: 1, by: -1) {
            let oldFile = logDirectory.appendingPathComponent("\(i).log")
            let newFile = logDirectory.appendingPathComponent("\(i + 1).log")
            
            try? FileManager.default.removeItem(at: newFile)
            try? FileManager.default.moveItem(at: oldFile, to: newFile)
        }
        
        // Move current to 1.log
        let firstRotated = logDirectory.appendingPathComponent("1.log")
        try? FileManager.default.removeItem(at: firstRotated)
        try? FileManager.default.moveItem(at: currentLogFile, to: firstRotated)
    }
    
    // MARK: - System Info
    
    private func writeSystemInfo() {
        sessionStarted = now()
        let info = """
        ========================================
        Construct Messenger - Log Session
        ========================================
        App Version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown")
        Build: \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "Unknown")
        Device: \(DeviceInfo.deviceModel)
        iOS Version: \(DeviceInfo.systemVersion)
        Started: \(Date())
        ========================================
        
        """
        
        if let data = info.data(using: .utf8) {
            try? data.write(to: currentLogFile, options: .atomic)
        }
    }
    
    // MARK: - Export
    
    /// Get all log files for export
    func getAllLogFiles() -> [URL] {
        var files: [URL] = []
        
        if FileManager.default.fileExists(atPath: currentLogFile.path) {
            files.append(currentLogFile)
        }
        
        for i in 1...maxRotatedFiles {
            let rotatedFile = logDirectory.appendingPathComponent("\(i).log")
            if FileManager.default.fileExists(atPath: rotatedFile.path) {
                files.append(rotatedFile)
            }
        }
        
        return files.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    
    /// Create combined log archive for sharing: the files while recording, and what memory holds
    /// while not. Sharing is the person's own act, so it works before recording is ever turned on.
    func createLogArchive() throws -> URL {
        let held = isRecording ? nil : recentLines(Self.recentCapacity)
        queue.sync {}  // every line logged so far is in the file
        let tempDir = FileManager.default.temporaryDirectory
        let archiveName = "\(Self.archivePrefix)\(Date().timeIntervalSince1970).txt"
        let archiveURL = tempDir.appendingPathComponent(archiveName)
        
        var combinedLogs = ""
        
        // Add device info header
        combinedLogs += """
        ========================================
        Construct Messenger Debug Logs
        ========================================
        Exported: \(Date())
        App Version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown")
        Build: \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "Unknown")
        Device: \(DeviceInfo.deviceModel)
        iOS Version: \(DeviceInfo.systemVersion)
        ========================================
        
        
        """
        
        // Crash reports first: they are the reason the archive is being sent in the incident case,
        // and a reader should not have to scroll past 5 MB of session logs to find them.
        if let content = try? String(contentsOf: crashReports, encoding: .utf8), !content.isEmpty {
            combinedLogs += "=== CRASH REPORTS (MetricKit) ===\n"
            combinedLogs += content
            combinedLogs += "\n\n"
        }

        if let held {
            combinedLogs += "=== Recording is off: the last \(held.count) lines, from memory ===\n"
            combinedLogs += held.joined(separator: "\n") + "\n"
        }

        // Combine all log files (oldest to newest)
        let logFiles = getAllLogFiles().reversed()
        for (index, logFile) in logFiles.enumerated() {
            if let content = try? String(contentsOf: logFile, encoding: .utf8) {
                combinedLogs += "=== Log File \(index + 1)/\(logFiles.count): \(logFile.lastPathComponent) ===\n"
                combinedLogs += content
                combinedLogs += "\n\n"
            }
        }
        
        try combinedLogs.write(to: archiveURL, atomically: true, encoding: .utf8)
        return archiveURL
    }
    
    /// Clear all log files, then call `completion` on the main queue once the deletion has
    /// actually run.
    ///
    /// The completion is the point. Deletion is enqueued behind every pending `append`, so under
    /// load — which is exactly when a user clears logs — a caller that refreshes on a fixed timer
    /// reads the size before anything was removed and reports the old figure, looking like the
    /// clear did nothing. Reported 2026-08-04 as "16 MB and it never resets".
    ///
    /// Note it can never read zero: `writeSystemInfo()` re-creates the header immediately, so a
    /// few hundred bytes is the floor and the correct "empty" reading.
    func clearLogs(completion: (@MainActor @Sendable () -> Void)? = nil) {
        recentLock.withLock { recent.removeAll() }
        queue.async { [weak self] in
            guard let self = self else {
                if let completion { Task { @MainActor in completion() } }
                return
            }

            try? FileManager.default.removeItem(at: self.currentLogFile)

            for i in 1...self.maxRotatedFiles {
                let rotatedFile = self.logDirectory.appendingPathComponent("\(i).log")
                try? FileManager.default.removeItem(at: rotatedFile)
            }

            // A crash report quotes the last lines of the log.
            try? FileManager.default.removeItem(at: self.crashReports)
            Self.removeArchives(in: FileManager.default.temporaryDirectory)

            if self.isRecording { self.writeSystemInfo() }
            // After writeSystemInfo, so the line lands in the fresh file rather than in the one
            // being deleted — it used to be logged first and was itself erased.
            Log.info("All logs cleared", category: "LogCollector")
            if let completion { Task { @MainActor in completion() } }
        }
    }
    
    /// Get total size of all logs
    func getTotalLogSize() -> Int64 {
        var totalSize: Int64 = 0
        
        for logFile in getAllLogFiles() {
            if let attributes = try? FileManager.default.attributesOfItem(atPath: logFile.path),
               let size = attributes[.size] as? Int64 {
                totalSize += size
            }
        }
        
        return totalSize
    }
}
