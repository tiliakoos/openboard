import Foundation
import OpenBoardKit

func runSubprocessTests() {
    test("a tool's output, errors and status all come back") {
        let good = Subprocess.run("/bin/echo", ["hello"], timeout: 5)
        expect(good.ok)
        expectEqual(good.trimmed, "hello")

        let bad = Subprocess.run("/bin/sh", ["-c", "echo out; echo why >&2; exit 3"], timeout: 5)
        expect(!bad.ok)
        expectEqual(bad.trimmed, "out")
        expectEqual(bad.error, "why\n")

        expect(!Subprocess.run("/no/such/tool", [], timeout: 5).ok)
    }

    test("output larger than a pipe holds does not hang") {
        let big = Subprocess.run("/bin/sh", ["-c", "yes | head -c 300000 | tee /dev/stderr"], timeout: 5)
        expectEqual(big.text.count, 300_000)
        expectEqual(big.error.count, 300_000)
    }

    test("a tool that never answers is given up on") {
        let started = Date()
        expect(!Subprocess.run("/bin/sleep", ["30"], timeout: 0.2).ok)
        expect(Date().timeIntervalSince(started) < 5)
    }
}
