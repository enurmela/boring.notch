//
//  T3ThreadStore.swift
//  boringNotch
//
//  Reads T3 Code's local orchestration read model (SQLite) and publishes the
//  active thread list, emitting events on the transitions worth notifying about.
//
//  Dependency-free on purpose: raw SQLite3 C API, no SPM packages, so this fork
//  stays trivial to rebase onto upstream boring.notch.
//
//  The database is T3's *internal* read model. It is not a public API and may
//  change between T3 releases; every failure path here degrades to "no threads"
//  rather than throwing into the UI.
//

import Foundation
import SQLite3

// MARK: - Model

enum T3ThreadStatus: String, Equatable, Sendable {
    case needsApproval
    case needsInput
    case planReady
    case working
    case settled

    var label: String {
        switch self {
        case .needsApproval: return "Needs approval"
        case .needsInput:    return "Waiting on you"
        case .planReady:     return "Plan ready"
        case .working:       return "Working"
        case .settled:       return "Idle"
        }
    }

    var sfSymbol: String {
        switch self {
        case .needsApproval: return "exclamationmark.triangle.fill"
        case .needsInput:    return "questionmark.bubble.fill"
        case .planReady:     return "list.bullet.clipboard.fill"
        case .working:       return "circle.dotted"
        case .settled:       return "checkmark.circle.fill"
        }
    }

    /// Whether this status is actionable — i.e. the agent is blocked on the user.
    var isBlocking: Bool {
        switch self {
        case .needsApproval, .needsInput, .planReady: return true
        case .working, .settled: return false
        }
    }
}

struct T3Thread: Identifiable, Equatable, Sendable {
    let id: String
    let projectId: String
    let title: String
    let branch: String?
    let worktreePath: String?
    let updatedAt: Date?
    let pendingApprovalCount: Int
    let pendingUserInputCount: Int
    let hasActionablePlan: Bool
    let settledAt: Date?
    let settledOverride: String?
    let snoozedUntil: Date?

    /// T3 lets a user pin a thread settled/active, overriding the inferred state.
    var isSettled: Bool {
        switch settledOverride {
        case "settled": return true
        case "active":  return false
        default:        return settledAt != nil
        }
    }

    var isSnoozed: Bool {
        guard let snoozedUntil else { return false }
        return snoozedUntil > Date()
    }

    var status: T3ThreadStatus {
        if pendingApprovalCount > 0 { return .needsApproval }
        if pendingUserInputCount > 0 { return .needsInput }
        if hasActionablePlan { return .planReady }
        return isSettled ? .settled : .working
    }

    /// Deep link into the running T3 web UI for this thread. The local backend is
    /// always `PRIMARY_LOCAL_ENVIRONMENT_ID` ("primary") in T3's contracts.
    func url(environmentId: String = "primary", port: Int = 3773) -> URL? {
        URL(string: "http://localhost:\(port)/\(environmentId)/\(id)")
    }
}

// MARK: - Events

enum T3ThreadEvent: Equatable, Sendable {
    /// Agent stopped working and is now idle.
    case finished(T3Thread)
    /// Agent is blocked waiting on the user.
    case blocked(T3Thread, T3ThreadStatus)

    var thread: T3Thread {
        switch self {
        case .finished(let t): return t
        case .blocked(let t, _): return t
        }
    }

    var title: String {
        switch self {
        case .finished: return "Agent finished"
        case .blocked(_, let status): return status.label
        }
    }

    var body: String { thread.title }
}

// MARK: - Date parsing

private enum T3Date {
    // T3 writes ISO-8601 UTC, usually with milliseconds ("2026-07-26T11:17:34.084Z"),
    // but not every column is guaranteed to carry them.
    nonisolated(unsafe) private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated(unsafe) private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return withFraction.date(from: raw) ?? plain.date(from: raw)
    }
}

// MARK: - SQLite access

private final class T3Database {
    private var handle: OpaquePointer?
    private let path: String

    init(path: String) { self.path = path }

    deinit { close() }

    var isOpen: Bool { handle != nil }

