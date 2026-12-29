import Foundation
import XCTest
@testable import IMUCore

final class BoundedProcessRunnerTests: XCTestCase {
  private var scratch: URL!

  override func setUpWithError() throws {
    scratch = FileManager.default.temporaryDirectory
      .appendingPathComponent("imu-bpr-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let scratch {
      try? FileManager.default.removeItem(at: scratch)
    }
  }

  // MARK: - F-H1: chatty child must not deadlock

  func testChattyStderrDoesNotDeadlockAndIsFullyCaptured() throws {
    // ~200 KB of stderr — well past the ~64 KB kernel pipe buffer that would
    // deadlock the old `waitUntilExit()`-before-drain code.
    let script = try makeScript(
      "chatty.sh",
      """
      #!/usr/bin/env bash
      head -c 200000 /dev/zero | tr '\\0' 'X' >&2
      printf '%s' '{"schema_version":1,"recovered":{"text_b64":"aGVsbG8="}}'
      exit 0
      """
    )
    let runner = BoundedProcessRunner(timeout: 30, terminationGrace: 2, outputByteCap: 4 * 1024 * 1024)

    let started = Date()
    let result = runner.run(executableURL: script, arguments: [])
    let elapsed = Date().timeIntervalSince(started)

    XCTAssertEqual(result.outcome, .exited(code: 0))
    XCTAssertEqual(result.stderr.count, 200_000, "full stderr should be captured, not deadlocked")
    XCTAssertFalse(result.stderrTruncated)
    XCTAssertTrue(String(data: result.stdout, encoding: .utf8)?.contains("text_b64") == true)
    XCTAssertLessThan(elapsed, 15, "chatty child should return quickly, not hang")
  }

  // MARK: - F-H2: hung child must time out, be killed, and free the caller

