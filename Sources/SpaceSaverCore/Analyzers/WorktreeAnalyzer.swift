import Foundation

/// Git worktrees that Claude Code creates in `<repo>/.claude/worktrees/<name>`.
///
/// A worktree shares its repository's history, so removing the folder doesn't lose commits on a
/// branch. What it can lose is marked Caution and never preselected: uncommitted changes, files
/// git ignores that aren't rebuildable output (`.env`, a local database), and commits on a
/// detached HEAD that no branch or tag contains. Worktrees touched in the last day are treated as
/// in use. They're also left out of one-click Quick Clean and scheduled cleaning.
public struct WorktreeAnalyzer: Sendable {
    public var env: ScanEnvironment
    public var inUseHours: Double = 24
    public var safeAfterDays: Double = 7
    /// Extra repository roots to check besides the ones Claude Code has been used in.
    public var extraRoots: [String] = []

    public init(env: ScanEnvironment, extraRoots: [String] = []) {
        self.env = env
        self.extraRoots = extraRoots
    }

    public struct Worktree: Sendable, Equatable {
        public var path: String
        public var repo: String
        public var name: String
        /// The repository's `.git/worktrees/<name>` folder, from the worktree's `.git` file.
        public var gitDir: String?
        /// The worktree's repository was moved or deleted, so git no longer knows about it.
        public var detached: Bool
    }

    public func analyze() -> [CleanupItem] {
        let trees = findWorktrees()
        guard !trees.isEmpty else { return [] }
        let sizes = DirectorySizer.measureAll(trees.map(\.path))
        let git = Shell.which("git")
        return trees.compactMap { tree in
            let measured = sizes[tree.path] ?? DirectorySize()
            return item(for: tree, size: measured, git: git)
        }
    }

    /// Places Claude Code has run: its project folders (~/.claude/projects, whose names decode
    /// lossily), the exact project paths in ~/.claude.json, and `extraRoots`.
    func startingPoints() -> [String] {
        var points = Set<String>()
        for name in Paths.children(env.expand("~/.claude/projects")) where name.hasPrefix("-") {
            var path = AISessionAnalyzer.decodeClaudeProject(name, home: env.home)
            // Sessions run inside a worktree decode to the worktree; use its repository.
            if let range = path.range(of: "/.claude/worktrees/") { path = String(path[..<range.lowerBound]) }
            points.insert(path)
        }
        if let data = FileManager.default.contents(atPath: env.expand("~/.claude.json")),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let projects = json["projects"] as? [String: Any] {
            points.formUnion(projects.keys.filter { $0.hasPrefix("/") })
        }
        for root in extraRoots { points.insert(env.expand(root)) }
        // Never search from the home folder itself or above it; that would walk everything.
        return points.filter { $0 != env.home && Paths.isWithin($0, env.home) || extraRoots.map(env.expand).contains($0) }.sorted()
    }

    /// Repositories that contain `.claude/worktrees`, searched a few levels below each starting
    /// point because decoded project names can stop short of the real folder.
    func candidateRepos(depth: Int = 3) -> [String] {
        var found = Set<String>()
        var visited = Set<String>()
        func search(_ dir: String, _ depth: Int) {
            guard visited.insert(dir).inserted else { return }
            if Paths.isDirectory(Paths.join(dir, ".claude/worktrees")) { found.insert(dir) }
            guard depth > 0 else { return }
            for child in Paths.children(dir) where !child.hasPrefix(".") && child != "node_modules" && child != "Library"
                && !Paths.isPackage(child) {
                let path = Paths.join(dir, child)
                var isDir: ObjCBool = false
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      attrs[.type] as? FileAttributeType == .typeDirectory,
                      FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
                search(path, depth - 1)
            }
        }
        for point in startingPoints() { search(point, depth) }
        return found.sorted()
    }

