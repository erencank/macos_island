import Darwin
import Foundation
import SQLite3

/// Reads macOS Notification Center's `db2/db` SQLite store in read-only mode and emits newly delivered records.
public final class NotificationDatabaseMonitor {
    private struct CategoryKey: Hashable {
        let bundleID: String
        let categoryID: String
    }

    private struct FileStamp: Equatable {
        let inode: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64

        static func capture(path: String) -> FileStamp? {
            var st = stat()
            guard Darwin.lstat(path, &st) == 0 else { return nil }
            return FileStamp(
                inode: UInt64(st.st_ino),
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                size: st.st_size
            )
        }
    }

    public var onRecordsReceived: (([DatabaseNotificationRecord]) -> Void)?

    private let databaseURL: URL
    private let stateQueue = DispatchQueue(label: "com.island.notification-db-monitor", qos: .userInitiated)
    private var seenKeys = Set<String>()
    private var categoryCache: [CategoryKey: [NotificationCategoryAction]] = [:]
    private var isRunning = false
    private var directorySource: DispatchSourceFileSystemObject?
    private var walSource: DispatchSourceFileSystemObject?
    private var directoryFD: Int32 = -1
    private var walFD: Int32 = -1
    private var debounceWorkItem: DispatchWorkItem?
    private var fallbackTimer: DispatchSourceTimer?
    private var lastDBStamp: FileStamp?
    private var lastWALStamp: FileStamp?
    private var lastSeenRecID: Int64 = 0
    private var lastKnownRowCount: Int64 = 0
    internal var openConnectionCountForTesting: Int = 0

    public init(databaseURL: URL = FullDiskAccessManager.notificationDatabaseURL()) {
        self.databaseURL = databaseURL
    }

    deinit {
        stop()
    }

    public func start() {
        stateQueue.sync {
            stopLocked()
            guard FullDiskAccessManager.hasAccess(to: databaseURL) else {
                IslandLogger.permissions.info("NotificationDatabaseMonitor waiting for Full Disk Access")
                return
            }
            isRunning = true
            initializeWatermarkAndCategoriesLocked()
            startFileWatchersLocked()
            startFallbackTimerLocked()
        }
    }

    public func stop() {
        stateQueue.sync {
            stopLocked()
        }
    }

    /// Reads all records strictly newer than the last seen `rec_id` watermark.
    @discardableResult
    public func fetchNewRecords() -> [DatabaseNotificationRecord] {
        stateQueue.sync {
            fetchNewRecordsLocked()
        }
    }

