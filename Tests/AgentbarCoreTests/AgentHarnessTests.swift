import XCTest
import AgentbarCore

final class AgentHarnessTests: XCTestCase {
    func testQuoteHandlesQuotesAndMetacharacters() {
        XCTAssertEqual(ShellQuote.quote("plain-arg_1.txt"), "plain-arg_1.txt")
        XCTAssertEqual(ShellQuote.quote("it's $(rm -rf ~); `x`"), #"'it'\''s $(rm -rf ~); `x`'"#)
        XCTAssertEqual(ShellQuote.quote(""), "''")
        XCTAssertEqual(ShellQuote.quote("naïve"), "'naïve'")
    }

    func testClaudeTaskIsOneQuotedArgument() {
        let h = AgentHarness.named("claude")!
        let c = h.command(task: "Fix the bug in 'auth'; then test", autoEdit: true)
        XCTAssertEqual(c.line, #"claude --permission-mode acceptEdits 'Fix the bug in '\''auth'\''; then test'"#)
        XCTAssertFalse(c.typeTask)
    }

    func testFlagStyleAndTypedStyle() {
        XCTAssertEqual(AgentHarness.named("gemini")!.command(task: "hi there").line, "gemini -i 'hi there'")
        let oc = AgentHarness.named("opencode")!.command(task: "do it")
        XCTAssertEqual(oc.line, "opencode")
        XCTAssertTrue(oc.typeTask)
        XCTAssertEqual(AgentHarness.named("codex")!.command(task: nil).line, "codex")
    }

    func testResumeCommands() {
        XCTAssertEqual(AgentHarness.named("claude")!.command(task: nil, resume: true).line, "claude --continue")
        XCTAssertEqual(AgentHarness.named("codex")!.command(task: nil, resume: true).line, "codex resume --last")
        XCTAssertEqual(AgentHarness.named("kimi")!.command(task: "x y", resume: true).typeTask, true)
    }

    func testLookupByBinaryAndDefault() {
        XCTAssertEqual(AgentHarness.named("cursor-agent")?.id, "cursor")
        XCTAssertEqual(AgentHarness.named(nil)?.id, "claude")
        XCTAssertNil(AgentHarness.named("nope"))
    }

    func testSlug() {
        XCTAssertEqual(AgentSlug.make("Build the Login Page!"), "build-the-login-page")
        XCTAssertEqual(AgentSlug.make("--../x"), "x")
        XCTAssertEqual(AgentSlug.make("💥"), "agent")
    }
}

final class AgentResumeTests: XCTestCase {
    func testExactSessionAndSafeDirectory() {
        let id = UUID().uuidString
        XCTAssertEqual(AgentResume.command(provider: "Codex", id: id, cwd: "/tmp/my $dir"),
                       "cd -- '/tmp/my $dir' && codex resume " + id)
        XCTAssertEqual(AgentResume.command(provider: "Claude", id: id, cwd: "/tmp"),
                       "cd -- /tmp && claude --resume " + id)
        XCTAssertNil(AgentResume.command(provider: "Codex", id: id + "; echo", cwd: "/tmp"))
        XCTAssertNil(AgentResume.command(provider: "Codex", id: id, cwd: "/tmp/\nfoo"))
        XCTAssertNil(AgentResume.command(provider: "Unknown", id: id, cwd: "/tmp"))
    }
}
