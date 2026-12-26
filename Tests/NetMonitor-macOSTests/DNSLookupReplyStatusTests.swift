import AppKit
import NetMonitorCore
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// What `dig` printed for one query, asked with `+short` (what the tool read before #884) and with the reply status.
struct DigReply: Sendable {
    let type: DNSRecordType
    let short: String
    let full: String
}

/// A DNS server that fails or refuses is not a name without records (#884).
@Suite("DNSLookupToolViewModel reply status", .serialized)
@MainActor
struct DNSLookupReplyStatusTests {
    private let dig = "/usr/bin/dig"
    private let host = "host.example.test"

    private func runner(_ reply: DigReply) -> MockCommandRunner {
        MockCommandRunner([dig: MockCommandRunner.output(reply.full)])
    }

    @Test(arguments: DigReplies.withRecords)
    func recordsReadAsShortPrintedThem(reply: DigReply) async {
        let commands = runner(reply)
        let tool = DNSLookupToolViewModel(makeRunner: { commands })

        await tool.lookup(hostname: host, recordType: reply.type)?.value

        #expect(tool.results == reply.short.split(separator: "\n").map(String.init))
        #expect(tool.errorMessage == nil)
        let asked = ["+noall", "+answer", "+comments", reply.type.rawValue, host]
        #expect(await commands.calls == [MockCommandRunner.Call(executable: dig, arguments: asked, timeout: 10)])
    }

    @Test(arguments: [
        (DigReplies.servfail, "The DNS server couldn't answer (SERVFAIL)."),
        (DigReplies.refused, "The DNS server refused the request (REFUSED)."),
        (DigReplies.nxdomain, "This name doesn't exist (NXDOMAIN)."),
        (DigReplies.notimp, "DNS lookup for host.example.test failed (NOTIMP)"),
        (DigReplies.noAnswers, "No A records found for host.example.test")
    ])
    func anEmptyAnswerIsSaidByItsStatus(reply: DigReply, message: String) async {
        let commands = runner(reply)
        let tool = DNSLookupToolViewModel(makeRunner: { commands })

        await tool.lookup(hostname: host, recordType: .a)?.value

        #expect(tool.results.isEmpty)
        #expect(tool.errorMessage == message)
    }

    /// The tool as a user sees it: the last name is filled in, Lookup is pressed, the message is read.
    @Test func lookupOnScreenSaysTheServerRefused() async throws {
        let key = "netmonitor.lastUsedTarget"
        let saved = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set(host, forKey: key)
        readTextAsAccessibility(true)
        let commands = runner(DigReplies.refused)
        let hosted = HostedWindow()
        defer {
            hosted.close()
            readTextAsAccessibility(false)
            UserDefaults.standard.set(saved, forKey: key)
        }
        hosted.show(DNSLookupToolView(viewModel: DNSLookupToolViewModel(makeRunner: { commands })))

        // Lookup is disabled until the name is in the field.
        try await HostedWindow.waitUntil("the name is filled in") { hosted.text("dns_textfield_hostname") == host }
        _ = hosted.element("dns_button_lookup")?.perform(NSSelectorFromString("accessibilityPerformPress"))
        try await HostedWindow.waitUntil("the refusal is on screen") { hosted.text("dns_label_error") != nil }

        #expect(hosted.text("dns_label_error") == "The DNS server refused the request (REFUSED).")
    }

    /// SwiftUI builds its plain texts' accessibility elements only when an assistive client asks; this
    /// asks, in this process only.
    private func readTextAsAccessibility(_ on: Bool) {
        NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: on as NSNumber, with: "AXEnhancedUserInterface"
        )
    }
}

extension HostedWindow {
    fileprivate func element(_ identifier: String) -> NSObject? {
        var queue: [Any] = [window]
        var visited = Set<ObjectIdentifier>()
        while let next = queue.popLast() {
            guard let object = next as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { continue }
            if read("accessibilityIdentifier", of: object) as? String == identifier {
                return object
            }
            queue += read("accessibilityChildren", of: object) as? [Any] ?? []
            queue += (object as? NSView)?.subviews ?? []
        }
        return nil
    }

    /// The words of the text with this identifier.
    fileprivate func text(_ identifier: String) -> String? {
        element(identifier).flatMap { (read("accessibilityValue", of: $0) ?? read("accessibilityLabel", of: $0)) as? String }
    }

    private func read(_ name: String, of object: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }
}