    /// Formats recent notification records and category definitions for diagnostics.
    public func dumpRecentRecords(limit: Int = 20) -> String {
        guard FullDiskAccessManager.hasAccess(to: databaseURL) else {
            return "Full Disk Access is not granted for \(databaseURL.path)"
        }
        guard let db = openReadOnlyConnection() else {
            return "Unable to open database at \(databaseURL.path)"
        }
        defer { sqlite3_close(db) }

        let categories = loadCategories(from: db)
        let sql = """
            SELECT r.rec_id, a.identifier, r.delivered_date, r.presented, r.style, r.data
            FROM record r
            JOIN app a ON r.app_id = a.app_id
            ORDER BY r.rec_id DESC
            LIMIT ?;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return "Failed to prepare query"
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        let formatter = ISO8601DateFormatter()
        var sections: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let recID = sqlite3_column_int64(stmt, 0)
            let appIdent = columnString(stmt, index: 1) ?? "unknown"
            let deliveredRaw = sqlite3_column_double(stmt, 2)
            let presented = sqlite3_column_int(stmt, 3)
            let style = sqlite3_column_int(stmt, 4)
            let deliveredDate = Date(timeIntervalSinceReferenceDate: deliveredRaw)

            var lines: [String] = [
                "=== \(appIdent) (rec_id=\(recID), delivered=\(formatter.string(from: deliveredDate)), presented=\(presented), style=\(style)) ==="
            ]
            if let blob = columnData(stmt, index: 5),
               let plist = try? PropertyListSerialization.propertyList(from: blob, options: [], format: nil) as? [String: Any] {
                let req = plist["req"] as? [String: Any] ?? [:]
                let bundleID = (plist["app"] as? String) ?? appIdent
                let categoryID = req["cate"] as? String
                lines.append("  app: \(bundleID)")
                if let iden = req["iden"] as? String { lines.append("  req.iden: \(iden)") }
                if let thre = req["thre"] as? String { lines.append("  req.thre: \(thre)") }
                if let categoryID { lines.append("  req.cate: \(categoryID)") }
                if let unct = req["unct"] as? String { lines.append("  req.unct: \(unct)") }
                if let unccData = req["uncc"] as? Data,
                   let senderHandle = Self.decodeCommunicationSenderPhoneHandle(from: unccData) {
                    lines.append("  uncc.senderHandle: \(senderHandle)")
                }
                if let titl = req["titl"] as? String { lines.append("  req.titl: \(titl)") }
                if let subt = req["subt"] as? String { lines.append("  req.subt: \(subt)") }
                if let body = req["body"] as? String { lines.append("  req.body: \(body)") }
                if let categoryID {
                    let actions = categories[CategoryKey(bundleID: bundleID.lowercased(), categoryID: categoryID)] ?? []
                    let rendered = actions.map { "\($0.id)(\($0.title), textInput=\($0.isTextInput))" }.joined(separator: ", ")
                    lines.append("  categoryActions: [\(rendered)]")
                }
            } else {
                lines.append("  <unable to decode plist>")
            }
            sections.append(lines.joined(separator: "\n"))
        }

        return sections.isEmpty ? "No records in \(databaseURL.path)" : sections.joined(separator: "\n\n")
    }

    // MARK: - Private

    private func stopLocked() {
        isRunning = false
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        fallbackTimer?.cancel()
        fallbackTimer = nil
        directorySource?.cancel()
        directorySource = nil
        walSource?.cancel()
        walSource = nil
        if directoryFD >= 0 {
            Darwin.close(directoryFD)
            directoryFD = -1
        }
        if walFD >= 0 {
            Darwin.close(walFD)
            walFD = -1
        }
    }

    private func openReadOnlyConnection() -> OpaquePointer? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let status = sqlite3_open_v2(databaseURL.path, &db, flags, nil)
        guard status == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        openConnectionCountForTesting += 1
        sqlite3_busy_timeout(db, 200)
        return db
    }

    private func recordKey(recID: Int64, uuidData: Data?, deliveredDate: Double) -> String {
        if let uuidData, !uuidData.isEmpty {
            return uuidData.map { String(format: "%02x", $0) }.joined()
        }
        return "rec-\(recID)-\(deliveredDate)"
    }

    private func initializeWatermarkAndCategoriesLocked() {
        lastDBStamp = FileStamp.capture(path: databaseURL.path)
        lastWALStamp = FileStamp.capture(path: databaseURL.path + "-wal")
        lastSeenRecID = 0
        lastKnownRowCount = 0

        guard let db = openReadOnlyConnection() else { return }
        defer { sqlite3_close(db) }

        categoryCache = loadCategories(from: db)
        seenKeys.removeAll()

        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT rec_id, uuid, delivered_date FROM record;", -1, &stmt, nil) == SQLITE_OK,
           let stmt {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let recID = sqlite3_column_int64(stmt, 0)
                let uuidData = columnData(stmt, index: 1)
                let deliveredRaw = sqlite3_column_double(stmt, 2)
                seenKeys.insert(recordKey(recID: recID, uuidData: uuidData, deliveredDate: deliveredRaw))
                lastSeenRecID = max(lastSeenRecID, recID)
                lastKnownRowCount += 1
            }
            sqlite3_finalize(stmt)
        }
    }

    private func fetchNewRecordsLocked() -> [DatabaseNotificationRecord] {
        guard let db = openReadOnlyConnection() else { return [] }
        defer { sqlite3_close(db) }

        if categoryCache.isEmpty {
            categoryCache = loadCategories(from: db)
        }

        var rowCount: Int64 = 0
        var maxRecID: Int64 = 0
        var metaStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*), IFNULL(MAX(rec_id), 0) FROM record;", -1, &metaStmt, nil) == SQLITE_OK,
           let metaStmt {
            if sqlite3_step(metaStmt) == SQLITE_ROW {
                rowCount = sqlite3_column_int64(metaStmt, 0)
                maxRecID = sqlite3_column_int64(metaStmt, 1)
            }
            sqlite3_finalize(metaStmt)
        }

        if rowCount == 0 {
            lastSeenRecID = 0
            lastKnownRowCount = 0
            return []
        }

        if maxRecID < lastSeenRecID || rowCount < lastKnownRowCount {
            lastSeenRecID = 0
        }

        let sql = """
            SELECT r.rec_id, r.uuid, a.identifier, r.delivered_date, r.data
            FROM record r
            JOIN app a ON r.app_id = a.app_id
            WHERE r.rec_id > ?
            ORDER BY r.delivered_date ASC, r.rec_id ASC;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, lastSeenRecID)

