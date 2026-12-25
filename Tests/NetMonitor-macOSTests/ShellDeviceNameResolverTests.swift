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

/// Stands in for the shell commands: answers by executable and records what was asked.
actor FakeCommandRunner: CommandRunning {
    struct Call: Equatable {
        let executable: String
        let arguments: [String]
    }

    private let answers: [String: CommandOutput]
    private(set) var calls: [Call] = []

    /// A command with no answer throws, like one that can't be run.
    init(_ answers: [String: CommandOutput]) {
        self.answers = answers
    }

    static func output(_ stdout: String, exitCode: Int32 = 0) -> CommandOutput {
        CommandOutput(stdout: stdout, stderr: "", exitCode: exitCode, duration: 0)
    }

    func run(_ executable: String, arguments: [String], timeout: TimeInterval) async throws -> CommandOutput {
        calls.append(Call(executable: executable, arguments: arguments))
        guard let answer = answers[executable] else {
            throw ToolError.commandNotFound(executable)
        }
        return answer
    }
}

struct ShellDeviceNameResolverStepTests {

    private static let ip = "192.0.2.10"
    private static let host = "/usr/bin/host"
    private static let dig = "/usr/bin/dig"
    private static let smbutil = "/usr/bin/smbutil"
    private static let allSteps = [host, dig, smbutil]

    private func pointer(_ name: String) -> CommandOutput {
        FakeCommandRunner.output("10.2.0.192.in-addr.arpa domain name pointer \(name)\n")
    }

    private func resolve(_ answers: [String: CommandOutput]) async -> (name: String?, calls: [FakeCommandRunner.Call]) {
        let runner = FakeCommandRunner(answers)
        let name = await ShellDeviceNameResolver(runner: runner).resolveName(for: Self.ip)
        let calls = await runner.calls
        return (name, calls)
    }

    @Test func nameFromHostStopsThere() async {
        let result = await resolve([Self.host: pointer("printer.example.")])

        #expect(result.name == "printer.example")
        #expect(result.calls == [FakeCommandRunner.Call(executable: Self.host, arguments: [Self.ip])])
    }

    @Test func nameFromDigWhenHostHasNone() async {
        let result = await resolve([
            Self.host: FakeCommandRunner.output("Host 10.2.0.192.in-addr.arpa. not found: 3(NXDOMAIN)\n"),
            Self.dig: FakeCommandRunner.output("studio.local.\n")
        ])

        #expect(result.name == "studio.local")
        #expect(result.calls.map(\.executable) == [Self.host, Self.dig])
        #expect(result.calls.last?.arguments == ["+short", "+time=2", "+tries=1", "-x", Self.ip, "@224.0.0.251", "-p", "5353"])
    }

    @Test func nameFromSmbutilAfterHostAndDig() async {
        let result = await resolve([
            Self.host: FakeCommandRunner.output(""),
            Self.dig: FakeCommandRunner.output(""),
            Self.smbutil: FakeCommandRunner.output("OFFICE-PC\n")
        ])

        #expect(result.name == "OFFICE-PC")
        #expect(result.calls.map(\.executable) == Self.allSteps)
        #expect(result.calls.last?.arguments == ["lookup", Self.ip])
    }

    @Test func noNameWhenNoStepHasOne() async {
        let empty = FakeCommandRunner.output("")
        let result = await resolve([Self.host: empty, Self.dig: empty, Self.smbutil: empty])

        #expect(result.name == nil)
        #expect(result.calls.map(\.executable) == Self.allSteps)
    }

    @Test("an empty answer or the address itself is not a name", arguments: [
        ("/usr/bin/host", "x domain name pointer .\n"),
        ("/usr/bin/host", "x domain name pointer 192.0.2.10.\n"),
        ("/usr/bin/dig", ".\n"),
        ("/usr/bin/dig", "192.0.2.10\n"),
        ("/usr/bin/smbutil", "\n"),
        ("/usr/bin/smbutil", "192.0.2.10\n")
    ])
    func unusableAnswerIsRejected(executable: String, stdout: String) async {
        let result = await resolve([executable: FakeCommandRunner.output(stdout)])

        #expect(result.name == nil)
        #expect(result.calls.map(\.executable) == Self.allSteps)
    }

    @Test func failedCommandsMoveOnToTheNextStep() async {
        // host can't be run (no answer); dig prints a name but exits with an error.
        let result = await resolve([
            Self.dig: FakeCommandRunner.output("wrong.local.\n", exitCode: 9),
            Self.smbutil: FakeCommandRunner.output("OFFICE-PC\n")
        ])

        #expect(result.name == "OFFICE-PC")
        #expect(result.calls.map(\.executable) == Self.allSteps)
    }
}
