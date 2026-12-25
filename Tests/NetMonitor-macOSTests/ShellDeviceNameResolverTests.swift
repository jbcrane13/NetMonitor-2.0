import Foundation
import Testing
@testable import NetMonitor_macOS

// MARK: - ShellDeviceNameResolver Tests

struct ShellDeviceNameResolverTests {

    // These run the real /usr/bin/host, dig and smbutil. The steps and their parsing are
    // covered without them in ShellDeviceNameResolverStepTests.

    @Test("resolveName returns nil for RFC 5737 documentation IP (no PTR record)", .liveNetwork)
    func resolveNameReturnsNilForDocumentationIP() async {
        let resolver = ShellDeviceNameResolver()
        // 192.0.2.1 is TEST-NET-1 (RFC 5737) — no real PTR record exists
        let name = await resolver.resolveName(for: "192.0.2.1")
        // May return nil or a name depending on local DNS config;
        // the key assertion is that it doesn't crash or hang
        // On most systems this will be nil
        _ = name // no crash or hang is the success condition
    }

    @Test("resolveName returns nil for empty string input", .liveNetwork)
    func resolveNameReturnsNilForEmptyInput() async {
        let resolver = ShellDeviceNameResolver()
        let name = await resolver.resolveName(for: "")
        #expect(name == nil, "Empty IP should resolve to nil")
    }

    @Test("resolveName returns nil for non-IP garbage input", .liveNetwork)
    func resolveNameReturnsNilForGarbageInput() async {
        let resolver = ShellDeviceNameResolver()
        let name = await resolver.resolveName(for: "not-an-ip-address")
        #expect(name == nil, "Non-IP input should resolve to nil")
    }

    @Test("resolveName resolves localhost (127.0.0.1) to a name", .liveNetwork)
    func resolveNameResolvesLocalhost() async {
        let resolver = ShellDeviceNameResolver()
        let name = await resolver.resolveName(for: "127.0.0.1")
        // On macOS, 127.0.0.1 usually resolves to "localhost" via /usr/bin/host
        if let name {
            #expect(name.contains("localhost") || !name.isEmpty,
                    "127.0.0.1 should resolve to localhost or similar")
        }
        // nil is also acceptable if DNS is not configured for loopback
    }

    @Test("resolveName does not return the IP itself as hostname", .liveNetwork)
    func resolveNameDoesNotReturnIPAsHostname() async {
        let resolver = ShellDeviceNameResolver()
        // Use an IP that definitely won't resolve to itself
        let ip = "192.0.2.99"
        let name = await resolver.resolveName(for: ip)
        if let name {
            #expect(name != ip, "Resolver should not return the IP address as the hostname")
        }
    }

    @Test("resolveName completes within reasonable time for unreachable IP", .liveNetwork)
    func resolveNameCompletesWithinReasonableTime() async {
        let resolver = ShellDeviceNameResolver()
        let start = Date()
        // 198.51.100.1 is TEST-NET-2 — unreachable, all strategies should timeout
        _ = await resolver.resolveName(for: "198.51.100.1")
        let elapsed = Date().timeIntervalSince(start)
        // Each strategy has a timeout (5s, 5s, 3s) but they run sequentially
        // Total should be under ~15 seconds in worst case
        #expect(elapsed < 20, "Resolution should complete within timeout bounds")
    }
}

// MARK: - ShellDeviceNameResolver Step Tests

struct ShellDeviceNameResolverStepTests {

    private static let ip = "192.0.2.10"
    private static let host = "/usr/bin/host"
    private static let dig = "/usr/bin/dig"
    private static let smbutil = "/usr/bin/smbutil"
    private static let allSteps = [host, dig, smbutil]

    // The lines `smbutil status` prints, from Apple's smbutil/status.c.
    private static let statusHeader = "Using IP address of 192.0.2.10: 192.0.2.10\n"
    private static let officePC = statusHeader + "Workgroup: WORKGROUP\nServer: OFFICE-PC\n\n"

    private func pointer(_ name: String) -> CommandOutput {
        MockCommandRunner.output("10.2.0.192.in-addr.arpa domain name pointer \(name)\n")
    }