        var results: [DatabaseNotificationRecord] = []
        var reloadedCategories = false

        while sqlite3_step(stmt) == SQLITE_ROW {
            let recID = sqlite3_column_int64(stmt, 0)
            lastSeenRecID = max(lastSeenRecID, recID)
            let uuidData = columnData(stmt, index: 1)
            let appIdentifier = columnString(stmt, index: 2) ?? ""
            let deliveredRaw = sqlite3_column_double(stmt, 3)

            let key = recordKey(recID: recID, uuidData: uuidData, deliveredDate: deliveredRaw)
            guard !seenKeys.contains(key) else { continue }
            seenKeys.insert(key)

            let deliveredDate = Date(timeIntervalSinceReferenceDate: deliveredRaw)

            guard let blob = columnData(stmt, index: 4),
                  let plist = try? PropertyListSerialization.propertyList(from: blob, options: [], format: nil) as? [String: Any] else {
                continue
            }

            let req = plist["req"] as? [String: Any] ?? [:]
            let bundleID = (plist["app"] as? String) ?? appIdentifier
            guard !bundleID.isEmpty else { continue }

            let categoryID = req["cate"] as? String
            var actions: [NotificationCategoryAction] = []
            if let categoryID {
                let categoryKey = CategoryKey(bundleID: bundleID.lowercased(), categoryID: categoryID)
                if let cached = categoryCache[categoryKey] {
                    actions = cached
                } else if !reloadedCategories {
                    reloadedCategories = true
                    categoryCache = loadCategories(from: db)
                    actions = categoryCache[categoryKey] ?? []
                }
            }

            let contentType = req["unct"] as? String
            let senderHandle = (req["uncc"] as? Data).flatMap(Self.decodeCommunicationSenderPhoneHandle(from:))

            let record = DatabaseNotificationRecord(
                recID: recID,
                uuid: key,
                bundleID: bundleID,
                deliveredDate: deliveredDate,
                identifier: req["iden"] as? String,
                threadIdentifier: req["thre"] as? String,
                categoryIdentifier: categoryID,
                contentType: contentType,
                senderHandle: senderHandle,
                title: req["titl"] as? String,
                subtitle: req["subt"] as? String,
                body: req["body"] as? String,
                canReply: actions.contains(where: \.isTextInput),
                categoryActions: actions
            )
            results.append(record)
        }

