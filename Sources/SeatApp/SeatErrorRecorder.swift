import Foundation

/// Keep playback and navigation synchronous with respect to their state, even
/// when a diagnostic needs disk I/O. Only termination waits for the last write.
@MainActor
final class SeatErrorRecorder {
    let log: SeatErrorLog
    private var pending: Task<Void, Never>?
    private var isClosed = false

    init(log: SeatErrorLog = .shared) {
        self.log = log
    }

    func record(_ event: SeatErrorLog.Event, error: (any Error)? = nil, engine: SeatErrorLog.Engine? = nil) {
        guard !isClosed, !Task.isCancelled else { return }
        pending = Task { [pending, log] in
            await pending?.value
            await log.record(event, error: error, engine: engine)
        }
    }

    /// A clear runs after all events already accepted and before later ones.
    /// Starting a separate task lets a subsequent write wait even if the sheet
    /// is dismissed while the operation is still in flight.
    func clear() async throws {
        let operation = Task { [pending, log] in
            await pending?.value
            try await log.clear()
        }
        pending = Task { _ = await operation.result }
        try await operation.value
    }

    func finish() async {
        isClosed = true
        await flush()
    }

    func flush() async {
        await pending?.value
    }
}
