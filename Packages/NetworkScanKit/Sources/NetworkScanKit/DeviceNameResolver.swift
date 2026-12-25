import Foundation
import Synchronization

/// Resolves device hostnames using DNS PTR lookup off the main actor.
public final class DeviceNameResolver: Sendable {
    final class WorkerPool: Sendable {
        // Two normal batches of eight. Allow four recovery workers after a
        // deadline passes, and count every worker until getnameinfo returns.
        private static let normalWorkerLimit = 16
        private static let totalWorkerLimit = 20
        private let workers = Mutex<[UUID: ContinuousClock.Instant]>([:])

        func reserve(_ id: UUID, deadline: ContinuousClock.Instant, now: ContinuousClock.Instant) -> Bool {
            workers.withLock { workers in
                let hasOverdueWorker = workers.values.contains { $0 <= now }
                guard workers.count < Self.normalWorkerLimit
                    || (hasOverdueWorker && workers.count < Self.totalWorkerLimit) else { return false }
                workers[id] = deadline
                return true
            }
        }

        func release(_ id: UUID) {
            workers.withLock { _ = $0.removeValue(forKey: id) }
        }
    }

    private static let systemWorkerPool = WorkerPool()
    private let workerPool: WorkerPool
    private let timeout: Duration
    private let lookup: @Sendable (String) -> String?

    public convenience init() {
        self.init(timeout: .seconds(3), workerPool: Self.systemWorkerPool, lookup: Self.systemLookup)
    }

    init(timeout: Duration, workerPool: WorkerPool = WorkerPool(), lookup: @escaping @Sendable (String) -> String?) {
        self.timeout = timeout
        self.workerPool = workerPool
        self.lookup = lookup
    }

    /// Returns a PTR name if it arrives within the deadline.
    public func resolve(ipAddress: String) async -> String? {
        let deadline = ContinuousClock.now + timeout
        return await AsyncDeadline.run(for: timeout) {
            await self.performLookup(ipAddress: ipAddress, deadline: deadline)
        }.flatMap { $0 }
    }

    private func performLookup(ipAddress: String, deadline: ContinuousClock.Instant) async -> String? {
        let id = UUID()
        let clock = ContinuousClock()
        while !Task.isCancelled, clock.now < deadline {
            if workerPool.reserve(id, deadline: deadline, now: clock.now) {
                return await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        let name = self.lookup(ipAddress)
                        self.workerPool.release(id)
                        continuation.resume(returning: name)
                    }
                }
            }
            // Wait without tying up an OS thread. Recheck old workers' age as well
            // as slot releases, since a worker that outlives its deadline won't signal.
            do {
                try await clock.sleep(until: min(deadline, clock.now + .milliseconds(25)))
            } catch {
                return nil
            }
        }
        return nil
    }

    private static func systemLookup(_ ipAddress: String) -> String? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)

        guard inet_pton(AF_INET, ipAddress, &addr.sin_addr) == 1 else {
            return nil
        }

        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))

        let result = withUnsafePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                getnameinfo(
                    sockaddrPtr,
                    socklen_t(MemoryLayout<sockaddr_in>.size),
                    &hostname,
                    socklen_t(hostname.count),
                    nil, 0,
                    0
                )
            }
        }

        guard result == 0 else { return nil }
        let length = strnlen(hostname, hostname.count)
        let bytes = hostname.prefix(length).map { UInt8(bitPattern: $0) }
        // Preserve the name even if the server supplied malformed UTF-8.
        // swiftlint:disable:next optional_data_string_conversion
        let name = String(decoding: bytes, as: UTF8.self)
        // getnameinfo returns the IP itself if no reverse DNS exists.
        return name.isEmpty || name == ipAddress ? nil : name
    }
}