    /// Opens read-only. Note: SQLite requires *filesystem* write permission on the
    /// `-shm` sidecar to read a WAL database, which holds since the DB lives in the
    /// user's own home directory. The connection itself stays read-only.
    @discardableResult
    func openIfNeeded() -> Bool {
        if handle != nil { return true }
        guard FileManager.default.fileExists(atPath: path) else { return false }

        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            return false
        }
        sqlite3_busy_timeout(db, 2_000)
        handle = db
        return true
    }

    func close() {
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    /// Bumps whenever another connection commits. Lets the poll loop skip work
    /// entirely when T3 has been idle, which is the common case.
    func dataVersion() -> Int64? {
        guard let handle else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA data_version;", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(stmt, 0)
    }

    private static let selectSQL = """
        SELECT thread_id, project_id, title, branch, worktree_path, updated_at,
               pending_approval_count, pending_user_input_count,
               has_actionable_proposed_plan, settled_at, settled_override, snoozed_until
        FROM projection_threads
        WHERE deleted_at IS NULL AND archived_at IS NULL
        ORDER BY updated_at DESC
        LIMIT ?;
        """

    func fetchThreads(limit: Int32) -> [T3Thread]? {
        guard let handle else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, Self.selectSQL, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, limit)

        var rows: [T3Thread] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { return nil }

            guard let id = Self.text(stmt, 0) else { continue }
            rows.append(
                T3Thread(
                    id: id,
                    projectId: Self.text(stmt, 1) ?? "",
                    title: Self.text(stmt, 2) ?? "Untitled",
                    branch: Self.text(stmt, 3),
                    worktreePath: Self.text(stmt, 4),
                    updatedAt: T3Date.parse(Self.text(stmt, 5)),
                    pendingApprovalCount: Int(sqlite3_column_int(stmt, 6)),
                    pendingUserInputCount: Int(sqlite3_column_int(stmt, 7)),
                    hasActionablePlan: sqlite3_column_int(stmt, 8) != 0,
                    settledAt: T3Date.parse(Self.text(stmt, 9)),
                    settledOverride: Self.text(stmt, 10),
                    snoozedUntil: T3Date.parse(Self.text(stmt, 11))
                )
            )
        }
        return rows
    }

    private static func text(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }
}

// MARK: - Store

final class T3ThreadStore: ObservableObject {
    static let shared = T3ThreadStore()

    /// Active (non-archived, non-deleted) threads, newest activity first.
    @Published private(set) var threads: [T3Thread] = []
    /// False when T3 has never run or its database has gone away.
    @Published private(set) var isAvailable: Bool = false

    /// Fired for transitions worth surfacing. Always delivered on the main queue.
    var onEvents: (([T3ThreadEvent]) -> Void)?

    private let db: T3Database
    private let queue = DispatchQueue(label: "boringNotch.t3ThreadStore", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let interval: TimeInterval
    private let limit: Int32

    // Change detection
    private var lastDataVersion: Int64?
    private var previousStatuses: [String: T3ThreadStatus] = [:]
    private var hasBaseline = false

    init(
        path: String = T3ThreadStore.defaultDatabasePath(),
        interval: TimeInterval = 1.0,
        limit: Int32 = 50
    ) {
        self.db = T3Database(path: path)
        self.interval = interval
        self.limit = limit
    }

    deinit { timer?.cancel() }

    static func defaultDatabasePath() -> String {
        if let override = ProcessInfo.processInfo.environment["T3_STATE_DB"], !override.isEmpty {
            return override
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".t3/userdata/state.sqlite")
            .path
    }

    func start() {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: self.interval, leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
            self?.db.close()
        }
    }

    /// One synchronous poll. Exposed for tests and for the verification harness.
    func pollOnce() { queue.sync { tick() } }

    // MARK: - Poll

    private func tick() {
        guard db.openIfNeeded() else {
            // T3 not installed yet, or DB removed mid-run. Reset and keep polling.
            db.close()
            lastDataVersion = nil
            publish(threads: [], available: false, events: [])
            return
        }

        // Fast path: nothing has been committed since the last read.
        let version = db.dataVersion()
        if let version, let lastDataVersion, version == lastDataVersion, hasBaseline {
            return
        }

        guard let rows = db.fetchThreads(limit: limit) else {
            // Schema drift or a transient error — drop the handle and retry next tick.
            db.close()
            lastDataVersion = nil
            publish(threads: [], available: false, events: [])
            return
        }

        lastDataVersion = version
        let events = diff(rows)
        publish(threads: rows, available: true, events: events)
    }

    private func diff(_ rows: [T3Thread]) -> [T3ThreadEvent] {
        var events: [T3ThreadEvent] = []
        var statuses: [String: T3ThreadStatus] = [:]

        for thread in rows {
            let status = thread.status
            statuses[thread.id] = status

            // Seed silently on first load, otherwise every existing thread notifies at launch.
            guard hasBaseline, let previous = previousStatuses[thread.id], previous != status else {
                continue
            }
            guard !thread.isSnoozed else { continue }

            if status.isBlocking {
                events.append(.blocked(thread, status))
            } else if status == .settled && previous == .working {
                events.append(.finished(thread))
            }
        }

        previousStatuses = statuses
        hasBaseline = true
        return events
    }

    private func publish(threads: [T3Thread], available: Bool, events: [T3ThreadEvent]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.threads != threads { self.threads = threads }
            if self.isAvailable != available { self.isAvailable = available }
            if !events.isEmpty { self.onEvents?(events) }
        }
    }
}
