import Foundation

/// The iPhone's device export, shared so the Mac writes the same rows (#948): one record per device
/// (#594), with the primary's identity and the current member's address.
public enum DeviceExport {
    /// The `hostname` and `vendor` columns keep what they held before friendly names and
    /// announced makers moved to their own fields (ADR-022): the hostname, else the friendly
    /// name; the MAC-prefix maker, else the announced or guessed maker. The primary's first, then
    /// the other members'.
    public static func hostname(_ device: DeviceProjection) -> String {
        ([device.primary] + device.members).flatMap { [$0.hostname, $0.friendlyName] }.compactMap { $0 }.first { !$0.isEmpty } ?? ""
    }

    public static func vendor(_ device: DeviceProjection) -> String {
        ([device.primary] + device.members).flatMap { [$0.vendor, $0.manufacturer] }.compactMap { $0 }.first { !$0.isEmpty } ?? ""
    }

    /// The best member's saved status: online, else cached, else the primary's.
    public static func status(_ device: DeviceProjection) -> DeviceStatus {
        let statuses = device.members.map(\.status)
        return statuses.contains(.online) ? .online : statuses.contains(.cached) ? .cached : device.primary.status
    }

    public static func firstSeen(_ device: DeviceProjection) -> Date {
        device.members.map(\.firstSeen).min() ?? device.primary.firstSeen
    }

    /// One line per device; the last column lists every interface's address, the current first.
    public static func csv(_ devices: [DeviceProjection], includingNotes: Bool = false) -> Data? {
        var csv = "id,ipAddress,macAddress,hostname,vendor,deviceType,customName,status,lastLatency,isGateway,firstSeen,lastSeen,addresses"
        csv += includingNotes ? ",notes\n" : "\n"
        let formatter = ISO8601DateFormatter()
        for device in devices {
            let primary = device.primary, current = device.current
            csv += "\(csvEscape(device.id.uuidString)),\(csvEscape(current.ipAddress)),\(csvEscape(current.macAddress)),"
            csv += "\(csvEscape(hostname(device))),\(csvEscape(vendor(device))),\(csvEscape(primary.deviceType.rawValue)),"
            csv += "\(csvEscape(primary.customName ?? "")),\(csvEscape(status(device).rawValue)),"
            csv += "\(current.lastLatency.map { String($0) } ?? ""),\(device.members.contains(where: \.isGateway)),"
            csv += "\(csvEscape(formatter.string(from: firstSeen(device)))),\(csvEscape(formatter.string(from: device.lastSeen))),"
            csv += csvEscape(device.members.map(\.ipAddress).joined(separator: " "))
            csv += includingNotes ? ",\(quoted(notes(device)))\n" : "\n"
        }
        return csv.data(using: .utf8)
    }

    /// The Mac's notes: as typed, or each interface's with its address in front.
    private static func notes(_ device: DeviceProjection) -> String {
        guard device.isGroup else { return device.primary.notes ?? "" }
        return device.members.compactMap { member in
            guard let notes = member.notes, !notes.isEmpty else { return nil }
            return "\(member.ipAddress): \(notes)"
        }.joined(separator: "\n")
    }

    /// Quotes a CSV cell, and neutralizes one a spreadsheet would read as a formula: names and
    /// makers come from devices on the network, so a leading `=`, `+`, `-`, `@` (or its full-width
    /// form), tab, carriage return or line feed gets an apostrophe in front (OWASP CSV injection).
    /// Leading spaces are looked past, because a spreadsheet can trim them.
    /// A sign after `;`, a tab or a line break gets one too: split on `;` or tabs, the quotes don't hold (#1117).
    public static func csvEscape(_ value: String) -> String {
        quoted(value.replacingOccurrences(
            of: #"([;\t\r\n][ "]*)([=+@\-\x{FF1D}\x{FF0B}\x{FF0D}\x{FF20}])"#, with: "$1'$2", options: .regularExpression
        ))
    }

    /// The cell without that last rule. The user's own notes use it, so a list with `- ` lines keeps its dashes.
    private static func quoted(_ value: String) -> String {
        var value = value
        // Scalars, not characters: CRLF is one character, and so is a comma or quote with a mark joined to it.
        if let first = value.unicodeScalars.first(where: { $0 != " " }),
           ["=", "+", "-", "@", "\t", "\r", "\n", "\u{FF1D}", "\u{FF0B}", "\u{FF0D}", "\u{FF20}"].contains(first) {
            value = "'" + value
        }
        if value.unicodeScalars.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) {
            return "\"\(value.replacingOccurrences(of: "\"", with: "\"\"", options: .literal))\""
        }
        return value
    }
}