    public func findWorktrees() -> [Worktree] {
        var out: [Worktree] = []
        var seen = Set<String>()
        for repo in candidateRepos() {
            let container = Paths.join(repo, ".claude/worktrees")
            guard Paths.isDirectory(container) else { continue }
            for name in Paths.children(container) where !name.hasPrefix(".") {
                let path = Paths.join(container, name)
                guard Paths.isDirectory(path), seen.insert(path).inserted else { continue }
                let gitDir = Self.gitDir(of: path)
                out.append(Worktree(path: path, repo: repo, name: name, gitDir: gitDir,
                                    detached: gitDir.map { !Paths.exists($0) } ?? true))
            }
        }
        return out
    }

    /// Reads "gitdir: <path>" from a worktree's `.git` file.
    static func gitDir(of worktree: String) -> String? {
        let file = Paths.join(worktree, ".git")
        guard !Paths.isDirectory(file), let text = try? String(contentsOfFile: file, encoding: .utf8),
              text.hasPrefix("gitdir:") else { return nil }
        let raw = text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.hasPrefix("/") ? raw : Paths.join(worktree, raw)
    }

    /// Branch checked out in the worktree, from its HEAD file.
    static func branch(gitDir: String?) -> String? {
        guard let gitDir, let head = try? String(contentsOfFile: Paths.join(gitDir, "HEAD"), encoding: .utf8) else { return nil }
        let line = head.trimmingCharacters(in: .whitespacesAndNewlines)
        return line.hasPrefix("ref: refs/heads/") ? String(line.dropFirst("ref: refs/heads/".count)) : nil
    }

    /// What `git status` reports for a worktree.
    struct Status: Equatable {
        /// Uncommitted changes, untracked files included.
        var changes: Int
        /// Git-ignored files and folders that aren't rebuildable output or editor clutter, such as
        /// `.env` or a local database. They aren't in the repository, so removing the folder loses them.
        var localFiles: [String]
    }

    /// nil if git couldn't tell.
    static func status(_ worktree: String, git: String?) -> Status? {
        guard let git else { return nil }
        // -z: NUL-separated and unquoted. --ignored=traditional lists a wholly ignored folder once ("node_modules/").
        let result = Shell.run(git, ["-C", worktree, "status", "--porcelain", "-z", "--untracked-files=normal",
                                     "--ignored=traditional"], timeout: 30)
        guard result.ok else { return nil }
        var status = Status(changes: 0, localFiles: [])
        var entries = result.stdout.split(separator: "\0", omittingEmptySubsequences: true).makeIterator()
        while let entry = entries.next() {
            guard entry.count > 3 else { continue }
            let code = entry.prefix(2)
            let path = String(entry.dropFirst(3))
            if code == "!!" {
                if !isRebuildable(path) { status.localFiles.append(path) }
            } else {
                status.changes += 1
                if code.contains("R") || code.contains("C") { _ = entries.next() } // the rename's original path
            }
        }
        return status
    }

    /// Ignored entries that come back by themselves: dependencies, build output, caches, editor state.
    static func isRebuildable(_ path: String) -> Bool {
        let name = Paths.name(path.hasSuffix("/") ? String(path.dropLast()) : path).lowercased()
        let names: Set<String> = [
            "node_modules", ".build", "build", "dist", "target", "out", "bin", "obj", "_build", "deps", "vendor",
            ".next", ".nuxt", ".svelte-kit", ".angular", ".turbo", ".parcel-cache", ".cache", ".expo", ".docusaurus",
            "storybook-static", "coverage", ".nyc_output", ".venv", "venv", "__pycache__", ".pytest_cache",
            ".mypy_cache", ".ruff_cache", ".tox", ".eggs", ".gradle", ".dart_tool", ".swiftpm", "deriveddata", "pods",
            "xcuserdata", ".terraform", ".stack-work", "elm-stuff", ".idea", ".vscode", ".fleet", ".ds_store",
            "generated", "__generated__", "next-env.d.ts", "test-results", "playwright-report", ".eslintcache",
            ".vercel", ".wrangler", ".serverless", ".pnpm-store",
            // Claude Code's per-checkout local settings.
            ".claude",
        ]
        let suffixes = [".pyc", ".pyo", ".log", ".tmp", ".swp", ".swo", ".o", ".class", ".egg-info", ".tsbuildinfo"]
        return names.contains(name) || name.hasPrefix(".next") || suffixes.contains { name.hasSuffix($0) }
    }

