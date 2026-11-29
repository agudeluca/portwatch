import XCTest
@testable import PortWatchCore

final class WorktreeCleanerTests: XCTestCase {

    private let scan = """
    /r/app\t/r/app/.worktrees/a\tfeat/a\tCLEAN\tin sync with origin/feat/a
    /r/app\t/r/app/.worktrees/b\tfeat/b\tDIRTY\t3 changed/untracked file(s)
    /r/app\t/r/app/.worktrees/c\tfeat/c\tUNPUSHED\t2 commit(s) ahead
    /r/app\t/r/app/.worktrees/d\tfeat/d\tCLEAN\tno upstream, but HEAD is already in origin/main
    /r/lib\t/tmp/gone\tx\tPRUNABLE\tdirectory is gone; git worktree prune
    scan.sh: skipping, not a directory: /nope
    """

    private let derived = """
    ORPHAN\t2048\t/Users/u/Library/Developer/Xcode/DerivedData/App-abc\t/r/app/.worktrees/old/ios/App.xcworkspace
    LIVE\t1024\t/Users/u/Library/Developer/Xcode/DerivedData/App-def\t/r/app/ios/App.xcworkspace
    deriveddata.sh: /Users/u/Library/Developer/Xcode/DerivedData — 1 orphan folder(s), 0.0 GB
    """

    func testParsesScanAndIgnoresStderrLines() {
        let entries = WorktreeCleaner.parseScan(scan)
        XCTAssertEqual(entries.map(\.status), [.clean, .dirty, .unpushed, .clean, .prunable])
        XCTAssertEqual(entries.first?.path, "/r/app/.worktrees/a")
    }

    func testParsesDerivedDataSizesInBytes() {
        let entries = WorktreeCleaner.parseDerivedData(derived)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].bytes, 2048 * 1024)
        XCTAssertEqual(entries[0].status, .orphan)
    }

    func testPlanRemovesOnlyCleanAndSkipsBusyWorktrees() {
        let plan = WorktreeCleaner.plan(
            worktrees: WorktreeCleaner.parseScan(scan),
            derivedData: WorktreeCleaner.parseDerivedData(derived),
            busyDirectories: WorktreeCleaner.parseWorkingDirectories("p123\nfcwd\nn/r/app/.worktrees/d/ios\nn/Users/u")
        )
        XCTAssertEqual(plan.remove.map(\.path), ["/r/app/.worktrees/a"])
        XCTAssertEqual(plan.busy.map(\.path), ["/r/app/.worktrees/d"])
        XCTAssertEqual(plan.prune.map(\.path), ["/tmp/gone"])
        XCTAssertEqual(plan.kept.map(\.status), [.dirty, .unpushed])
        XCTAssertEqual(plan.orphans.count, 1)
        XCTAssertEqual(plan.orphanBytes, 2048 * 1024)
    }

    func testBusyMatchIsByPathComponentNotPrefix() {
        let plan = WorktreeCleaner.plan(
            worktrees: WorktreeCleaner.parseScan(scan),
            derivedData: [],
            busyDirectories: ["/r/app/.worktrees/ab"]
        )
        XCTAssertTrue(plan.busy.isEmpty)
    }

    func testSummaryListsWhatGoesAndWhatStays() {
        let plan = WorktreeCleaner.plan(
            worktrees: WorktreeCleaner.parseScan(scan),
            derivedData: WorktreeCleaner.parseDerivedData(derived),
            busyDirectories: ["/r/app/.worktrees/d"]
        )
        let text = Formatters.worktreeCleanSummary(plan, home: "/Users/u")
        XCTAssertTrue(text.contains("Worktrees (1):\n  /r/app/.worktrees/a"))
        XCTAssertTrue(text.contains("Orphan DerivedData (1, 2M):\n  App-abc  2M"))
        XCTAssertTrue(text.contains("Kept: 1 in use by a running process, 1 dirty, 1 unpushed."))
    }

    func testEmptyPlan() {
        XCTAssertTrue(WorktreeCleaner.plan(worktrees: [], derivedData: [], busyDirectories: []).isEmpty)
    }
}
