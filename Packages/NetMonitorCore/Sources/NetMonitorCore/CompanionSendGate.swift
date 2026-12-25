import Foundation

/// Manages send waiters for one companion link. The transport may finish a send
/// after its caller has stopped waiting for it.
@MainActor
public final class CompanionSendGate {
    private var waits: [UUID: AsyncStream<Bool>.Continuation] = [:]
    private var scanInFlight: UUID?

    public init() {}

    public func send(
        _ message: CompanionMessage,
        enqueue: (_ completion: @escaping @MainActor @Sendable (Bool) -> Void) -> Void
    ) async -> Bool {
        let isScanCommand = switch message {
        case .command(let command): command.action == .scanDevices || command.action == .refreshDevices
        default: false
        }
        guard !Task.isCancelled, !isScanCommand || scanInFlight == nil else { return false }
        let id = UUID()
        let (outcomes, outcome) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        waits[id] = outcome
        if isScanCommand {
            scanInFlight = id
        }

        enqueue { [weak self] success in
            self?.finishedSend(id, success: success)
        }
        var iterator = outcomes.makeAsyncIterator()
        let result = await iterator.next() ?? false
        // A cancelled iterator wakes without a transport callback. Retire the waiter,
        // but keep the scan slot until that command drains or the link ends.
        waits.removeValue(forKey: id)?.finish()
        return result && !Task.isCancelled
    }

    public func linkEnded() {
        for outcome in waits.values {
            outcome.finish()
        }
        waits.removeAll()
        scanInFlight = nil
    }

    private func finishedSend(_ id: UUID, success: Bool) {
        if scanInFlight == id {
            scanInFlight = nil
        }
        guard let outcome = waits.removeValue(forKey: id) else { return }
        outcome.yield(success)
        outcome.finish()
    }
}
