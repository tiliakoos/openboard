import Foundation

/**
 Run a command-line tool and read what it printed.

 ## Why this does not call `waitUntilExit`

 `Process.waitUntilExit()` on the main thread **runs the main run loop** while it waits.
 Called from inside `SessionRegistry.reconnect`, a mutating method on a stored property,
 it drained a queued `paint()`, which took a second mutating access to the same registry,
 and Swift's exclusivity checking aborted the process. The app died at launch,
 intermittently, depending on whether a repaint happened to be queued.

 Semaphores wait just as thoroughly and run nothing. They are signalled from background
 queues, so blocking the main thread here cannot deadlock against them.

 Output is read while the tool runs: one that prints more than a pipe holds would
 otherwise never exit.
 */
public enum Subprocess {
    public struct Output: Sendable {
        /// The tool ran and exited with status 0.
        public let ok: Bool
        /// Its stdout, whatever the status.
        public let text: String
        /// Its stderr, or why it could not be run.
        public let error: String

        public var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private final class Box: @unchecked Sendable { var data = Data() }

    /// - Parameter timeout: seconds before the tool is stopped and counted as failed.
    ///   Nil waits as long as it takes, for a script that may be waiting on a person
    ///   to answer a permission dialog.
    public static func run(
        _ path: String, _ arguments: [String], timeout: TimeInterval?
    ) -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipes = [Pipe(), Pipe()]
        process.standardOutput = pipes[0]
        process.standardError = pipes[1]
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch {
            return Output(ok: false, text: "", error: error.localizedDescription)
        }

        let boxes = [Box(), Box()]
        for (pipe, box) in zip(pipes, boxes) {
            let handle = pipe.fileHandleForReading
            DispatchQueue.global(qos: .userInitiated).async {
                box.data = handle.readDataToEndOfFile()
                finished.signal()
            }
        }

        let deadline = timeout.map { DispatchTime.now() + $0 } ?? .distantFuture
        for _ in 0..<3 where finished.wait(timeout: deadline) == .timedOut {
            // Stopping it is also what lets the two readers finish.
            process.terminate()
            return Output(ok: false, text: "", error: "timed out")
        }
        let text = boxes.map { String(data: $0.data, encoding: .utf8) ?? "" }
        return Output(ok: process.terminationStatus == 0, text: text[0], error: text[1])
    }

    public static func appleScript(_ script: String) -> Output {
        run("/usr/bin/osascript", ["-e", script], timeout: nil)
    }
}
