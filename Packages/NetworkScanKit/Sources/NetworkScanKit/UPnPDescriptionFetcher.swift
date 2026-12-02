import Foundation
import Network

/// Fetches a UPnP description document from a LAN device (#387).
///
/// A plain HTTP/1.0 GET over `NWConnection` rather than `URLSession`: no redirects can
/// take it off the LAN, App Transport Security does not apply, the byte cap holds while
/// receiving, and the deadline covers the whole exchange.
public enum UPnPDescriptionFetcher {
    /// Whole-exchange deadline: connect, send and receive.
    public static let timeout: Duration = .seconds(2)

    /// Room for the status line and headers on top of the body cap.
    static let maxHeaderBytes = 8 * 1024

    /// The URL to fetch for an SSDP `LOCATION`, or nil unless it is plain `http` to an
    /// IPv4 literal that passes `subnetFilter` (the scan subnet), with no port or a port
    /// in 1...65535. `LOCATION` is untrusted input.
    public static func descriptionURL(fromLocation location: String, subnetFilter: (String) -> Bool) -> URL? {
        let trimmed = location.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "http",
              let host = url.host,
              isValidIPv4Address(host),
              subnetFilter(host),
              port(of: url, location: trimmed) != nil else {
            return nil
        }
        return url
    }

    /// The TCP port to use, or nil when the location names a port that is not 1...65535.
    /// `URL` accepts 0 and 65536 as written and turns an unparseable number into a nil
    /// port, so a written port is checked against the authority text, not only `url.port`.
    static func port(of url: URL, location: String) -> UInt16? {
        let afterScheme = location.range(of: "://").map { location[$0.upperBound...] } ?? Substring(location)
        let authority = afterScheme.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard authority.contains(":") else { return 80 }
        guard let written = url.port, (1...65_535).contains(written) else { return nil }
        return UInt16(exactly: written)
    }

    /// Fetches the document body, or nil on any failure, timeout, non-200 status,
    /// chunked body or a body over ``UPnPDeviceDescription/maxBytes``.
    public static func fetch(_ url: URL, requiredInterfaceType: NWInterface.InterfaceType? = nil) async -> Data? {
        let request = Data(Self.request(for: url).utf8)
        guard let response = await send(request, to: url, requiredInterfaceType: requiredInterfaceType) else { return nil }
        return body(ofHTTPResponse: response)
    }

    /// Asks a router's WAN service for one port forward (#400) and returns the status and
    /// body, including non-200 replies: a UPnP fault comes back as HTTP 500 with a body.
    /// Same deadline, size cap and no-redirect rules as ``fetch(_:requiredInterfaceType:)``.
    ///
    /// This is the only SOAP request the module can send. There is no generic POST, so
    /// nothing can send AddPortMapping or DeletePortMapping, and the destination is a
    /// ``UPnPWANService`` that can only exist once its control URL passed the LAN rules.
    static func getGenericPortMappingEntry(
        index: Int,
        service: UPnPWANService,
        requiredInterfaceType: NWInterface.InterfaceType? = nil
    ) async -> (status: Int, body: Data)? {
        let request = portMappingEntryRequest(index: index, service: service)
        guard let response = await send(request, to: service.controlURL, requiredInterfaceType: requiredInterfaceType) else { return nil }
        return statusAndBody(ofHTTPResponse: response)
    }

    /// The full HTTP request for one `GetGenericPortMappingEntry` call.
    static func portMappingEntryRequest(index: Int, service: UPnPWANService) -> Data {
        let soap = UPnPPortMappingSOAP.request(service: service, index: index)
        var request = Data(Self.request(for: service.controlURL, method: "POST", extraHeaders: [
            "Content-Type: text/xml; charset=\"utf-8\"",
            "SOAPAction: \"\(soap.soapAction)\"",
            "Content-Length: \(soap.body.count)"
        ]).utf8)
        request.append(soap.body)
        return request
    }

