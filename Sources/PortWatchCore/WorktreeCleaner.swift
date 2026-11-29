import Foundation

/// One linked worktree as the clean-worktrees skill's `scan.sh` reports it.
public struct WorktreeEntry: Equatable {
    public enum Status: String { case clean = "CLEAN", prunable = "PRUNABLE", unpushed = "UNPUSHED", dirty = "DIRTY", locked = "LOCKED" }

    public let repo: String
    public let path: String
    public let branch: String
    public let status: Status
    public let detail: String
}

/// One Xcode DerivedData folder as `deriveddata.sh` reports it.
public struct DerivedDataEntry: Equatable {
    public enum Status: String { case orphan = "ORPHAN", live = "LIVE", unmounted = "UNMOUNTED" }

    public let status: Status
    public let bytes: UInt64
    public let folder: String
    public let workspace: String
}

/// What one click would delete, and what it leaves alone. Only CLEAN and PRUNABLE worktrees and
/// ORPHAN DerivedData folders are ever in it: those hold nothing that does not exist elsewhere.
public struct WorktreeCleanPlan: Equatable {
    public let remove: [WorktreeEntry]
    public let prune: [WorktreeEntry]
    public let orphans: [DerivedDataEntry]
    /// Clean worktrees a running process has as its working directory. Removing them would pull
    /// the floor out from under that process, so they wait for the next run.
    public let busy: [WorktreeEntry]
    public let kept: [WorktreeEntry]

    public var isEmpty: Bool { remove.isEmpty && prune.isEmpty && orphans.isEmpty }
    public var orphanBytes: UInt64 { orphans.reduce(0) { $0 + $1.bytes } }
}

public struct WorktreeCleanOutcome: Equatable {
    public var removed = 0
    public var pruned = 0
    public var orphansRemoved = 0
    public var failures: [String] = []

    public init() {}
}

/// The clean-worktrees skill, as a menu action. The skill's own read-only scripts do the
/// classifying, so the app and the skill can never disagree about what is safe to delete.
public enum WorktreeCleaner {

    /// Where `install.sh` in agudeluca/skills links the skill. `nil` hides the menu item.
    public static func scriptsDirectory(home: String = NSHomeDirectory()) -> String? {
        let dir = (home as NSString).appendingPathComponent(".claude/skills/clean-worktrees/scripts")
        let fm = FileManager.default
        guard fm.fileExists(atPath: (dir as NSString).appendingPathComponent("scan.sh")),
              fm.fileExists(atPath: (dir as NSString).appendingPathComponent("deriveddata.sh"))
        else { return nil }
        return dir
    }

    // MARK: - Parsing (pure)

    public static func parseScan(_ output: String) -> [WorktreeEntry] {
        output.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 5, let status = WorktreeEntry.Status(rawValue: f[3]) else { return nil }
            return WorktreeEntry(repo: f[0], path: f[1], branch: f[2], status: status, detail: f[4])
        }
    }

    public static func parseDerivedData(_ output: String) -> [DerivedDataEntry] {
        output.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 4, let status = DerivedDataEntry.Status(rawValue: f[0]),
                  let kb = UInt64(f[1]) else { return nil }
            return DerivedDataEntry(status: status, bytes: kb * 1024, folder: f[2], workspace: f[3])
        }
    }

    /// The working directories of every process, from `lsof -Fn` output (`n/path` lines).
    public static func parseWorkingDirectories(_ output: String) -> [String] {
        output.split(separator: "\n").compactMap { line in
            line.hasPrefix("n/") ? String(line.dropFirst()) : nil
        }
    }

    public static func plan(
        worktrees: [WorktreeEntry], derivedData: [DerivedDataEntry], busyDirectories: [String]
    ) -> WorktreeCleanPlan {
        func isBusy(_ path: String) -> Bool {
            busyDirectories.contains { $0 == path || $0.hasPrefix(path + "/") }
        }
        var remove: [WorktreeEntry] = [], prune: [WorktreeEntry] = [], busy: [WorktreeEntry] = [], kept: [WorktreeEntry] = []
        for entry in worktrees {
            switch entry.status {
            case .clean: isBusy(entry.path) ? busy.append(entry) : remove.append(entry)
            case .prunable: prune.append(entry)
            case .unpushed, .dirty, .locked: kept.append(entry)
            }
        }
        // A busy worktree's DerivedData is not orphaned yet, and stays LIVE until it goes.
        return WorktreeCleanPlan(
            remove: remove, prune: prune,
            orphans: derivedData.filter { $0.status == .orphan },
            busy: busy, kept: kept
        )
    }

    // MARK: - Running (shells out; call off the main thread)

    /// Slow: `scan.sh` runs `git status` in every worktree under ~/projects.
    public static func scan(scripts: String) -> WorktreeCleanPlan {
        let worktrees = parseScan(bash(scripts, "scan.sh"))
        let derived = parseDerivedData(bash(scripts, "deriveddata.sh"))
        let cwd = (try? ServerActions.run("/usr/sbin/lsof", ["-a", "-d", "cwd", "-Fn"]))?.output ?? ""
        return plan(worktrees: worktrees, derivedData: derived, busyDirectories: parseWorkingDirectories(cwd))
    }

    /// Removes exactly what the plan lists, one item at a time so one failure does not hide the
    /// rest. Never `--force`: git refuses a worktree that changed since the scan, and that refusal
    /// is reported, not worked around. DerivedData is rescanned afterwards, so the folders of the
    /// worktrees just removed go too.
    public static func execute(_ plan: WorktreeCleanPlan, scripts: String) -> WorktreeCleanOutcome {
        var outcome = WorktreeCleanOutcome()
        let fm = FileManager.default
        let git = ServerActions.which("git") ?? "/usr/bin/git"

        for entry in plan.remove {
            let result = try? ServerActions.run(git, ["-C", entry.repo, "worktree", "remove", entry.path])
            if result?.status == 0 { outcome.removed += 1 }
            else { outcome.failures.append("\(entry.path): \(result?.output ?? "git did not run")") }
        }

        let repos = Set((plan.remove + plan.prune).map(\.repo))
        for repo in repos.sorted() {
            _ = try? ServerActions.run(git, ["-C", repo, "worktree", "prune"])
            let dir = (repo as NSString).appendingPathComponent(".worktrees")
            if let items = try? fm.contentsOfDirectory(atPath: dir), items.isEmpty { try? fm.removeItem(atPath: dir) }
        }
        outcome.pruned = plan.prune.count

        for entry in parseDerivedData(bash(scripts, "deriveddata.sh")) where entry.status == .orphan {
            // Re-checked right before deleting, and only ever a folder inside a DerivedData root.
            guard !fm.fileExists(atPath: entry.workspace),
                  entry.folder.contains("/DerivedData/"),
                  !entry.folder.hasSuffix("/DerivedData")
            else { continue }
            do { try fm.removeItem(atPath: entry.folder); outcome.orphansRemoved += 1 }
            catch { outcome.failures.append("\(entry.folder): \(error.localizedDescription)") }
        }
        return outcome
    }

    private static func bash(_ scripts: String, _ name: String) -> String {
        let path = (scripts as NSString).appendingPathComponent(name)
        return (try? ServerActions.run("/bin/bash", [path]))?.output ?? ""
    }
}
