import AppKit
import Foundation

enum DoubaoWork {
    static let bundleID = "com.work.pc.doubao"
    static let source = "doubao-work"
    static let sessionPrefix = "doubao-work:"
    private static let activityWindow: TimeInterval = 4 * 60 * 60
    private static let logDirectory = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/DoubaoWork/sdk_storage/log")

    struct Event: Equatable {
        enum Phase: Equatable { case started, completed, interrupted, failed, expired }

        let conversation: String
        let turn: Int64
        let phase: Phase
        var model: String? = nil

        var payload: [String: String] {
            let eventName: String
            switch phase {
            case .started: eventName = "UserPromptSubmit"
            case .completed: eventName = "Stop"
            case .interrupted: eventName = "Interrupt"
            case .failed: eventName = "StopFailure"
            case .expired: eventName = "SessionEnd"
            }
            var result = ["session_id": DoubaoWork.sessionPrefix + conversation,
                          "hook_event_name": eventName, "_source": DoubaoWork.source,
                          "_term_bundle": DoubaoWork.bundleID]
            result["model"] = model
            return result
        }

        // These are the sender-side lifecycle records. The renderer also logs
        // resumed receiver-side ends for the same reply, without its turn ID.
        static func parse(_ line: Data.SubSequence) -> Event? {
            guard line.range(of: sessionMarker) != nil || line.range(of: sendingMarker) != nil,
                  let separator = line.range(of: reportMarker) else { return nil }
            let body = line[separator.upperBound...]
            let end = body.range(of: reportTrailer, options: .backwards)?.lowerBound ?? body.endIndex
            guard let report = try? JSONSerialization.jsonObject(with: body[..<end]) as? [String: Any],
                  let name = report["eventName"] as? String,
                  let meta = report["meta"] as? [String: Any],
                  meta["mode_type"] as? String == "work_task",
                  let conversation = meta["conversation_id"] as? String,
                  (6...32).contains(conversation.utf8.count),
                  conversation.utf8.allSatisfy({ (48...57).contains($0) }),
                  let turn = (meta["query_send_timestamp"] as? NSNumber)?.int64Value, turn > 0 else { return nil }

            let phase: Phase
            switch name {
            case "on_message_session_start", "on_message_sending_start":
                phase = .started
            case "on_message_sending_end":
                guard scalar(meta["send_success"]) == "1" else { return nil }
                // A new conversation may only acquire its server ID on send.
                phase = .started
            case "on_message_session_end":
                guard scalar(meta["resumed"]) != "1",
                      let success = scalar(meta["session_success"]), ["0", "1"].contains(success) else { return nil }
                if let cancel = scalar(meta["cancel_source"]), !cancel.isEmpty {
                    phase = .interrupted
                } else if success == "1", (scalar(meta["agent_error"]) ?? "0") == "0",
                          (scalar(meta["session_err"]) ?? "").isEmpty {
                    phase = .completed
                } else {
                    phase = .failed
                }
            default:
                return nil
            }
            return Event(conversation: conversation, turn: turn, phase: phase,
                         model: (meta["model_name"] as? String).map { String($0.prefix(80)) })
        }

        private static let sessionMarker = Data("\"eventName\":\"on_message_session_".utf8)
        private static let sendingMarker = Data("\"eventName\":\"on_message_sending_".utf8)
        private static let reportMarker = Data("[logifier-report]: ".utf8)
        private static let reportTrailer = Data("\", source: ".utf8)

        private static func scalar(_ value: Any?) -> String? {
            (value as? String) ?? (value as? NSNumber)?.stringValue
        }
    }

    struct Tracker {
        private var latest: [String: Event] = [:]

        mutating func update(_ event: Event) -> Event? {
            if let previous = latest[event.conversation] {
                guard event.turn >= previous.turn else { return nil }
                if event.turn == previous.turn {
                    guard previous.phase == .started, event.phase != .started else { return nil }
                }
            }
            latest[event.conversation] = event
            return event
        }

        var active: [Event] { latest.values.filter { $0.phase == .started } }

        mutating func reset() -> [Event] {
            let ended = active.map { Event(conversation: $0.conversation, turn: $0.turn, phase: .expired) }
            latest.removeAll()
            return ended
        }

        mutating func expire(now: Date = Date()) -> [Event] {
            let cutoff = Int64((now.timeIntervalSince1970 - DoubaoWork.activityWindow) * 1000)
            let expired = active.filter { $0.turn < cutoff }
            latest = latest.filter { $0.value.turn >= cutoff }
            return expired.map { Event(conversation: $0.conversation, turn: $0.turn, phase: .expired) }
        }
    }

    /// The client rotates its frontend log. Drain the old file once before
    /// switching, and keep an incomplete line until the next append.
    struct Reader {
        var directory: URL
        private var cursor: Cursor?
        private(set) var initialized = false

        init(directory: URL) { self.directory = directory }

