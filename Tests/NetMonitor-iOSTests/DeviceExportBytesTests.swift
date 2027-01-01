import Foundation
import NetMonitorCore
import Testing
@testable import NetMonitor_iOS

/// The device export to the byte, written before it moved to Core (#948): a row of its own with
/// cells that need quoting, a group of two interfaces, leading formula characters and a name outside ASCII.
@Suite("Device export bytes (#948)")
@MainActor
struct DeviceExportBytesTests {
    private let lone = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    private let wired = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
    private let wifi = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3))
    private let signs = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4))
    private let cafe = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5))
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
        let signed = LocalDevice(
            id: signs, ipAddress: "10.0.0.9", macAddress: "02:00:00:00:00:09", hostname: "+plus", vendor: "-minus", customName: "@at;=1"
        )
        let accented = LocalDevice(
            id: cafe, ipAddress: "10.0.0.10", macAddress: "02:00:00:00:00:10", hostname: "Caf\u{E9} \u{1F4FA}", vendor: "\ttab",
            customName: "\u{FF1D}wide"
        )
        for row in [signed, accented] {
            row.firstSeen = Date(timeIntervalSince1970: 0)
            row.lastSeen = Date(timeIntervalSince1970: 0)
        }
        return [router, primary, member, signed, accented]
    }

    @Test func csv() throws {
        let data = try #require(DataExportService.exportDevices(rows(), format: .csv))
        let expected = """
        id,ipAddress,macAddress,hostname,vendor,deviceType,customName,status,lastLatency,isGateway,firstSeen,lastSeen,addresses
        00000000-0000-0000-0000-000000000001,10.0.0.5,02:00:00:00:00:05,'=cmd,"Acme, Inc",\(DeviceType.router.rawValue),"The ""Big""
        one",\(DeviceStatus.online.rawValue),4.5,true,1970-01-01T00:00:00Z,1970-01-02T00:00:00Z,10.0.0.5
        00000000-0000-0000-0000-000000000009,10.0.0.8,02:00:00:00:00:08,Studio,Maker,\(DeviceType.computer.rawValue),,\
        \(DeviceStatus.online.rawValue),,false,1970-01-01T00:00:50Z,1970-01-01T00:05:00Z,10.0.0.8 10.0.0.7
        00000000-0000-0000-0000-000000000004,10.0.0.9,02:00:00:00:00:09,'+plus,'-minus,\(DeviceType.unknown.rawValue),'@at;'=1,\
        \(DeviceStatus.online.rawValue),,false,1970-01-01T00:00:00Z,1970-01-01T00:00:00Z,10.0.0.9
        00000000-0000-0000-0000-000000000005,10.0.0.10,02:00:00:00:00:10,Caf\u{E9} \u{1F4FA},'\ttab,\(DeviceType.unknown.rawValue),'\u{FF1D}wide,\
        \(DeviceStatus.online.rawValue),,false,1970-01-01T00:00:00Z,1970-01-01T00:00:00Z,10.0.0.10

        """
        // Bytes, not strings: equal strings can differ in Unicode form or a byte-order mark.
        #expect(data == Data(expected.utf8), "\(String(bytes: data, encoding: .utf8) ?? "not UTF-8")")
    }

    @Test func json() throws {
        let data = try #require(DataExportService.exportDevices(rows(), format: .json))
        let records = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(records.map { $0["hostname"] as? String } == ["=cmd", "Studio", "+plus", "Caf\u{E9} \u{1F4FA}"])
        #expect(records.map { $0["vendor"] as? String } == ["Acme, Inc", "Maker", "-minus", "\ttab"])
        #expect(records.map { $0["status"] as? String } == Array(repeating: DeviceStatus.online.rawValue, count: 4))
        let epoch = "1970-01-01T00:00:00Z"
        #expect(records.map { $0["firstSeen"] as? String } == [epoch, "1970-01-01T00:00:50Z", epoch, epoch])
    }
}
