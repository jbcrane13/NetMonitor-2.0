//
//  DNSLookupToolViewModel.swift
//  NetMonitor
//

import Foundation
import NetMonitorCore
import Observation

/// Runs the DNS Lookup tool's query through `dig` and holds what it answered.
@MainActor
@Observable
final class DNSLookupToolViewModel {
    private(set) var isRunning = false
    private(set) var results: [String] = []
    /// The record type `results` answer; the picker may have changed since.
    private(set) var queriedType: DNSRecordType = .a
    private(set) var queriedHost = ""
    private(set) var errorMessage: String?

    private var lookupTask: Task<Void, Never>?
    /// Makes the runner for one lookup.
    private let makeRunner: () -> any CommandRunning

    init(makeRunner: @escaping () -> any CommandRunning = { ShellCommandRunner() }) {
        self.makeRunner = makeRunner
    }

    /// Starts a lookup. The returned task ends when its answer is in; nil for an empty hostname.
    @discardableResult
    func lookup(hostname: String, recordType: DNSRecordType) -> Task<Void, Never>? {
        guard !hostname.isEmpty else { return nil }

        queriedType = recordType
        queriedHost = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        isRunning = true
        results.removeAll()
        errorMessage = nil

        let runner = makeRunner()
        lookupTask = Task {
            do {
                let output = try await runner.run(
                    "/usr/bin/dig",
                    arguments: ["+short", recordType.rawValue, hostname],
                    timeout: 10
                )
                // A lookup dismissed after the runner settled its result writes nothing (#856).
                guard !Task.isCancelled else { return }
                let lines = output.stdout
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty && !$0.hasPrefix(";") } // ";" starts dig's own remarks

                if output.exitCode != 0 {
                    errorMessage = "DNS lookup for \(hostname) failed (dig exit \(output.exitCode))"
                } else if lines.isEmpty {
                    errorMessage = "No \(recordType.rawValue) records found for \(hostname)"
                } else {
                    results = lines
                }
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            isRunning = false
        }
        return lookupTask
    }

    func cancel() {
        lookupTask?.cancel()
        lookupTask = nil
        isRunning = false
    }

    func clear() {
        results.removeAll()
        errorMessage = nil
    }
}
