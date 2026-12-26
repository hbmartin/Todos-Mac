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
                        if sqlite3_column_type(statement, $0) == SQLITE_BLOB {
                            guard sqlite3_column_bytes(statement, $0) == 16,
                                let bytes = sqlite3_column_blob(statement, $0)
                            else { return "" }
                            return UUID(uuid: bytes.loadUnaligned(as: uuid_t.self)).uuidString
                        }
                        return sqlite3_column_text(statement, $0).map { String(cString: $0) } ?? ""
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
        list = try table(["ZREMCDLIST", "ZREMCDBASELIST", "ZLIST"], ["Z_PK"])
        for column in ["ZCKIDENTIFIER", "ZIDENTIFIER", "ZEXTERNALIDENTIFIER"]
        where tables[reminder]?.contains(column) == true && tables[list]?.contains(column) == true {
            var hasRows = false
            var verified = false
            for (name, isList) in [(reminder, false), (list, true)] {
                let active = tables[name]?.contains("ZMARKEDFORDELETION") == true
                    ? "coalesce(ZMARKEDFORDELETION, 0) = 0" : "1"
                let samples = try db.query(
                    "SELECT \(column) FROM \(name) WHERE \(active) AND \(column) IS NOT NULL LIMIT 32")
                if !hasRows {
                    hasRows = try !db.query("SELECT 1 FROM \(name) WHERE \(active) LIMIT 1").isEmpty
                }
                if samples.contains(where: { !$0[0].isEmpty && resolves($0[0], isList) }) {
                    verified = true
                    break
                }
            }
            if verified || !hasRows {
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
    private var sources: [URL: DispatchSourceFileSystemObject] = [:]
    var probes: [SchemaProbe] = []
    var diagnostics = ""
    var mode = "EventKit-only — waiting for access"
    var directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Group Containers/group.com.apple.reminders/Container_v1/Stores")

    // macOS exposes no Full Disk Access authorization API. Only offer it
    // for a permission failure, not for missing stores or unsupported schemas.
    var diskAccessDenied: Bool {
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            return false
        } catch {
            return (error as? CocoaError)?.code == .fileReadNoPermission
        }
    }

    func stop() {
        sources.values.forEach { $0.cancel() }
        sources.removeAll()
        probes.removeAll()
        mode = "EventKit-only — waiting for access"
        diagnostics = ""
    }

    func start(gateway: RemindersGateway, wake: @escaping () -> Void) {
        stop()
        guard gateway.authorized else { return }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("Data-") && $0.pathExtension == "sqlite" }
            guard !files.isEmpty else { throw ProbeFailure("No Reminders stores found") }
            var failures = [String]()
            for file in files {
                do {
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
                    sources[file] = source
                    probes.append(probe)
                    source.resume()
                } catch {
                    failures.append(file.lastPathComponent + ": " + error.localizedDescription)
                }
            }
            diagnostics = (failures + probes.map(\.diagnostics)).joined(separator: "\n")
            updateMode()
        } catch { fallback(error) }
    }

    func disable(_ probe: SchemaProbe, error: Error) {
        sources.removeValue(forKey: probe.url)?.cancel()
        probes.removeAll { $0.url == probe.url }
        diagnostics = probe.url.lastPathComponent + ": " + error.localizedDescription + "\n" + diagnostics
        updateMode()
    }

    private func updateMode() {
        mode = probes.isEmpty
            ? "EventKit-only — " + String(diagnostics.prefix { !$0.isNewline })
            : "Transaction watching"
    }

    func fallback(_ error: Error) {
        sources.values.forEach { $0.cancel() }
        sources.removeAll()
        probes.removeAll()
        diagnostics = error.localizedDescription
        mode = "EventKit-only — " + String(diagnostics.prefix { !$0.isNewline })
    }
}
