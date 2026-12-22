import Foundation
import Synchronization

/// How a hand-off to the widgets ended. `superseded`: a newer one took its place, and answers for both.
public enum HandoffResult: Sendable, Equatable {
    case done, superseded
    case failed(String)
}

/// The only writer of the widget file. One file operation at a time and the newest request wins, so an older payload can
/// never land after a newer one or undo a `clear`, not even one whose caller stopped waiting for it.
actor SharedStoreWriter {
    enum Operation: Sendable {
        case write(DevicePayload)
        case writeData(Data, URL)
        case clear
    }

    struct Job: Sendable {
        let ticket: Int
        let operation: Operation
        let waiter = AsyncResult<HandoffResult>()
    }

    private let tickets = Mutex(0)
    /// Highest ticket accepted.
    private var newest = 0
    /// Highest ticket whose file operation ended.
    private var finished = 0
    /// The one waiting job; a newer one replaces it.
    private var pending: Job?
    private var isWriting = false

    /// Performs the operation; nil = success, else why it failed. Must not block the calling thread.
    private let io: @Sendable (Operation) async -> String?
    private let record: @Sendable (Operation, _ failure: String?) -> Void
    private let timeout: TimeInterval

    init(timeout: TimeInterval, io: @escaping @Sendable (Operation) async -> String?,
         record: @escaping @Sendable (Operation, _ failure: String?) -> Void) {
        self.timeout = timeout; self.io = io; self.record = record
    }

    /// Returns at once. The order is fixed here, in the caller's own order, not by when the task gets to run.
    nonisolated func enqueue(_ operation: Operation) -> Task<HandoffResult, Never> {
        let ticket = tickets.withLock { value -> Int in
            value += 1
            return value
        }
        return Task { await self.submit(Job(ticket: ticket, operation: operation)) }
    }

    func submit(_ job: Job) async -> HandoffResult {
        guard job.ticket > newest else { return .superseded }
        newest = job.ticket
        pending?.waiter.finish(.success(.superseded))
        pending = job
        if !isWriting {
            isWriting = true
            Task { await self.drain() }
        }
        do {
            return try await withTimeout(seconds: timeout) { try await job.waiter.value() }
        } catch is TimeoutError {
            // Only the caller stops waiting: the operation keeps its place, so it cannot overtake or be overtaken.
            let message = "Writing the widget data timed out after \(Int(timeout))s."
            if finished < job.ticket { record(job.operation, message) }
            return .failed(message)
        } catch {
            return .failed("Stopped waiting for the widget data to be written.")
        }
    }

    private func drain() async {
        while let job = pending {
            pending = nil
            let failure = await io(job.operation)
            finished = job.ticket
            record(job.operation, failure)
            job.waiter.finish(.success(failure.map { HandoffResult.failed($0) } ?? .done))
        }
        isWriting = false   // nothing suspended since `pending` was nil, so no job is missed
    }
}
