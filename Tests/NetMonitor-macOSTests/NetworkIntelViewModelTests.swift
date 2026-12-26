import Testing
@testable import NetMonitor_macOS

@Suite("NetworkIntelViewModel")
@MainActor
struct NetworkIntelViewModelTests {
    private let netstat = "/usr/sbin/netstat"
    private let dig = "/usr/bin/dig"

    /// One line per state, two of them established. Documentation addresses only.
    private let connections = """
    Active Internet connections
    Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)
    tcp4       0      0  192.0.2.10.50000       198.51.100.1.443       ESTABLISHED
    tcp4       0      0  192.0.2.10.50001       198.51.100.2.443       ESTABLISHED
    tcp4       0      0  192.0.2.10.50002       198.51.100.3.443       TIME_WAIT
    tcp4       0      0  192.0.2.10.50003       198.51.100.4.443       CLOSE_WAIT
    tcp4       0      0  192.0.2.10.50004       198.51.100.5.443       FIN_WAIT_1
    tcp4       0      0  192.0.2.10.50005       198.51.100.6.443       SYN_SENT
    tcp4       0      0  192.0.2.10.50006       198.51.100.7.443       CLOSED
    """

    private func runner(netstat output: String? = nil, digAnswers: Bool = true) -> MockCommandRunner {
        var answers: [String: CommandOutput] = [:]
        answers[netstat] = output.map { MockCommandRunner.output($0) }
        if digAnswers {
            answers[dig] = MockCommandRunner.output("198.51.100.1\n")
        }
        return MockCommandRunner(answers)
    }

    private func viewModel(_ commands: MockCommandRunner, resolver: String?) -> NetworkIntelViewModel {
        NetworkIntelViewModel(makeRunner: { commands }, resolverConfiguration: { resolver })
    }

    @Test func startsLoadingWithNothingToShow() {
        let card = viewModel(runner(), resolver: nil)

        #expect(card.isLoading)
        #expect(card.counts == .init())
        #expect(card.dnsResolver == "—")
        #expect(card.dnsHealth == .unknown)
        #expect(card.recentEvents.isEmpty)
    }

    @Test func updateCountsConnectionsByState() async {
        let card = viewModel(runner(netstat: connections), resolver: nil)

        await card.update()

        #expect(card.counts == .init(active: 6, established: 2, listening: 0, timeWait: 1))
        #expect(!card.isLoading)
    }

    /// Without `-a`, netstat leaves listening sockets out and LISTENING reads 0 (#855).
    @Test func netstatAsksForListeningSocketsToo() async {
        let commands = runner()
        let card = viewModel(commands, resolver: nil)

        await card.update()

        let call = MockCommandRunner.Call(executable: netstat, arguments: ["-a", "-n", "-p", "tcp"], timeout: 5)
        #expect(await commands.calls.first == call)
    }

    @Test func listenersAreCountedApartFromActiveConnections() {
        let counts = NetworkIntelViewModel.connectionCounts(netstat: """
        tcp4       0      0  *.22                   *.*                    LISTEN
        tcp6       0      0  *.22                   *.*                    LISTEN
        tcp4       0      0  192.0.2.10.50000       198.51.100.1.443       ESTABLISHED
        """)

        #expect(counts == .init(active: 1, established: 1, listening: 2, timeWait: 0))
    }

    /// macOS prints SYN_RCVD, not SYN_RECEIVED (#855).
    @Test func aHalfOpenIncomingConnectionIsActive() {
        let counts = NetworkIntelViewModel.connectionCounts(netstat: """
        tcp4       0      0  192.0.2.10.22          198.51.100.1.50000     SYN_RCVD
        """)

        #expect(counts.active == 1)
    }

    @Test func aFailedNetstatKeepsTheLastCounts() async {
        let commands = runner(netstat: connections)
        let card = viewModel(commands, resolver: nil)
        await card.update()

        await commands.answer(netstat, with: nil)
        await card.update()

        #expect(card.counts?.active == 6)
    }

