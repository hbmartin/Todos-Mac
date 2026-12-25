import Foundation
import SQLite3

struct ProbeFailure: LocalizedError {
    var errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

private final class Database {
    var db: OpaquePointer?
    init(_ url: URL) throws {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw ProbeFailure("Cannot read \(url.lastPathComponent). Check Full Disk Access.")
        }
        sqlite3_busy_timeout(db, 150)
    }
    deinit { sqlite3_close(db) }

    func query(_ sql: String) throws -> [[String]] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw ProbeFailure(String(cString: sqlite3_errmsg(db)))
        }
        var rows = [[String]]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                rows.append(
                    (0..<sqlite3_column_count(statement)).map {
                        sqlite3_column_text(statement, $0).map { String(cString: $0) } ?? ""
                    })
            case SQLITE_DONE: return rows
            default: throw ProbeFailure(String(cString: sqlite3_errmsg(db)))
            }
        }
    }
}

struct SchemaProbe {
    let url: URL
    let transaction: String
    let change: String
    let reminder: String
    let list: String
    let identifier: String
    let diagnostics: String

    init(url: URL, resolves: (String, Bool) -> Bool) throws {
        self.url = url
        let db = try Database(url)
        let rows = try db.query(
            """
            SELECT upper(m.name), upper(p.name) FROM sqlite_master m, pragma_table_info(m.name) p
            WHERE m.type = 'table' ORDER BY m.name
            """)
        let tables = Dictionary(grouping: rows, by: { $0[0] }).mapValues { $0.map { $0[1] } }
        let summary = tables.keys.sorted().map { "\($0) \(tables[$0]!.joined(separator: ", "))" }.joined(
            separator: "\n")
        diagnostics = url.lastPathComponent + "\n" + summary
        func table(_ candidates: [String], _ columns: Set<String>) throws -> String {
            guard let name = candidates.first(where: { columns.isSubset(of: tables[$0] ?? []) }) else {
                throw ProbeFailure("Unknown \(candidates[0]) schema\n" + summary)
            }
            return name
        }
        transaction = try table(["ATRANSACTION", "ZATRANSACTION"], ["Z_PK"])
        change = try table(["ACHANGE", "ZACHANGE"], ["ZTRANSACTIONID", "ZENTITYPK"])
        reminder = try table(["ZREMCDREMINDER", "ZREMINDER", "ZREMCDOBJECT"], ["Z_PK"])
        list = try table(["ZREMCDLIST", "ZLIST"], ["Z_PK"])
        for column in ["ZCKIDENTIFIER", "ZIDENTIFIER", "ZEXTERNALIDENTIFIER"]
        where tables[reminder]?.contains(column) == true && tables[list]?.contains(column) == true {
            var valid = true
            for (name, isList) in [(reminder, false), (list, true)] {
                let samples = try db.query("SELECT \(column) FROM \(name) WHERE \(column) IS NOT NULL LIMIT 3")
                if samples.isEmpty || !samples.allSatisfy({ resolves($0[0], isList) }) { valid = false }
            }
            if valid {
                identifier = column
                return
            }
        }
        throw ProbeFailure("No identifier verified through EventKit\n" + summary)
    }

    struct Batch {
        var mark: Int64
        var rowKeys: [String: String] = [:]
        var changed: Set<String> = []
    }

    func read(after mark: Int64) throws -> Batch {
        let db = try Database(url)
        _ = try db.query("BEGIN")
        defer { _ = try? db.query("ROLLBACK") }
        let high = try db.query("SELECT coalesce(max(Z_PK),0) FROM \(transaction)")[0][0]
        guard let limit = Int64(high), limit >= mark else { throw ProbeFailure("History was reset") }
        var batch = Batch(mark: limit)
        guard limit > mark else { return batch }
        let rows = try db.query(
            """
            SELECT c.ZENTITYPK, r.\(identifier), l.\(identifier)
            FROM \(change) c LEFT JOIN \(reminder) r ON r.Z_PK=c.ZENTITYPK
            LEFT JOIN \(list) l ON l.Z_PK=c.ZENTITYPK
            WHERE c.ZTRANSACTIONID > \(mark) AND c.ZTRANSACTIONID <= \(limit)
            """)
        for row in rows {
            let key = url.lastPathComponent + "/" + row[0]
            batch.changed.insert(key)
            for value in row.dropFirst() where !value.isEmpty { batch.rowKeys[value] = key }
        }
        return batch
    }
}

@MainActor final class ReminderStoreWatcher {
    var sources: [DispatchSourceFileSystemObject] = []
    var probes: [SchemaProbe] = []
    var diagnostics = ""
    var mode = "EventKit-only — waiting for access"
    var directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Group Containers/group.com.apple.reminders/Container_v1/Stores")

    func start(gateway: RemindersGateway, wake: @escaping () -> Void) {
        sources.forEach { $0.cancel() }
        sources.removeAll()
        probes.removeAll()
        do {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("Data-") && $0.pathExtension == "sqlite" }
            guard !files.isEmpty else { throw ProbeFailure("No Reminders stores found") }
            for file in files {
                let probe = try SchemaProbe(url: file, resolves: gateway.resolves)
                let fd = open(file.path + "-wal", O_EVTONLY)
                guard fd >= 0 else { throw ProbeFailure("Cannot watch WAL\n" + probe.diagnostics) }
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd,
                    eventMask: [.write, .extend, .delete, .rename, .revoke], queue: .main)
                source.setCancelHandler { close(fd) }
                source.setEventHandler { [weak self, weak gateway] in
                    if let gateway, !source.data.intersection([.delete, .rename, .revoke]).isEmpty {
                        self?.start(gateway: gateway, wake: wake)
                    }
                    wake()
                }
                sources.append(source)
                probes.append(probe)
                source.resume()
            }
            mode = "Transaction watching"
            diagnostics = probes.map(\.diagnostics).joined(separator: "\n")
        } catch { fallback(error) }
    }

    func fallback(_ error: Error) {
        sources.forEach { $0.cancel() }
        sources.removeAll()
        probes.removeAll()
        diagnostics = error.localizedDescription
        mode = "EventKit-only — " + String(diagnostics.prefix { !$0.isNewline })
    }
}
