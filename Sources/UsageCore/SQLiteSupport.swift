import Foundation
import SQLite3

final class SQLiteConnection {
    let handle: OpaquePointer

    init(handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        sqlite3_close(handle)
    }

    static func openCache(at url: URL) throws -> SQLiteConnection {
        try open(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX)
    }

    /// Live application databases are opened read-only. Do not use immutable=1:
    /// that can hide uncheckpointed WAL rows and can return stale data.
    static func openReadOnly(at url: URL) throws -> SQLiteConnection {
        let fileURL = url.standardizedFileURL
        guard fileURL.isFileURL else { throw SQLiteFailure.open(fileURL, "not a file URL") }

        var database: OpaquePointer?
        let code = sqlite3_open_v2(
            fileURL.path,
            &database,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard code == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite open failed"
            if let database { sqlite3_close(database) }
            throw SQLiteFailure.open(fileURL, message)
        }
        let connection = SQLiteConnection(handle: database)
        try connection.execute("PRAGMA query_only = ON")
        try connection.busyTimeout(milliseconds: 1_000)
        return connection
    }

    private static func open(url: URL, flags: Int32) throws -> SQLiteConnection {
        var database: OpaquePointer?
        let code = sqlite3_open_v2(url.standardizedFileURL.path, &database, flags, nil)
        guard code == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite open failed"
            if let database { sqlite3_close(database) }
            throw SQLiteFailure.open(url, message)
        }
        let connection = SQLiteConnection(handle: database)
        try connection.busyTimeout(milliseconds: 1_000)
        return connection
    }

    func busyTimeout(milliseconds: Int32) throws {
        try check(sqlite3_busy_timeout(handle, milliseconds), sql: "busy_timeout")
    }

    func execute(_ sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(handle, sql, nil, nil, &errorMessage)
        if code != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(errorMessage)
            throw SQLiteFailure.statement(code: code, sql: sql, message: message)
        }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else {
            throw SQLiteFailure.statement(
                code: code,
                sql: sql,
                message: String(cString: sqlite3_errmsg(handle))
            )
        }
        return SQLiteStatement(connection: self, statement: statement, sql: sql)
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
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

    func tableExists(_ table: String) throws -> Bool {
        let statement = try prepare(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1)"
        )
        try statement.bind(table, at: 1)
        return try statement.step() && statement.int64(at: 0) != 0
    }

    func columns(in table: String) throws -> Set<String> {
        let statement = try prepare("PRAGMA table_info(\(quoteIdentifier(table)))")
        var result: Set<String> = []
        while try statement.step() {
            result.insert(statement.string(at: 1) ?? "")
        }
        return result
    }

    func check(_ code: Int32, sql: String) throws {
        guard code == SQLITE_OK else {
            throw SQLiteFailure.statement(
                code: code,
                sql: sql,
                message: String(cString: sqlite3_errmsg(handle))
            )
        }
    }

    func quoteIdentifier(_ name: String) -> String {
        "\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
}

final class SQLiteStatement {
    private unowned let connection: SQLiteConnection
    private let statement: OpaquePointer
    private let sql: String

    init(connection: SQLiteConnection, statement: OpaquePointer, sql: String) {
        self.connection = connection
        self.statement = statement
        self.sql = sql
    }

    deinit {
        sqlite3_finalize(statement)
    }

    func bind(_ value: String, at index: Int32) throws {
        let code = sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
        try check(code)
    }

    func bind(_ value: Int64, at index: Int32) throws {
        try check(sqlite3_bind_int64(statement, index, value))
    }

    func bind(_ value: Int, at index: Int32) throws {
        try bind(Int64(value), at: index)
    }

    func bind(_ value: Double, at index: Int32) throws {
        try check(sqlite3_bind_double(statement, index, value))
    }

    func bindNull(at index: Int32) throws {
        try check(sqlite3_bind_null(statement, index))
    }

    func bind(_ value: Int64?, at index: Int32) throws {
        if let value { try bind(value, at: index) } else { try bindNull(at: index) }
    }

    func bind(_ value: Double?, at index: Int32) throws {
        if let value { try bind(value, at: index) } else { try bindNull(at: index) }
    }

    func bind(_ value: String?, at index: Int32) throws {
        if let value { try bind(value, at: index) } else { try bindNull(at: index) }
    }

    @discardableResult
    func step() throws -> Bool {
        let code = sqlite3_step(statement)
        switch code {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            throw SQLiteFailure.statement(
                code: code,
                sql: sql,
                message: String(cString: sqlite3_errmsg(connection.handle))
            )
        }
    }

    func reset() throws {
        try check(sqlite3_reset(statement))
        try check(sqlite3_clear_bindings(statement))
    }

    func int64(at index: Int32) -> Int64 {
        sqlite3_column_int64(statement, index)
    }

    func optionalInt64(at index: Int32) -> Int64? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(statement, index)
    }

    func double(at index: Int32) -> Double {
        sqlite3_column_double(statement, index)
    }

    func optionalDouble(at index: Int32) -> Double? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(statement, index)
    }

    func string(at index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let pointer = sqlite3_column_text(statement, index) else {
            return nil
        }
        return String(cString: pointer)
    }

    func check(_ code: Int32) throws {
        guard code == SQLITE_OK else {
            throw SQLiteFailure.statement(
                code: code,
                sql: sql,
                message: String(cString: sqlite3_errmsg(connection.handle))
            )
        }
    }
}

enum SQLiteFailure: Error, CustomStringConvertible {
    case open(URL, String)
    case statement(code: Int32, sql: String, message: String)

    var description: String {
        switch self {
        case let .open(url, message):
            return "Open SQLite \(url.path): \(message)"
        case let .statement(code, sql, message):
            return "SQLite \(code): \(message) [\(sql.prefix(180))]"
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
