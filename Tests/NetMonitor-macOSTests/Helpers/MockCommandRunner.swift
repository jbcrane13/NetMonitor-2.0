import Foundation
@testable import NetMonitor_macOS

/// Stands in for the shell commands: answers by executable and records what was asked.
actor MockCommandRunner: CommandRunning {
    struct Call: Equatable {
        let executable: String
        let arguments: [String]
        let timeout: TimeInterval
    }

    private var answers: [String: CommandOutput]
    private(set) var calls: [Call] = []

    /// A command with no answer throws, like one that can't be run.
    init(_ answers: [String: CommandOutput]) {
        self.answers = answers
    }

    /// Changes what a command answers from now on; nil makes it throw.
    func answer(_ executable: String, with output: CommandOutput?) {
        answers[executable] = output
    }

    static func output(_ stdout: String, exitCode: Int32 = 0) -> CommandOutput {
        CommandOutput(stdout: stdout, stderr: "", exitCode: exitCode, duration: 0)
    }

    func run(_ executable: String, arguments: [String], timeout: TimeInterval) async throws -> CommandOutput {
        calls.append(Call(executable: executable, arguments: arguments, timeout: timeout))
        guard let answer = answers[executable] else {
            throw ToolError.commandNotFound(executable)
        }
        return answer
    }
}