    /// Sends a raw HTTP request and returns the raw response, or nil on failure or timeout.
    private static func send(_ request: Data, to url: URL, requiredInterfaceType: NWInterface.InterfaceType?) async -> Data? {
        guard let host = url.host,
              let number = port(of: url, location: url.absoluteString),
              let port = NWEndpoint.Port(rawValue: number) else { return nil }
        let params = NWParameters.tcp
        if let requiredInterfaceType {
            params.requiredInterfaceType = requiredInterfaceType
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)

        return await withTaskGroup(of: Data?.self) { group -> Data? in
            group.addTask { await Self.exchange(connection, request: request) }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next().flatMap { $0 }
            group.cancelAll()
            connection.cancel()
            return first
        }
    }

    static func request(for url: URL, method: String = "GET", extraHeaders: [String] = []) -> String {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var target = components?.percentEncodedPath ?? "/"
        if target.isEmpty {
            target = "/"
        }
        if let query = components?.percentEncodedQuery {
            target += "?" + query
        }
        let hostHeader = url.port.map { "\(url.host ?? ""):\($0)" } ?? (url.host ?? "")
        let headers = ["Host: \(hostHeader)", "Accept: text/xml", "Connection: close"] + extraHeaders
        return "\(method) \(target) HTTP/1.0\r\n" + headers.map { $0 + "\r\n" }.joined() + "\r\n"
    }

    /// The body of a complete HTTP response, or nil unless the status is 200, the body is
    /// not chunked and it fits ``UPnPDeviceDescription/maxBytes``.
    static func body(ofHTTPResponse response: Data) -> Data? {
        guard let result = statusAndBody(ofHTTPResponse: response), result.status == 200, !result.body.isEmpty else {
            return nil
        }
        return result.body
    }

    /// The status code and body of a complete HTTP response (the body may be empty), or nil
    /// when it is malformed, chunked, or the body exceeds ``UPnPDeviceDescription/maxBytes``.
    static func statusAndBody(ofHTTPResponse response: Data) -> (status: Int, body: Data)? {
        guard let separator = response.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: response[response.startIndex..<separator.lowerBound], encoding: .utf8) else {
            return nil
        }
        let lines = head.components(separatedBy: "\r\n")
        let status = lines.first?.split(separator: " ") ?? []
        guard status.count >= 2, status[0].hasPrefix("HTTP/1."), let code = Int(status[1]), (100...599).contains(code) else {
            return nil
        }
        let chunked = lines.dropFirst().contains { line in
            let lower = line.lowercased()
            return lower.hasPrefix("transfer-encoding:") && lower.contains("chunked")
        }
        guard !chunked else { return nil }
        let body = response[separator.upperBound...]
        guard body.count <= UPnPDeviceDescription.maxBytes else { return nil }
        return (code, Data(body))
    }

    private static func exchange(_ connection: NWConnection, request: Data) async -> Data? {
        let ready = await withNWConnection(connection, timeout: timeout, timeoutValue: false) { state in
            switch state {
            case .ready: return .completeKeepAlive(true)
            case .failed, .waiting, .cancelled: return .complete(false)
            default: return nil
            }
        }
        guard ready, !Task.isCancelled else { return nil }

        let sent = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            connection.send(content: request, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
        guard sent else { return nil }

        let limit = UPnPDeviceDescription.maxBytes + maxHeaderBytes
        var buffer = Data()
        while !Task.isCancelled {
            let (chunk, finished) = await withCheckedContinuation { (continuation: CheckedContinuation<(Data?, Bool), Never>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, isComplete, error in
                    continuation.resume(returning: (data, isComplete || error != nil))
                }
            }
            if let chunk {
                buffer.append(chunk)
            }
            guard buffer.count <= limit else { return nil }
            if finished {
                break
            }
        }
        return buffer.isEmpty ? nil : buffer
    }
}
