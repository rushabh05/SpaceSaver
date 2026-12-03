import Foundation
import Testing
@testable import SpaceSaverCore

/// Real git worktrees: what removing the folder would lose must make it Caution, never preselected.
@Test func worktreeAnalyzerProtectsIgnoredFilesAndStrayCommits() throws {
    let sb = Sandbox()
    let home = sb.path("home")
    let repo = sb.dir("home/code/web")
    let git = try #require(Shell.which("git"))
    func run(_ args: [String], in dir: String) {
        Shell.run(git, ["-C", dir, "-c", "user.name=T", "-c", "user.email=t@example.com"] + args)
    }
    run(["init", "-q"], in: repo)
    sb.file("home/code/web/.gitignore", content: ".env\nnode_modules/\n*.log\nlocal.db\n")
    sb.file("home/code/web/README.md", content: "hi")
    run(["add", "."], in: repo)
    run(["commit", "-qm", "init"], in: repo)
    let trees = repo + "/.claude/worktrees/"

    // Only rebuildable ignored output (dependencies, logs): still Safe.
    run(["worktree", "add", "-q", "-b", "deps-only", trees + "deps-only"], in: repo)
    sb.file("home/code/web/.claude/worktrees/deps-only/node_modules/left-pad/index.js", content: "x")
    sb.file("home/code/web/.claude/worktrees/deps-only/debug.log", content: "x")

    // An ignored .env and a local database: not in the repository, so Caution.
    run(["worktree", "add", "-q", "-b", "has-env", trees + "has-env"], in: repo)
    sb.file("home/code/web/.claude/worktrees/has-env/.env", content: "API_KEY=1")
    sb.file("home/code/web/.claude/worktrees/has-env/local.db", bytes: 100)

    // A detached HEAD with a commit that no branch contains: Caution.
    run(["worktree", "add", "-q", "--detach", trees + "stray"], in: repo)
    sb.file("home/code/web/.claude/worktrees/stray/feature.txt", content: "agent work")
    run(["add", "."], in: trees + "stray")
    run(["commit", "-qm", "agent work"], in: trees + "stray")

    // Detached at a commit the main branch already has: nothing to lose.
    run(["worktree", "add", "-q", "--detach", trees + "detached-ok"], in: repo)

    let analyzer = WorktreeAnalyzer(env: ScanEnvironment(home: home, now: Date().addingTimeInterval(30 * 86_400)),
                                    extraRoots: [repo])
    let items = Dictionary(uniqueKeysWithValues: analyzer.analyze().map { ($0.title, $0) })

    let deps = try #require(items["web · deps-only"])
    #expect(deps.risk == .safe && deps.recommended && deps.tags.contains("No uncommitted changes"))

    let env = try #require(items["web · has-env"])
    #expect(env.risk == .caution && !env.recommended)
    #expect(env.tags.contains("Ignored files: .env, local.db"))
    #expect(env.explanation.contains("removing the folder loses them"))

    let stray = try #require(items["web · stray"])
    #expect(stray.risk == .caution && !stray.recommended && stray.tags.contains("Commits not on any branch"))

    let ok = try #require(items["web · detached-ok"])
    #expect(ok.risk == .safe && !ok.tags.contains("Commits not on any branch"))
}

@Test func rebuildableIgnoredEntries() {
    for path in ["node_modules/", "packages/app/node_modules/", "build/", "target/", ".venv/", "debug.log", "a/b/x.pyc",
                 ".DS_Store", ".idea/", ".next-build-check/", "src/generated/", "test-results/", "next-env.d.ts",
                 "tsconfig.tsbuildinfo", ".claude/"] {
        #expect(WorktreeAnalyzer.isRebuildable(path), "\(path)")
    }
    for path in [".env", ".env.local", "local.db", "dev.db", "data/", "secrets/", "notes.md", "terraform.tfstate"] {
        #expect(!WorktreeAnalyzer.isRebuildable(path), "\(path)")
    }
}

@Test func agentWorktreesAlwaysGetReviewed() {
    #expect(!CleanupCategory.agentWorktrees.cleansWithoutReview)
    #expect(CleanupCategory.allCases.filter { !$0.cleansWithoutReview } == [.agentWorktrees])
}
