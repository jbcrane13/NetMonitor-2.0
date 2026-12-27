import Foundation
import NetMonitorCore
import Testing
@testable import NetMonitor_iOS

/// The device export to the byte, written before it moved to Core (#948): a row of its own with
/// cells that need quoting, and a group of two interfaces.
@Suite("Device export bytes (#948)")
@MainActor
struct DeviceExportBytesTests {
    private let lone = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    private let wired = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
    private let wifi = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3))
    private let group = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9))

    private func rows() -> [LocalDevice] {
        let router = LocalDevice(
            id: lone, ipAddress: "10.0.0.5", macAddress: "02:00:00:00:00:05", hostname: "=cmd", vendor: "Acme, Inc",
            deviceType: .router, customName: "The \"Big\"\none", lastLatency: 4.5, isGateway: true
        )
        router.firstSeen = Date(timeIntervalSince1970: 0)
        router.lastSeen = Date(timeIntervalSince1970: 86400)
        let primary = LocalDevice(
            id: wired, ipAddress: "10.0.0.7", macAddress: "02:00:00:00:00:07", deviceType: .computer, status: .offline,
            manufacturer: "Maker"
        )
        primary.friendlyName = "Studio"
        primary.firstSeen = Date(timeIntervalSince1970: 100)
        primary.lastSeen = Date(timeIntervalSince1970: 200)
        let member = LocalDevice(id: wifi, ipAddress: "10.0.0.8", macAddress: "02:00:00:00:00:08", hostname: "studio-wifi", vendor: "V2")
        member.firstSeen = Date(timeIntervalSince1970: 50)
        member.lastSeen = Date(timeIntervalSince1970: 300)
        for row in [primary, member] {
            row.deviceGroupID = group
            row.groupPrimaryID = wired
        }
        return [router, primary, member]
    }

    @Test func csv() throws {
        let data = try #require(DataExportService.exportDevices(rows(), format: .csv))
        #expect(String(bytes: data, encoding: .utf8) == """
        id,ipAddress,macAddress,hostname,vendor,deviceType,customName,status,lastLatency,isGateway,firstSeen,lastSeen,addresses
        00000000-0000-0000-0000-000000000001,10.0.0.5,02:00:00:00:00:05,'=cmd,"Acme, Inc",\(DeviceType.router.rawValue),"The ""Big""
        one",\(DeviceStatus.online.rawValue),4.5,true,1970-01-01T00:00:00Z,1970-01-02T00:00:00Z,10.0.0.5
        00000000-0000-0000-0000-000000000009,10.0.0.8,02:00:00:00:00:08,Studio,Maker,\(DeviceType.computer.rawValue),,\
        \(DeviceStatus.online.rawValue),,false,1970-01-01T00:00:50Z,1970-01-01T00:05:00Z,10.0.0.8 10.0.0.7

        """)
    }

    @Test func json() throws {
        let data = try #require(DataExportService.exportDevices(rows(), format: .json))
        let records = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(records.map { $0["hostname"] as? String } == ["=cmd", "Studio"])
        #expect(records.map { $0["vendor"] as? String } == ["Acme, Inc", "Maker"])
        #expect(records.map { $0["status"] as? String } == [DeviceStatus.online.rawValue, DeviceStatus.online.rawValue])
        #expect(records.map { $0["firstSeen"] as? String } == ["1970-01-01T00:00:00Z", "1970-01-01T00:00:50Z"])
    }
}
