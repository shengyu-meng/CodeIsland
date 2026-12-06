import Foundation
import Testing
@testable import CodeIsland

struct DoubaoWorkMonitorTests {
    @Test func recoversAnActiveTaskFromBeforeThePreviousTailLimit() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let older = directory.appendingPathComponent("saman_frontend_2026.1206.6.log")
        let current = directory.appendingPathComponent("saman_frontend_2026.1206.7.log")
        let turn = Int64(Date().timeIntervalSince1970 * 1000)
        func report(_ event: String, conversation: String, success: String = "") -> String {
            """
            [logifier-report]: {"eventName":"\(event)","meta":{"mode_type":"work_task","conversation_id":"\(conversation)","query_send_timestamp":\(turn)\(success)}}
            """ + "\n"
        }
        let first = report("on_message_session_start", conversation: "123456")
        let second = report("on_message_session_start", conversation: "234567")
        try Data((first + second).utf8).write(to: older)
        let third = report("on_message_session_end", conversation: "234567", success: #","session_success":"1""#)
        var log = Data(third.utf8)
        let padding = Data((String(repeating: "x", count: 8191) + "\n").utf8)
        for _ in 0..<2200 { log.append(padding) }
        try log.write(to: current)

        var reader = DoubaoWork.Reader(directory: directory)
        var tracker = DoubaoWork.Tracker()
        let initial = reader.read()
        for event in initial.history { _ = tracker.update(event) }

        #expect(initial.live.isEmpty)
        #expect(initial.history.count == 3)
        #expect(tracker.active.map(\.conversation) == ["123456"])

        let appended = try FileHandle(forWritingTo: current)
        defer { try? appended.close() }
        try appended.seekToEnd()
        let last = report("on_message_session_end", conversation: "123456", success: #","session_success":"1""#)
        try appended.write(contentsOf: Data(last.utf8))
        let live = reader.read()
        #expect(live.history.isEmpty)
        #expect(live.live.compactMap { tracker.update($0) }.map(\.phase) == [.completed])
        #expect(tracker.active.isEmpty)
    }
}
