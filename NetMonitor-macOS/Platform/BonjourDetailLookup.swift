import NetMonitorCore
import NetworkScanKit
import os

struct BonjourDetailLookup {
    var ipv4Addresses: @Sendable (BonjourService) async -> [String] = { service in
        guard let reply = await DNSSDResolver.resolve(.init(name: service.name, type: service.type, domain: service.domain)) else { return [] }
        if let ip = cleanedIPv4Address(reply.hostTarget) { return [ip] }
        return await DNSSDResolver.ipv4Addresses(host: reply.hostTarget)
    }

    func labels(in stream: AsyncStream<BonjourService>, for ip: String) async -> Set<String> {
        let found = OSAllocatedUnfairLock(initialState: Set<String>())
        _ = await AsyncDeadline.run(for: .seconds(4)) {
            await withTaskGroup(of: Void.self) { group in
                var spareSlots = 8
                for await service in stream.prefix(80) {
                    if spareSlots == 0 { _ = await group.next() }
                    spareSlots = max(0, spareSlots - 1)
                    guard group.addTaskUnlessCancelled(operation: {
                        guard await ipv4Addresses(service).contains(ip) else { return }
                        let label = service.name.isEmpty ? service.type : "\(service.name) (\(service.type))"
                        found.withLock { if !Task.isCancelled { $0.insert(label) } }
                    }) else { return }
                }
            }
        }
        return found.withLock { $0 }
    }
}