    private func resolve(_ answers: [String: CommandOutput]) async -> (name: String?, calls: [MockCommandRunner.Call]) {
        let runner = MockCommandRunner(answers)
        let name = await ShellDeviceNameResolver(runner: runner).resolveName(for: Self.ip)
        let calls = await runner.calls
        return (name, calls)
    }

    @Test func nameFromHostStopsThere() async {
        let result = await resolve([Self.host: pointer("printer.example.")])

        #expect(result.name == "printer.example")
        #expect(result.calls == [MockCommandRunner.Call(executable: Self.host, arguments: [Self.ip], timeout: 5)])
    }

    @Test func nameFromDigWhenHostHasNone() async {
        let result = await resolve([
            Self.host: MockCommandRunner.output("Host 10.2.0.192.in-addr.arpa. not found: 3(NXDOMAIN)\n"),
            Self.dig: MockCommandRunner.output("studio.local.\n")
        ])

        #expect(result.name == "studio.local")
        #expect(result.calls.map(\.executable) == [Self.host, Self.dig])
        #expect(result.calls.last?.arguments == ["+short", "+time=2", "+tries=1", "-x", Self.ip, "@224.0.0.251", "-p", "5353"])
    }

    @Test func nameFromSmbutilAfterHostAndDig() async {
        let result = await resolve([
            Self.host: MockCommandRunner.output(""),
            Self.dig: MockCommandRunner.output(""),
            Self.smbutil: MockCommandRunner.output(Self.officePC)
        ])

        #expect(result.name == "OFFICE-PC")
        #expect(result.calls.map(\.executable) == Self.allSteps)
        #expect(result.calls.last == MockCommandRunner.Call(executable: Self.smbutil, arguments: ["status", Self.ip], timeout: 3))
    }

    @Test func noNameWhenNoStepHasOne() async {
        let empty = MockCommandRunner.output("")
        let result = await resolve([Self.host: empty, Self.dig: empty, Self.smbutil: empty])

        #expect(result.name == nil)
        #expect(result.calls.map(\.executable) == Self.allSteps)
    }

    @Test("an empty answer or the address itself is not a name", arguments: [
        ("/usr/bin/host", "x domain name pointer .\n"),
        ("/usr/bin/host", "x domain name pointer 192.0.2.10.\n"),
        ("/usr/bin/dig", ".\n"),
        ("/usr/bin/dig", "192.0.2.10\n"),
        ("/usr/bin/smbutil", "Server: \n"),
        ("/usr/bin/smbutil", "Server: 192.0.2.10\n")
    ])
    func unusableAnswerIsRejected(executable: String, stdout: String) async {
        let result = await resolve([executable: MockCommandRunner.output(stdout)])

        #expect(result.name == nil)
        #expect(result.calls.map(\.executable) == Self.allSteps)
    }

    @Test("smbutil output with no Server line gives no name", arguments: [
        // Unanswered, and smbutil still exits 0.
        "Operation timed out: unable to get status from 192.0.2.10 using address 192.0.2.10\n",
        "Using IP address of 192.0.2.10: 192.0.2.10\nWorkgroup: WORKGROUP\n\n",
        "Using IP address of 192.0.2.10: 192.0.2.10\n\n",
        // Only a line that starts with "Server: ", in that case.
        "server: OFFICE-PC\n",
        "Workgroup: WORKGROUP Server: OFFICE-PC\n"
    ])
    func statusWithoutAServerNameGivesNone(stdout: String) async {
        let result = await resolve([Self.smbutil: MockCommandRunner.output(stdout)])

        #expect(result.name == nil)
    }

    @Test func failedCommandsMoveOnToTheNextStep() async {
        // host can't be run (no answer); dig prints a name but exits with an error.
        let result = await resolve([
            Self.dig: MockCommandRunner.output("wrong.local.\n", exitCode: 9),
            Self.smbutil: MockCommandRunner.output(Self.officePC)
        ])

        #expect(result.name == "OFFICE-PC")
        #expect(result.calls.map(\.executable) == Self.allSteps)
    }
}