        mutating func read() -> (history: [Event], live: [Event]) {
            let logs = recentLogs()
            guard let newest = logs.last else { return ([], []) }
            var history: [Event] = []
            var live: [Event] = []
            if cursor?.url != newest {
                if cursor != nil {
                    live = cursor?.read(limit: 2 * 1024 * 1024) ?? []
                    if cursor?.hasUnreadBytes == true { return ([], live) }
                }
                let tail = Cursor(url: newest)
                cursor = tail
                if !initialized {
                    initialized = true
                    // The frontend can write a 128 MiB log in less than two hours.
                    // A small byte tail can miss a task that is still running.
                    var remaining = 512 * 1024 * 1024
                    let cutoff = Date().addingTimeInterval(-DoubaoWork.activityWindow)
                    var windows: [(url: URL, bytes: Int)] = []
                    for url in logs.reversed() {
                        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                              let size = values.fileSize,
                              url == newest || values.contentModificationDate.map({ $0 >= cutoff }) == true else { continue }
                        let bytes = min(size, remaining)
                        windows.append((url, bytes))
                        remaining -= bytes
                        if remaining == 0 { break }
                    }
                    for (url, bytes) in windows.reversed() {
                        var file = Cursor(url: url)
                        history += file.readHistory(limit: bytes)
                        if url == newest { cursor = file }
                    }
                    return (history, live)
                }
            }
            live += cursor?.read(limit: 2 * 1024 * 1024) ?? []
            return (history, live)
        }

        private func recentLogs() -> [URL] {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            )) ?? []
            return files.filter {
                let name = $0.lastPathComponent
                return name.hasPrefix("saman_frontend_") && name.hasSuffix(".log")
                    && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }.sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedAscending }
        }

        private struct Cursor {
            let url: URL
            var offset: UInt64 = 0
            var partial = Data()
            var discarding = false
            var fileID: UInt64?

            var hasUnreadBytes: Bool { (status()?.size ?? 0) > offset }

            mutating func readHistory(limit: Int) -> [Event] {
                guard let file = status() else { return [] }
                fileID = file.id
                offset = file.size > UInt64(limit) ? file.size - UInt64(limit) : 0
                discarding = offset > 0
                var events: [Event] = []
                while offset < file.size, !Task.isCancelled {
                    let before = offset
                    events += read(limit: min(2 * 1024 * 1024, Int(file.size - offset)))
                    if before == offset { break }
                }
                return events
            }

            mutating func read(limit: Int) -> [Event] {
                guard limit > 0, let file = status(), let handle = try? FileHandle(forReadingFrom: url) else { return [] }
                defer { try? handle.close() }
                if fileID != file.id || file.size < offset {
                    offset = 0
                    partial.removeAll()
                    discarding = false
                    fileID = file.id
                }
                guard file.size > offset, (try? handle.seek(toOffset: offset)) != nil,
                      let bytes = try? handle.read(upToCount: min(limit, Int(file.size - offset))),
                      !bytes.isEmpty else { return [] }
                offset += UInt64(bytes.count)
                partial.append(bytes)
                guard let newline = partial.lastIndex(of: 10) else {
                    if partial.count > 1024 * 1024 {
                        discarding = true
                        partial.removeAll()
                    }
                    return []
                }
                var lines = partial[...newline].split(separator: 10, omittingEmptySubsequences: false)
                if discarding && !lines.isEmpty { lines.removeFirst() }
                discarding = false
                let events = lines.compactMap(Event.parse)
                partial = Data(partial[partial.index(after: newline)...])
                return events
            }

            private func status() -> (id: UInt64, size: UInt64)? {
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                      let id = attributes[.systemFileNumber] as? NSNumber,
                      let size = attributes[.size] as? NSNumber else { return nil }
                return (id.uint64Value, size.uint64Value)
            }
        }
    }

    static func observe(deliver: @escaping @Sendable ([Event]) async -> Void) async {
        var reader = Reader(directory: logDirectory)
        var tracker = Tracker()
        var startedAt = Int64(Date().timeIntervalSince1970 * 1000)
        while !Task.isCancelled {
            let running = !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
            var events: [Event] = []
            if running {
                let (history, live) = reader.read()
                let newlyObserved = history.compactMap { tracker.update($0) }.filter { $0.turn >= startedAt }
                events = tracker.expire()
                if !history.isEmpty { events += tracker.active.filter { $0.turn < startedAt } }
                events += newlyObserved
                events += live.compactMap { tracker.update($0) }
            } else if reader.initialized {
                events = tracker.reset()
                reader = Reader(directory: logDirectory)
                startedAt = Int64(Date().timeIntervalSince1970 * 1000)
            }
            if !events.isEmpty, !Task.isCancelled { await deliver(events) }
            try? await Task.sleep(nanoseconds: running ? 1_500_000_000 : 8_000_000_000)
        }
    }
}
