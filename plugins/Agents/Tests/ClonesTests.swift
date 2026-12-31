import Foundation
import Testing

@MainActor
struct ClonesTests {
    @Test func worktreesLiveInTheRootByTicketThenRepository() {
        let url = AgentsExtension.worktreeURL(root: "/var/wt", key: "KAN-12", repo: URL(filePath: "/Users/me/Codes/api"))
        #expect(url.path == "/var/wt/KAN-12/api")
    }

    @Test func theWorktreeRootDefaultsToApplicationSupport() {
        let defaults = UserDefaults(suiteName: "wt-root-\(UUID().uuidString)")!
        let agents = AgentsExtension(defaults: defaults)
        #expect(agents.resolvedWorktreeRoot.path.hasSuffix("/Library/Application Support/Dash/Worktrees"))
        agents.worktreeRoot = "~/elsewhere"
        #expect(agents.resolvedWorktreeRoot.path == NSHomeDirectory() + "/elsewhere")
        agents.worktreeRoot = "  "
        #expect(agents.resolvedWorktreeRoot.path.hasSuffix("/Library/Application Support/Dash/Worktrees"))
        #expect(AgentsExtension(defaults: defaults).worktreeRoot == "  ")
    }

    @Test func removesAFinishedWorktreeOnlyWhenCleanAndPushed() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "finish-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let origin = base.appending(path: "origin.git"), repo = base.appending(path: "api"), root = base.appending(path: "wt")
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        _ = try await Git.git(["init", "-q", "--bare", "-b", "main"], in: origin)
        _ = try await Git.git(["clone", "-q", origin.path, repo.path], in: base)
        for args in [["config", "user.email", "t@t"], ["config", "user.name", "t"], ["commit", "-q", "--allow-empty", "-m", "start"]] {
            _ = try await Git.git(args, in: repo)
        }
        let tree = AgentsExtension.worktreeURL(root: root.path, key: "KAN-1", repo: repo)
        try FileManager.default.createDirectory(at: tree.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try await Git.git(["worktree", "add", "-q", "-b", "KAN-1", tree.path, "main"], in: repo)

        // Unpushed commit: kept.
        _ = try await Git.git(["commit", "-q", "--allow-empty", "-m", "work"], in: tree)
        #expect(try await AgentsExtension.removeFinishedWorktree(at: tree, repo: repo, root: root) == false)
        #expect(FileManager.default.fileExists(atPath: tree.path))
        // Pushed but dirty: kept.
        // As after a push: origin has the branch's commits and the branch tracks it.
        _ = try await Git.git(["update-ref", "refs/remotes/origin/KAN-1", "HEAD"], in: tree)
        _ = try await Git.git(["branch", "-q", "--set-upstream-to=origin/KAN-1"], in: tree)
        try "x".write(to: tree.appending(path: "notes.md"), atomically: true, encoding: .utf8)
        #expect(try await AgentsExtension.removeFinishedWorktree(at: tree, repo: repo, root: root) == false)
        #expect(FileManager.default.fileExists(atPath: tree.path))
        // Clean and pushed: removed with its ticket folder; the branch stays.
        try FileManager.default.removeItem(at: tree.appending(path: "notes.md"))
        #expect(try await AgentsExtension.removeFinishedWorktree(at: tree, repo: repo, root: root))
        #expect(!FileManager.default.fileExists(atPath: tree.deletingLastPathComponent().path))
        #expect(try await Git.git(["rev-parse", "--verify", "refs/heads/KAN-1"], in: repo).isEmpty == false)
    }

    @Test func clonesMissingRepositoriesFromALocalRemote() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "codes-\(UUID().uuidString)")
        let origin = root.appending(path: "origin/api.git")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        _ = try await Git.git(["init", "-q", "--bare"], in: origin)
        let codes = root.appending(path: "Codes")
        let clone = try await AgentsExtension.ensureClone("file://\(origin.path)", codeRoot: codes.path)
        // Organised per owner: the remote's parent folder ("origin" here, "acme" for acme/api).
        #expect(clone.path == codes.appending(path: "origin/api").path)
        #expect(try String(contentsOf: clone.appending(path: ".git/info/exclude"), encoding: .utf8).contains(".worktrees/"))
        // Already there: reused, exclude written once.
        _ = try await AgentsExtension.ensureClone("file://\(origin.path)", codeRoot: codes.path)
        #expect(try String(contentsOf: clone.appending(path: ".git/info/exclude"), encoding: .utf8).components(separatedBy: ".worktrees/").count == 2)
    }

    @Test func reusesAnExistingFlatCloneInsteadOfCloningAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "flat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let flat = root.appending(path: "Code/api")
        try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: true)
        _ = try await Git.git(["init", "-q"], in: flat)
        let found = try await AgentsExtension.ensureClone("acme/api", codeRoot: root.appending(path: "Code").path, clone: false)
        #expect(found.path == flat.path)
        // Not cloned anywhere: says where it would go.
        do {
            _ = try await AgentsExtension.ensureClone("acme/other", codeRoot: root.appending(path: "Code").path, clone: false)
            Issue.record("expected an error")
        } catch { #expect("\(error)".contains("acme/other")) }
    }

    @Test func recreatesARemovedWorktreeFromItsBranch() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "ensure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let repo = base.appending(path: "api")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@t"], ["config", "user.name", "t"], ["commit", "-q", "--allow-empty", "-m", "start"],
                     ["branch", "KAN-1"], ["update-ref", "refs/remotes/origin/KAN-2", "HEAD"]] {
            _ = try await Git.git(args, in: repo)
        }
        // A local branch.
        let one = base.appending(path: "wt/KAN-1/api")
        try await AgentsExtension.ensureWorktree(at: one, repo: repo, branch: "KAN-1")
        #expect(try await Git.git(["rev-parse", "--abbrev-ref", "HEAD"], in: one) == "KAN-1")
        // Already there: left alone.
        try await AgentsExtension.ensureWorktree(at: one, repo: repo, branch: "KAN-1")
        // A branch only origin has.
        let two = base.appending(path: "wt/KAN-2/api")
        try await AgentsExtension.ensureWorktree(at: two, repo: repo, branch: "KAN-2")
        #expect(try await Git.git(["rev-parse", "--abbrev-ref", "HEAD"], in: two) == "KAN-2")
        // A branch that exists nowhere: says so.
        do {
            try await AgentsExtension.ensureWorktree(at: base.appending(path: "wt/KAN-3/api"), repo: repo, branch: "KAN-3")
            Issue.record("expected an error")
        } catch { #expect("\(error)".contains("KAN-3")) }
    }
}
