import Foundation
import SQLite3

/// A failure reported by SQLite, or a schema this build cannot use.
enum SQLiteError: LocalizedError, CustomStringConvertible {
    /// `code` is SQLite's primary result code (`SQLITE_CORRUPT`, `SQLITE_BUSY`, ...).
    case sqlite(code: Int32, message: String)
    /// The file's `user_version` is newer than the migrations this build knows.
    case newerSchema(found: Int, supported: Int)
    /// The file's `user_version` is negative, which no migration produces: it is not our file.
    case invalidSchemaVersion(Int)

    var code: Int32? {
        if case .sqlite(let code, _) = self { return code }
        return nil
    }

    /// The file is not a database or is damaged, as opposed to busy, read-only, or out of space.
    var isCorruption: Bool {
        code == SQLITE_CORRUPT || code == SQLITE_NOTADB
    }

    var description: String {
        switch self {
        case .sqlite(let code, let message): return "SQLite error \(code): \(message)"
        case .newerSchema(let found, let supported): return "Schema version \(found) is newer than \(supported)"
        case .invalidSchemaVersion(let found): return "Schema version \(found) is not valid"
        }
    }

    var errorDescription: String? { description }
}

/// A value bound to a statement parameter.
enum SQLiteValue: Equatable {
    case integer(Int64)
    case real(Double)
    case text(String)
    case null
}

extension SQLiteValue: ExpressibleByIntegerLiteral, ExpressibleByStringLiteral, ExpressibleByNilLiteral {
    init(integerLiteral value: Int64) { self = .integer(value) }
    init(stringLiteral value: String) { self = .text(value) }
    init(nilLiteral: ()) { self = .null }

    static func int(_ value: Int) -> SQLiteValue { .integer(Int64(value)) }
    static func optionalInteger(_ value: Int64?) -> SQLiteValue { value.map { .integer($0) } ?? .null }
}

/// A prepared statement. Not thread-safe: use it on the queue that owns its database.
final class SQLiteStatement {
    private let handle: OpaquePointer
    /// Kept alive until the statement is finalized: SQLite closes a connection only after its last
    /// statement, and a busy handler (`waitWhileBusy`) points at this object.
    private let owner: SQLiteDatabase
    private var database: OpaquePointer { owner.handle }

    fileprivate init(handle: OpaquePointer, owner: SQLiteDatabase) {
        self.handle = handle
        self.owner = owner
    }

    deinit {
        sqlite3_finalize(handle)
    }

    /// Resets the statement and binds `values` to its parameters in order (`?1`, `?2`, ...).
    func bind(_ values: [SQLiteValue]) throws {
        sqlite3_reset(handle)
        sqlite3_clear_bindings(handle)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .integer(let number): result = sqlite3_bind_int64(handle, index, number)
            case .real(let number): result = sqlite3_bind_double(handle, index, number)
            case .text(let string): result = sqlite3_bind_text(handle, index, string, -1, sqliteTransient)
            case .null: result = sqlite3_bind_null(handle, index)
            }
            guard result == SQLITE_OK else { throw SQLiteDatabase.error(result, database) }
        }
    }

    /// Runs the statement to its next row. Returns false when it has finished.
    func step() throws -> Bool {
        let result = sqlite3_step(handle)
        switch result {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw SQLiteDatabase.error(result, database)
        }
    }

    func isNull(_ column: Int32) -> Bool {
        sqlite3_column_type(handle, column) == SQLITE_NULL
    }

    func int64(_ column: Int32) -> Int64 {
        sqlite3_column_int64(handle, column)
    }

    func optionalInt64(_ column: Int32) -> Int64? {
        isNull(column) ? nil : int64(column)
    }

    func double(_ column: Int32) -> Double {
        sqlite3_column_double(handle, column)
    }

    func text(_ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(handle, column) else { return nil }
        return String(cString: pointer)
    }
}

/// A connection to one SQLite file on the system library. Not thread-safe: open and use it on one
/// serial queue.
final class SQLiteDatabase {
    fileprivate let handle: OpaquePointer
    /// See `waitWhileBusy(until:)`.
    private var busyDeadline: TimeInterval = 0