    /// Whether the worktree's checked-out commit is on a branch or tag. Only asked for a detached HEAD,
    /// where it's the one case in which removing the worktree can lose commits.
    static func headIsOnABranch(_ worktree: String, git: String?) -> Bool {
        guard let git else { return true }
        let result = Shell.run(git, ["-C", worktree, "for-each-ref", "--contains", "HEAD", "--count=1",
                                     "--format=%(refname)", "refs/heads", "refs/tags", "refs/remotes"], timeout: 30)
        // If git can't tell, assume the worst.
        return result.ok && !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func item(for tree: Worktree, size: DirectorySize, git: String?) -> CleanupItem? {
        let modified = size.newestDate ?? (try? FileManager.default.attributesOfItem(atPath: tree.path)[.modificationDate] as? Date) ?? nil
        let age = modified.map { env.now.timeIntervalSince($0) } ?? .infinity
        let repoName = Paths.name(tree.repo)
        var tags: [String] = []
        var blocked: String?
        let risk: RiskLevel
        var explanation = "A git worktree that Claude Code created for a task in \(repoName). It's a second checkout of the repository; its commits and branch live in the repository itself, so removing the folder doesn't lose them."

        let branch = Self.branch(gitDir: tree.gitDir)
        if let branch { tags.append(branch) }

        if age < inUseHours * 3600 {
            blocked = "Changed in the last day, so an agent may still be using it"
        }

        if tree.detached {
            tags.append("Repository moved")
            explanation += " Its repository has moved or been deleted, so git no longer tracks this worktree."
            risk = .review
        } else if let status = Self.status(tree.path, git: git) {
            // Anything that removing the folder would lose makes it Caution, never preselected.
            var atRisk = false
            if status.changes > 0 {
                tags.append("\(status.changes) uncommitted change\(status.changes == 1 ? "" : "s")")
                explanation += " It has uncommitted changes, which would be lost. Commit or copy them first."
                atRisk = true
            }
            if !status.localFiles.isEmpty {
                let names = status.localFiles.prefix(3).map { Paths.name($0.hasSuffix("/") ? String($0.dropLast()) : $0) }
                let more = status.localFiles.count > 3 ? " and \(status.localFiles.count - 3) more" : ""
                tags.append("Ignored files: " + names.joined(separator: ", ") + more)
                explanation += " It holds files git ignores (\(names.joined(separator: ", "))\(more)). They aren't in the repository, so removing the folder loses them. Copy anything you need first."
                atRisk = true
            }
            if branch == nil, tree.gitDir != nil, !Self.headIsOnABranch(tree.path, git: git) {
                tags.append("Commits not on any branch")
                explanation += " Its checked-out commit isn't on any branch or tag, so removing the worktree can lose that work. Run `git branch <name>` inside it first."
                atRisk = true
            }
            if atRisk {
                risk = .caution
            } else {
                tags.append("No uncommitted changes")
                risk = age > safeAfterDays * 86_400 ? .safe : .review
            }
        } else {
            tags.append("Status unknown")
            risk = .review
        }

        return CleanupItem(
            id: "worktree:" + tree.path, category: .agentWorktrees, title: "\(repoName) · \(tree.name)",
            subtitle: Paths.abbreviate(tree.path, home: env.home), paths: [tree.path], size: size.bytes, risk: risk,
            explanation: explanation,
            regenerate: "Recreate it with `git worktree add` if you need it. Afterwards, `git worktree prune` in \(repoName) tidies git's record of it.",
            lastModified: modified, tags: tags, blockedReason: blocked, group: Paths.abbreviate(tree.repo, home: env.home),
            itemCount: size.files)
    }
}
