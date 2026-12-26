import Foundation
import NetMonitorCore
import Testing
@testable import NetMonitor_macOS

@Suite("DNSLookupToolViewModel")
@MainActor
struct DNSLookupToolViewModelTests {
    private let dig = "/usr/bin/dig"

    private func commands(answering stdout: String?) -> MockCommandRunner {
        var answers: [String: CommandOutput] = [:]
        answers[dig] = stdout.map { MockCommandRunner.output($0) }
        return MockCommandRunner(answers)
    }

    private func viewModel(_ commands: MockCommandRunner) -> DNSLookupToolViewModel {
        DNSLookupToolViewModel(makeRunner: { commands })
    }

    @Test func asksDigForTheTypeAndListsItsLines() async {
        let commands = commands(answering: "  example.com.\t60\tIN\tMX\t10 mail.example.com. \n\nexample.com.\t60\tIN\tMX\t20 backup.example.com.\n")
        let tool = viewModel(commands)

        await tool.lookup(hostname: "example.com", recordType: .mx)?.value

        let format = ["+noall", "+answer", "+comments", "+noshort", "+ttlid", "+class", "+nomultiline", "+noqr"]
        let call = MockCommandRunner.Call(executable: dig, arguments: format + ["MX", "example.com"], timeout: 10)
        #expect(await commands.calls == [call])
        #expect(tool.results == ["10 mail.example.com.", "20 backup.example.com."])
        #expect(tool.errorMessage == nil)
        #expect(!tool.isRunning)
    }

    @Test func isRunningUntilTheAnswerIsIn() async {
        let tool = viewModel(commands(answering: "192.0.2.1\n"))

        let task = tool.lookup(hostname: "example.com", recordType: .a)
        #expect(tool.isRunning)
        await task?.value
        #expect(!tool.isRunning)
    }

    @Test func noLinesSaysNoRecordsWereFound() async {
        let tool = viewModel(commands(answering: "\n"))

        await tool.lookup(hostname: "example.com", recordType: .aaaa)?.value

        #expect(tool.results.isEmpty)
        #expect(tool.errorMessage == "No AAAA records found for example.com")
    }

    @Test func aCommandThatFailsShowsItsError() async {
        let tool = viewModel(commands(answering: nil))

        await tool.lookup(hostname: "example.com", recordType: .a)?.value

        #expect(tool.errorMessage == ToolError.commandNotFound(dig).localizedDescription)
        #expect(!tool.isRunning)
    }

    @Test func theNextLookupReplacesTheLastAnswer() async {
        let commands = commands(answering: "192.0.2.1\n")
        let tool = viewModel(commands)
        await tool.lookup(hostname: "example.com", recordType: .a)?.value

        await commands.answer(dig, with: MockCommandRunner.output(""))
        await tool.lookup(hostname: " example.org ", recordType: .txt)?.value

        #expect(tool.results.isEmpty)
        #expect(tool.queriedType == .txt)
        #expect(tool.queriedHost == "example.org")
    }

    @Test func anEmptyHostnameDoesNothing() async {
        let commands = commands(answering: "192.0.2.1\n")
        let tool = viewModel(commands)

        #expect(tool.lookup(hostname: "", recordType: .a) == nil)
        #expect(!tool.isRunning)
        #expect(await commands.calls.isEmpty)
    }

    @Test func clearRemovesTheAnswer() async {
        let tool = viewModel(commands(answering: "192.0.2.1\n"))
        await tool.lookup(hostname: "example.com", recordType: .a)?.value

        tool.clear()

        #expect(tool.results.isEmpty)
        #expect(tool.errorMessage == nil)
    }

    // MARK: - A failed lookup is not an answer (#856)

    @Test func aFailedDigShowsAnErrorNotItsOutput() async {
        let output = MockCommandRunner.output(";; connection timed out; no servers could be reached\n", exitCode: 9)
        let tool = viewModel(MockCommandRunner([dig: output]))

        await tool.lookup(hostname: "example.com", recordType: .a)?.value

        #expect(tool.results.isEmpty)
        #expect(tool.errorMessage == "DNS lookup for example.com failed (dig exit 9)")
    }

    @Test func aFailedDigThatPrintsNothingIsNotNoRecords() async {
        let tool = viewModel(MockCommandRunner([dig: MockCommandRunner.output("", exitCode: 10)]))

        await tool.lookup(hostname: "a..com", recordType: .a)?.value

        #expect(tool.errorMessage == "DNS lookup for a..com failed (dig exit 10)")
    }

    @Test func digsCommentLinesAreNotRecords() async {
        let tool = viewModel(commands(answering: ";; Truncated, retrying in TCP mode.\n192.0.2.1\n"))

        await tool.lookup(hostname: "example.com", recordType: .a)?.value

        #expect(tool.results == ["192.0.2.1"])
    }

    // MARK: - A dismissed lookup writes nothing (#856)

    @Test(arguments: [true, false])
    func aDismissedLookupLeavesTheStateAlone(succeeds: Bool) async throws {
        let held = HeldRunner(output: succeeds ? MockCommandRunner.output("192.0.2.1\n") : nil)
        let tool = DNSLookupToolViewModel(makeRunner: { held })
        let task = tool.lookup(hostname: "example.com", recordType: .a)

        let deadline = ContinuousClock.now + .seconds(5)
        while await !held.isHolding, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let reached = await held.isHolding
        tool.cancel()
        // Before any failure can return: no call is left suspended, now or later.
        await held.deliver()
        await task?.value

        #expect(reached, "the lookup never reached the runner")
        #expect(tool.results.isEmpty)
        #expect(tool.errorMessage == nil)
        #expect(!tool.isRunning)
    }
}

/// Holds its answer until `deliver()`, whether or not the caller was cancelled: the runner
/// has already decided on a result by the time the view is dismissed. Nil output throws.
private actor HeldRunner: CommandRunning {
    private let output: CommandOutput?
    private var call: CheckedContinuation<Void, Never>?
    private var delivered = false

    init(output: CommandOutput?) {
        self.output = output
    }

    func run(_ executable: String, arguments _: [String], timeout _: TimeInterval) async throws -> CommandOutput {
        if !delivered {
            await withCheckedContinuation { call = $0 }
        }
        guard let output else { throw ToolError.commandNotFound(executable) }
        return output
    }

    /// True once `run` is suspended: a cancel from then on is too late to stop the call.
    var isHolding: Bool {
        call != nil
    }

    /// Answers the held call, and lets a later one straight through.
    func deliver() {
        delivered = true
        call?.resume()
        call = nil
    }
}
