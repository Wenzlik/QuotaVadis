import Foundation
import Testing
@testable import QuotaCore

/// A disk whose first operation can be held open. Records what landed and what the writer reported, in order.
private final class SlowDisk: @unchecked Sendable {
    private let lock = NSLock()
    private var operations: [String] = []
    private var reports: [String?] = []
    private let held: String?
    let started = AsyncResult<Void>()
    let release = AsyncResult<Void>()
    /// Finished by the first successful report.
    let succeeded = AsyncResult<Void>()

    init(holding held: String? = nil) { self.held = held }

    var landed: [String] { lock.withLock { operations } }
    var reported: [String?] { lock.withLock { reports } }

    static func write(_ name: String) -> SharedStoreWriter.Operation { .writeData(Data(name.utf8), URL(fileURLWithPath: "/dev/null")) }

    private static func name(_ operation: SharedStoreWriter.Operation) -> String {
        switch operation {
        case .writeData(let data, _): String(decoding: data, as: UTF8.self)
        case .clear: "clear"
        case .write: "payload"
        }
    }

    func writer(timeout: TimeInterval = 5) -> SharedStoreWriter {
        SharedStoreWriter(timeout: timeout, io: { operation in
            let name = Self.name(operation)
            if name == self.held {
                self.started.finish(.success(()))
                try? await self.release.value()
            }
            self.lock.withLock { self.operations.append(name) }
            return name == "broken" ? "disk full" : nil
        }, record: { _, failure in
            self.lock.withLock { self.reports.append(failure) }
            if failure == nil { self.succeeded.finish(.success(())) }
        })
    }
}

@Suite struct SharedStoreWriterTests {
    @Test func enqueueReturnsWhileWriteIsBlocked() async throws {
        let disk = SlowDisk(holding: "1")
        let writer = disk.writer()
        let first = writer.enqueue(SlowDisk.write("1"))
        try await disk.started.value()
        let second = writer.enqueue(SlowDisk.write("2"))   // would deadlock here if it waited
        #expect(disk.landed.isEmpty)
        disk.release.finish(.success(()))
        #expect(await first.value == .done)
        #expect(await second.value == .done)
        #expect(disk.landed == ["1", "2"])
    }

    @Test func newestPendingWinsAndMiddleIsSuperseded() async throws {
        let disk = SlowDisk(holding: "1")
        let writer = disk.writer()
        let first = writer.enqueue(SlowDisk.write("1"))
        try await disk.started.value()
        let second = writer.enqueue(SlowDisk.write("2"))
        let third = writer.enqueue(SlowDisk.write("3"))
        #expect(await second.value == .superseded)   // before the disk is free again
        disk.release.finish(.success(()))
        #expect(await first.value == .done)
        #expect(await third.value == .done)
        #expect(disk.landed == ["1", "3"])
    }

    @Test func ticketsArrivingOutOfOrderKeepTheNewest() async {
        let disk = SlowDisk()
        let writer = disk.writer()
        #expect(await writer.submit(.init(ticket: 2, operation: SlowDisk.write("new"))) == .done)
        #expect(await writer.submit(.init(ticket: 1, operation: SlowDisk.write("old"))) == .superseded)
        #expect(disk.landed == ["new"])
    }

    /// The old code gave up waiting and let the next write start beside it, so the stuck one could land last.
    @Test func timedOutWriteCannotOverwriteNewerOne() async throws {
        let disk = SlowDisk(holding: "1")
        let writer = disk.writer(timeout: 0.5)
        guard case .failed = await writer.enqueue(SlowDisk.write("1")).value else { Issue.record("expected a timeout"); return }
        let second = writer.enqueue(SlowDisk.write("2"))
        disk.release.finish(.success(()))
        #expect(await second.value == .done)
        #expect(disk.landed == ["1", "2"])
    }

    @Test func clearIsNotUndoneByOlderWrite() async throws {
        let disk = SlowDisk(holding: "1")
        let writer = disk.writer()
        let first = writer.enqueue(SlowDisk.write("1"))
        try await disk.started.value()
        let clear = writer.enqueue(.clear)
        disk.release.finish(.success(()))
        _ = await first.value
        #expect(await clear.value == .done)
        #expect(disk.landed == ["1", "clear"])
    }

    @Test func lateCompletionClearsTheTimeoutError() async throws {
        let disk = SlowDisk(holding: "1")
        let writer = disk.writer(timeout: 0.05)
        _ = await writer.enqueue(SlowDisk.write("1")).value
        #expect(disk.reported.count == 1 && disk.reported.last != .some(nil))
        disk.release.finish(.success(()))
        try await disk.succeeded.value()
        #expect(disk.reported.count == 2 && disk.reported.last == .some(nil))
    }

    @Test func failureIsReportedToTheCaller() async {
        let disk = SlowDisk()
        #expect(await disk.writer().enqueue(SlowDisk.write("broken")).value == .failed("disk full"))
        #expect(disk.reported == ["disk full"])
    }
}