  func testHangingChildTimesOutIsKilledAndRunnerStaysUsable() throws {
    let markers = scratch.appendingPathComponent("markers", isDirectory: true)
    try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
    // Writes `started`, then blocks in `sleep` (a grandchild holding the
    // stdout/stderr write ends), then would write `done` — which must never
    // happen because we terminate bash first, then kill the whole group.
    let hang = try makeScript(
      "hang.sh",
      """
      #!/usr/bin/env bash
      echo started > "$1/started"
      sleep 10
      echo done > "$1/done"
      """
    )
    // 3 s, not 1 s: under `swift test --parallel` a loaded host can take over a
    // second just to exec bash, so the child had not written `started` yet and
    // the follow-up ok.sh run timed out too. Still far below the 10 s sleep.
    let runner = BoundedProcessRunner(timeout: 3, terminationGrace: 0.5, outputByteCap: 1024)

    let started = Date()
    let result = runner.run(executableURL: hang, arguments: [markers.path])
    let elapsed = Date().timeIntervalSince(started)

    XCTAssertEqual(result.outcome, .timedOut)
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: markers.appendingPathComponent("started").path),
      "child should have started"
    )
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: markers.appendingPathComponent("done").path),
      "child must be killed before it finishes sleeping"
    )
    // Must return promptly: timeout(3) + SIGTERM grace(0.5) + reap(0.5) + two
    // bounded drains(0.5 each) + slack.
    XCTAssertLessThan(elapsed, 8, "timeout path must not hang on a lingering grandchild")

    // The runner is stateless and must work again right after a timeout.
    let ok = try makeScript("ok.sh", "#!/usr/bin/env bash\nprintf ok\nexit 0\n")
    let second = runner.run(executableURL: ok, arguments: [])
    XCTAssertEqual(second.outcome, .exited(code: 0))
    XCTAssertEqual(String(data: second.stdout, encoding: .utf8), "ok")
  }

  // MARK: - normal success + non-zero exit

  func testSuccessfulRunCapturesBothStreams() throws {
    let script = try makeScript(
      "streams.sh",
      """
      #!/usr/bin/env bash
      printf '%s' 'OUT'
      printf '%s' 'ERR' >&2
      exit 0
      """
    )
    let result = BoundedProcessRunner(timeout: 10, terminationGrace: 1).run(executableURL: script, arguments: [])
    XCTAssertEqual(result.outcome, .exited(code: 0))
    XCTAssertEqual(String(data: result.stdout, encoding: .utf8), "OUT")
    XCTAssertEqual(String(data: result.stderr, encoding: .utf8), "ERR")
    XCTAssertFalse(result.stdoutTruncated)
    XCTAssertFalse(result.stderrTruncated)
  }

  func testNonZeroExitIsReported() throws {
    let script = try makeScript(
      "fail.sh",
      """
      #!/usr/bin/env bash
      printf '%s' 'partial'
      exit 42
      """
    )
    let result = BoundedProcessRunner(timeout: 10, terminationGrace: 1).run(executableURL: script, arguments: [])
    XCTAssertEqual(result.outcome, .exited(code: 42))
    XCTAssertEqual(String(data: result.stdout, encoding: .utf8), "partial")
  }

  // MARK: - byte cap / truncation

  func testOutputByteCapTruncatesAndFlags() throws {
    let script = try makeScript(
      "big.sh",
      """
      #!/usr/bin/env bash
      head -c 4096 /dev/zero | tr '\\0' 'Y'
      exit 0
      """
    )
    let result = BoundedProcessRunner(timeout: 10, terminationGrace: 1, outputByteCap: 1024)
      .run(executableURL: script, arguments: [])
    XCTAssertEqual(result.outcome, .exited(code: 0))
    XCTAssertEqual(result.stdout.count, 1024, "output must be capped at outputByteCap")
    XCTAssertTrue(result.stdoutTruncated)
  }

  // MARK: - clean exit while a grandchild keeps the pipe open

  func testCleanExitWithLingeringGrandchildStillReturnsPromptly() throws {
    // bash exits 0 immediately, but the backgrounded `sleep` inherits the
    // stdout/stderr pipe write ends. The old `readDataToEndOfFile()` would block
    // until the grandchild died; the bounded drain must return promptly.
    let script = try makeScript(
      "orphan.sh",
      """
      #!/usr/bin/env bash
      sleep 10 &
      printf '%s' 'CLEAN'
      exit 0
      """
    )
    let runner = BoundedProcessRunner(timeout: 10, terminationGrace: 0.3, outputByteCap: 1024)

    let started = Date()
    let result = runner.run(executableURL: script, arguments: [])
    let elapsed = Date().timeIntervalSince(started)

    XCTAssertEqual(result.outcome, .exited(code: 0))
    XCTAssertEqual(String(data: result.stdout, encoding: .utf8), "CLEAN")
    XCTAssertLessThan(elapsed, 4, "must not block on the orphaned grandchild holding the pipe")
  }

  // MARK: - timeout must take down the whole process group

  func testTimeoutKillsGrandchildThatIgnoresSIGTERM() throws {
    let markers = scratch.appendingPathComponent("markers", isDirectory: true)
    try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
    // A grandchild that ignores SIGTERM (think a Python helper with its own
    // handler) used to survive the timeout forever: SIGKILL only went to the
    // script's pid. It must now die with the rest of the process group.
    let script = try makeScript(
      "stubborn.sh",
      """
      #!/usr/bin/env bash
      ( trap '' TERM; exec sleep 30 ) &
      echo $! > "$1/grandchild.pid"
      wait
      """
    )
    let runner = BoundedProcessRunner(timeout: 3, terminationGrace: 0.5, outputByteCap: 1024)

    let result = runner.run(executableURL: script, arguments: [markers.path])

    XCTAssertEqual(result.outcome, .timedOut)
    let pidText = try String(contentsOf: markers.appendingPathComponent("grandchild.pid"), encoding: .utf8)
    let grandchild = try XCTUnwrap(pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
    defer { kill(grandchild, SIGKILL) } // exact pid; never leak a 30 s sleep on failure
    XCTAssertTrue(
      waitUntilGone(grandchild, within: 3),
      "grandchild must be killed with the process group, not orphaned"
    )
  }

  func testTimedOutScriptNeverRunsItsNextCommand() throws {
    // `terminate()` signalled the whole process group, so SIGTERM hit `sleep`
    // and bash together. When `sleep` died first, bash returned from wait4 and
    // ran the next line (observed 9/20 at load ~300). Signalling the script
    // first, then killing the group, means it can never get past the hung step.
    let runner = BoundedProcessRunner(timeout: 0.4, terminationGrace: 0.5, outputByteCap: 1024)
    for attempt in 1...8 {
      let markers = scratch.appendingPathComponent("markers-\(attempt)", isDirectory: true)
      try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
      let script = try makeScript(
        "hang-\(attempt).sh",
        """
        #!/usr/bin/env bash
        echo started > "$1/started"
        sleep 10
        echo done > "$1/done"
        """
      )
      let result = runner.run(executableURL: script, arguments: [markers.path])
      XCTAssertEqual(result.outcome, .timedOut, "attempt \(attempt)")
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: markers.appendingPathComponent("done").path),
        "attempt \(attempt): script ran past the hung command after the timeout"
      )
    }
  }

  // MARK: - exit detection

  /// Under heavy load in the full suite, `Process.waitUntilExit()` on a GCD
  /// worker never returned for a child that had already been reaped
  /// (`isRunning == false`), so a stub running one `echo` was reported
  /// `.timedOut` after the full 120 s recovery timeout (`script_error`). Model
  /// that missed wake-up with a semaphore nobody signals: the wait must still
  /// see the exit straight away instead of sitting out its timeout.
  func testExitIsSeenEvenWhenTheWakeUpNeverArrives() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try process.run()
    let neverSignalled = DispatchSemaphore(value: 0)

    let started = Date()
    let exited = BoundedProcessRunner.waitForExit(process, signal: neverSignalled, timeout: 30)

    XCTAssertTrue(exited)
    XCTAssertLessThan(Date().timeIntervalSince(started), 10, "a reaped child must not cost the whole timeout")
  }

  func testWaitForExitStillTimesOutOnARunningChild() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = ["30"]
    try process.run()
    defer {
      process.terminate()
      process.waitUntilExit()
    }

    XCTAssertFalse(BoundedProcessRunner.waitForExit(process, signal: DispatchSemaphore(value: 0), timeout: 0.3))
    XCTAssertTrue(process.isRunning)
  }

  // MARK: - pid reuse (D-12): never signal a pid that is no longer our child

  func testChildThatAlreadyExitedIsNeverSignalled() throws {
    // Foundation reaps the child before `isRunning` flips, so after exit the
    // pid is free for reuse. Neither the pid nor its group may be signalled.
    let (process, child) = try launchSleeper()
    process.terminate()
    process.waitUntilExit()
    let recorder = SignalRecorder()

    XCTAssertFalse(BoundedProcessRunner.signalChild(child, SIGTERM, signaller: recorder.signaller))
    XCTAssertFalse(BoundedProcessRunner.signalChild(child, SIGKILL, signaller: recorder.signaller))
    XCTAssertFalse(BoundedProcessRunner.signalGroup(child.pid, of: child, SIGKILL, signaller: recorder.signaller))
    XCTAssertEqual(recorder.calls, [])
  }

  func testPidNowNamingAnotherProcessIsNeverSignalled() throws {
    let (process, child) = try launchSleeper()
    defer {
      process.terminate()
      process.waitUntilExit()
    }
    let recorder = SignalRecorder()
    // Same pid, different start time: what a reused pid looks like.
    let reused = ChildIdentity(pid: child.pid, startSeconds: child.startSeconds - 1, startMicroseconds: 0)
    XCTAssertFalse(BoundedProcessRunner.signalChild(reused, SIGTERM, signaller: recorder.signaller))
    // A live process that is not our child (here, ourselves).
    let notOurChild = try XCTUnwrap(ChildIdentity.capture(pid: getpid()))
    XCTAssertFalse(BoundedProcessRunner.signalChild(notOurChild, SIGTERM, signaller: recorder.signaller))
    XCTAssertFalse(BoundedProcessRunner.signalChild(nil, SIGTERM, signaller: recorder.signaller))
    XCTAssertEqual(recorder.calls, [])
    XCTAssertTrue(process.isRunning)
  }

  func testLiveChildAndItsGroupAreSignalled() throws {
    let (process, child) = try launchSleeper()
    defer {
      process.terminate()
      process.waitUntilExit()
    }
    let recorder = SignalRecorder()

    XCTAssertTrue(BoundedProcessRunner.signalChild(child, 0, signaller: recorder.signaller))
    XCTAssertTrue(BoundedProcessRunner.signalGroup(child.pid, of: child, 0, signaller: recorder.signaller))
    XCTAssertEqual(recorder.calls, [.pid(child.pid, 0), .group(child.pid, 0)])
  }

  func testTimeoutSignalsOnlyTheChildItLaunched() throws {
    let recorder = SignalRecorder(forwardToSystem: true)
    let script = try makeScript(
      "hang-recorded.sh",
      """
      #!/usr/bin/env bash
      sleep 10
      """
    )
    let runner = BoundedProcessRunner(timeout: 0.5, terminationGrace: 0.5, outputByteCap: 1024, signaller: recorder.signaller)

    let result = runner.run(executableURL: script, arguments: [])

    XCTAssertEqual(result.outcome, .timedOut)
    guard case let .pid(pid, firstSignal)? = recorder.calls.first else {
      return XCTFail("expected a pid SIGTERM first, got \(recorder.calls)")
    }
    XCTAssertEqual(firstSignal, SIGTERM)
    // Normally bash dies of SIGTERM and its `sleep` keeps the group alive, so
    // the group SIGKILL follows. On a loaded host bash may die before forking
    // `sleep`, leaving no group to kill. Either way nothing else is signalled.
    for call in recorder.calls {
      XCTAssertTrue(call == .pid(pid, SIGTERM) || call == .group(pid, SIGKILL), "unexpected \(call)")
    }
  }

  func testCleanExitSendsNoSignal() throws {
    let recorder = SignalRecorder()
    let runner = BoundedProcessRunner(timeout: 10, terminationGrace: 0.5, outputByteCap: 1024, signaller: recorder.signaller)
    let result = runner.run(executableURL: URL(fileURLWithPath: "/usr/bin/true"), arguments: [])
    XCTAssertEqual(result.outcome, .exited(code: 0))
    XCTAssertEqual(recorder.calls, [])
  }

  // MARK: - launch failure

  func testLaunchFailureIsReported() {
    let missing = scratch.appendingPathComponent("does-not-exist.sh", isDirectory: false)
    let result = BoundedProcessRunner(timeout: 5, terminationGrace: 1).run(executableURL: missing, arguments: [])
    guard case .launchFailed = result.outcome else {
      return XCTFail("expected launchFailed, got \(result.outcome)")
    }
    XCTAssertTrue(result.stdout.isEmpty)
    XCTAssertTrue(result.stderr.isEmpty)
  }

  // MARK: - helpers

  /// A `sleep 30` launched the way the runner launches children, plus its identity.
  private func launchSleeper() throws -> (Process, ChildIdentity) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = ["30"]
    try process.run()
    let child = try XCTUnwrap(ChildIdentity.capture(pid: process.processIdentifier))
    XCTAssertEqual(BoundedProcessRunner.ownProcessGroup(of: child.pid), child.pid)
    return (process, child)
  }

  private func makeScript(_ name: String, _ body: String) throws -> URL {
    let url = scratch.appendingPathComponent(name, isDirectory: false)
    try body.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
  }

  /// Polls until `pid` no longer exists (ESRCH). A zombie still answers
  /// `kill(pid, 0)`, but an orphaned grandchild is reaped by launchd.
  private func waitUntilGone(_ pid: pid_t, within seconds: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    repeat {
      if kill(pid, 0) != 0, errno == ESRCH {
        return true
      }
      usleep(50_000)
    } while Date() < deadline
    return false
  }
}

/// Records every signal the runner would send; optionally sends it too.
private final class SignalRecorder {
  enum Call: Equatable {
    case pid(pid_t, Int32)
    case group(pid_t, Int32)
  }

  private let lock = NSLock()
  private var recorded: [Call] = []
  private let forwardToSystem: Bool

  init(forwardToSystem: Bool = false) {
    self.forwardToSystem = forwardToSystem
  }

  var calls: [Call] {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }

  var signaller: BoundedProcessRunner.Signaller {
    BoundedProcessRunner.Signaller(
      kill: { pid, sig in
        self.record(.pid(pid, sig))
        return self.forwardToSystem ? kill(pid, sig) : 0
      },
      killpg: { group, sig in
        self.record(.group(group, sig))
        return self.forwardToSystem ? killpg(group, sig) : 0
      }
    )
  }

  private func record(_ call: Call) {
    lock.lock()
    recorded.append(call)
    lock.unlock()
  }
}