    /// Opens or creates the database at `path` (`":memory:"` for a private in-memory database).
    /// Opening does not read the file; a file that is not a database fails on the first statement.
    init(path: String) throws {
        var connection: OpaquePointer?
        let result = sqlite3_open_v2(path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard result == SQLITE_OK, let connection else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
            sqlite3_close_v2(connection)
            throw SQLiteError.sqlite(code: result & 0xFF, message: message)
        }
        handle = connection
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    fileprivate static func error(_ result: Int32, _ database: OpaquePointer) -> SQLiteError {
        .sqlite(code: result & 0xFF, message: String(cString: sqlite3_errmsg(database)))
    }

    /// Runs one or more statements that take no parameters.
    func execute(_ sql: String) throws {
        let result = sqlite3_exec(handle, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw Self.error(result, handle) }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            throw Self.error(result, handle)
        }
        return SQLiteStatement(handle: statement, owner: self)
    }

    /// Runs a statement that returns no rows and returns the number of rows it changed.
    @discardableResult
    func run(_ sql: String, _ values: [SQLiteValue] = []) throws -> Int {
        let statement = try prepare(sql)
        try statement.bind(values)
        while try statement.step() {}
        return Int(sqlite3_changes(handle))
    }

    /// Runs a query and maps each row.
    func query<Row>(_ sql: String, _ values: [SQLiteValue] = [], row: (SQLiteStatement) throws -> Row) throws -> [Row] {
        let statement = try prepare(sql)
        try statement.bind(values)
        var rows: [Row] = []
        while try statement.step() {
            rows.append(try row(statement))
        }
        return rows
    }

    /// The first column of the first row, or nil when there is no row or it is NULL.
    func scalarInt64(_ sql: String, _ values: [SQLiteValue] = []) throws -> Int64? {
        let statement = try prepare(sql)
        try statement.bind(values)
        guard try statement.step() else { return nil }
        return statement.optionalInt64(0)
    }

    var lastInsertRowID: Int64 {
        sqlite3_last_insert_rowid(handle)
    }

    /// Runs `body` in one write transaction, rolled back if it throws.
    func transaction<Result>(_ body: () throws -> Result) throws -> Result {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func userVersion() throws -> Int {
        Int(try scalarInt64("PRAGMA user_version") ?? 0)
    }

    /// Brings the schema up to `migrations.count`: migration `n` (0-based) moves `user_version`
    /// from `n` to `n + 1`. The version is read and every step applied under one write lock, so a
    /// second process opening the same new file waits and then finds it migrated instead of
    /// creating the tables again. Throws `newerSchema` for a file written by a newer build, and
    /// `invalidSchemaVersion` for a negative version, without changing either.
    func migrate(_ migrations: [(SQLiteDatabase) throws -> Void]) throws {
        try transaction {
            let current = try userVersion()
            guard current >= 0 else {
                throw SQLiteError.invalidSchemaVersion(current)
            }
            guard current <= migrations.count else {
                throw SQLiteError.newerSchema(found: current, supported: migrations.count)
            }
            for version in current..<migrations.count {
                try migrations[version](self)
                try execute("PRAGMA user_version = \(version + 1)")
            }
        }
    }

    /// Makes every wait on a locked database end at `deadline`, a `ProcessInfo.systemUptime` value
    /// (it never goes back like the wall clock), however many statements wait, in place of
    /// `busy_timeout`'s fresh wait per statement. Setting `PRAGMA busy_timeout` replaces it.
    func waitWhileBusy(until deadline: TimeInterval) {
        busyDeadline = deadline
        sqlite3_busy_handler(handle, { context, _ in
            guard let context else { return 0 }
            let database = Unmanaged<SQLiteDatabase>.fromOpaque(context).takeUnretainedValue()
            let remaining = database.busyDeadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return 0 }
            usleep(useconds_t(min(remaining, 0.005) * 1_000_000))
            // No new attempt once the deadline has passed during the sleep.
            return ProcessInfo.processInfo.systemUptime < database.busyDeadline ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    /// Switches to write-ahead logging, so readers never wait for the writer. Returns false when
    /// SQLite kept another journal mode (an in-memory database stays in "memory" mode).
    @discardableResult
    func enableWriteAheadLog() throws -> Bool {
        let mode = try query("PRAGMA journal_mode = WAL") { $0.text(0) }.first ?? nil
        return mode?.lowercased() == "wal"
    }
}

/// Tells SQLite to copy bound text, since the Swift string's buffer does not outlive the call.
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