    /// netstat that succeeds and prints nothing told us nothing: not four zeros, not "nominal" (#855).
    @Test(arguments: ["", "\n"])
    func anEmptyNetstatReadsAsUnknown(output: String) async {
        let commands = runner(netstat: connections)
        let card = viewModel(commands, resolver: nil)
        await card.update()

        await commands.answer(netstat, with: MockCommandRunner.output(output))
        await card.update()

        #expect(card.counts == nil)
        #expect(card.recentEvents.map(\.text) == ["Connection counts unavailable"])
        #expect(card.recentEvents.map(\.severity) == [.neutral])
    }

    /// Headers and no connections is a real zero.
    @Test func aNetstatWithNoConnectionsCountsZero() async {
        let card = viewModel(runner(netstat: "Active Internet connections\nProto Recv-Q Send-Q  Local Address\n"), resolver: nil)

        await card.update()

        #expect(card.counts == .init())
        #expect(card.recentEvents.map(\.text) == ["All systems nominal"])
    }

    @Test func resolverIsTheFirstNameserverAndStaysWhenNoneIsListed() async {
        var configuration = "# comment\nsearch example.com\nnameserver 192.0.2.53\nnameserver 192.0.2.54\n"
        let commands = runner()
        let viewModel = NetworkIntelViewModel(makeRunner: { commands }, resolverConfiguration: { configuration })

        await viewModel.update()
        #expect(viewModel.dnsResolver == "192.0.2.53")

        configuration = "search example.com\n"
        await viewModel.update()
        #expect(viewModel.dnsResolver == "192.0.2.53")
    }

    @Test func timesOneDigLookup() async {
        let commands = runner()
        let card = viewModel(commands, resolver: nil)

        await card.update()

        #expect(card.dnsLatencyMs != nil)
        let call = MockCommandRunner.Call(executable: dig, arguments: ["+time=2", "+tries=1", "+short", "apple.com"], timeout: 3)
        #expect(await commands.calls.contains(call))
    }

    /// As the card did before the move: no load shares a runner with another.
    @Test func everyCommandGetsItsOwnRunner() async {
        let commands = runner()
        var made = 0
        let card = NetworkIntelViewModel(
            makeRunner: {
                made += 1
                return commands
            },
            resolverConfiguration: { nil }
        )

        await card.update()
        await card.update()

        #expect(made == 4)
        #expect(await commands.calls.count == 4)
    }

    @Test func aDigThatCannotRunGivesNoLatency() async {
        let commands = runner()
        let card = viewModel(commands, resolver: nil)
        await card.update()

        await commands.answer(dig, with: nil)
        await card.update()

        #expect(card.dnsLatencyMs == nil)
        #expect(card.dnsHealth == .unknown)
    }

    @Test(arguments: [
        (19.9, NetworkIntelViewModel.DNSHealth.good),
        (20, .fair),
        (50, .slow),
        (100, .bad)
    ])
    func dnsHealthThresholds(latency: Double, health: NetworkIntelViewModel.DNSHealth) {
        #expect(NetworkIntelViewModel.DNSHealth(latencyMs: latency) == health)
    }

    @Test func quietNetworkReadsAsNominal() {
        let events = NetworkIntelViewModel.events(
            counts: .init(active: 70, established: 50, listening: 0, timeWait: 20), dnsLatencyMs: 50, time: "09:30"
        )

        #expect(events.map(\.text) == ["All systems nominal"])
        #expect(events.map(\.severity) == [.success])
        #expect(events.map(\.time) == ["09:30"])
    }

    @Test func eachLimitPassedAddsItsEvent() {
        let events = NetworkIntelViewModel.events(
            counts: .init(active: 72, established: 51, listening: 0, timeWait: 21), dnsLatencyMs: 50.9, time: "09:30"
        )

        #expect(events.map(\.text) == [
            "51 active connections — high load",
            "21 connections in TIME_WAIT",
            "DNS latency elevated: 50ms"
        ])
        #expect(events.map(\.severity) == [.warning, .neutral, .warning])
    }
}