        lastKnownRowCount = rowCount
        return results
    }

    static func decodeCommunicationSenderPhoneHandle(from unccData: Data) -> String? {
        guard let rootPlist = try? PropertyListSerialization.propertyList(from: unccData, options: [], format: nil) as? [String: Any],
              let objects = rootPlist["$objects"] as? [Any],
              let top = rootPlist["$top"] as? [String: Any],
              let rootIndex = uidIndex(from: top["root"]),
              objects.indices.contains(rootIndex),
              let contextDict = objects[rootIndex] as? [String: Any],
              let senderIndex = uidIndex(from: contextDict["sender"]),
              objects.indices.contains(senderIndex),
              let senderDict = objects[senderIndex] as? [String: Any],
              (senderDict["handleType"] as? Int) == 2,
              let handleIndex = uidIndex(from: senderDict["handle"]),
              objects.indices.contains(handleIndex),
              let rawHandle = objects[handleIndex] as? String else {
            return nil
        }

        let trimmed = rawHandle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func uidIndex(from value: Any?) -> Int? {
        guard let value else { return nil }
        if let intVal = value as? Int {
            return intVal
        }
        let desc = String(describing: value)
        guard let marker = desc.range(of: "value = ") else { return nil }
        let suffix = desc[marker.upperBound...]
        let digits = suffix.prefix { $0.isNumber }
        return digits.isEmpty ? nil : Int(digits)
    }

    private func loadCategories(from db: OpaquePointer) -> [CategoryKey: [NotificationCategoryAction]] {
        let sql = """
            SELECT a.identifier, c.categories
            FROM categories c
            JOIN app a ON c.app_id = a.app_id;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return [:]
        }
        defer { sqlite3_finalize(stmt) }

        var cache: [CategoryKey: [NotificationCategoryAction]] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let bundleID = columnString(stmt, index: 0)?.lowercased(),
                  let blob = columnData(stmt, index: 1),
                  let categoryList = try? PropertyListSerialization.propertyList(from: blob, options: [], format: nil) as? [[String: Any]] else {
                continue
            }

            for catDict in categoryList {
                guard let catID = catDict["id"] as? String else { continue }
                let acts = catDict["acts"] as? [[String: Any]] ?? []
                let parsedActions: [NotificationCategoryAction] = acts.compactMap { act in
                    guard let actionID = act["id"] as? String else { return nil }
                    let title = act["ti"] as? String ?? ""
                    let isTextInput = (act["st"] as? Int) == 1
                    return NotificationCategoryAction(id: actionID, title: title, isTextInput: isTextInput)
                }
                cache[CategoryKey(bundleID: bundleID, categoryID: catID)] = parsedActions
            }
        }
        return cache
    }

    private func startFileWatchersLocked() {
        let dirPath = databaseURL.deletingLastPathComponent().path
        let dirFD = Darwin.open(dirPath, O_EVTONLY)
        if dirFD >= 0 {
            directoryFD = dirFD
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFD,
                eventMask: [.write, .extend, .rename],
                queue: stateQueue
            )
            source.setEventHandler { [weak self] in
                self?.scheduleDebouncedFetchLocked()
            }
            source.resume()
            directorySource = source
        }

        attachWalWatcherIfNeededLocked()
    }

    private func attachWalWatcherIfNeededLocked() {
        guard walSource == nil else { return }
        let walPath = databaseURL.path + "-wal"
        let fd = Darwin.open(walPath, O_EVTONLY)
        guard fd >= 0 else { return }
        walFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .delete, .rename],
            queue: stateQueue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = source.data
            if flags.contains(.delete) || flags.contains(.rename) {
                self.walSource?.cancel()
                self.walSource = nil
                if self.walFD >= 0 {
                    Darwin.close(self.walFD)
                    self.walFD = -1
                }
            }
            self.scheduleDebouncedFetchLocked()
        }
        source.resume()
        walSource = source
    }

    private func startFallbackTimerLocked() {
        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        timer.schedule(deadline: .now() + 5.0, repeating: 5.0, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            self.attachWalWatcherIfNeededLocked()
            self.emitNewRecordsLocked()
        }
        timer.resume()
        fallbackTimer = timer
    }

    private func scheduleDebouncedFetchLocked() {
        guard isRunning else { return }
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            self.attachWalWatcherIfNeededLocked()
            self.emitNewRecordsLocked()
        }
        debounceWorkItem = item
        stateQueue.asyncAfter(deadline: .now() + 0.08, execute: item)
    }

    internal func pollIfFilesChangedForTesting() {
        stateQueue.sync {
            emitNewRecordsLocked()
        }
    }

    private func emitNewRecordsLocked() {
        let currentDBStamp = FileStamp.capture(path: databaseURL.path)
        let currentWALStamp = FileStamp.capture(path: databaseURL.path + "-wal")
        if lastDBStamp != nil,
           currentDBStamp == lastDBStamp,
           currentWALStamp == lastWALStamp {
            return
        }
        lastDBStamp = currentDBStamp
        lastWALStamp = currentWALStamp

        let records = fetchNewRecordsLocked()
        guard !records.isEmpty else { return }
        let callback = onRecordsReceived
        Task { @MainActor in
            callback?(records)
        }
    }

    private func columnString(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }

    private func columnData(_ stmt: OpaquePointer, index: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(stmt, index) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return nil }
        return Data(bytes: bytes, count: count)
    }
}
