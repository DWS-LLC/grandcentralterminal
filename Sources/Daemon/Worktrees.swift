// Panes in their own git worktree: `gctd open worktree=feat-x` runs the pane
// in a checkout of branch feat-x beside the repo, made on first use. Agents
// working side by side stop trampling each other's files.
//
//   /code/gct              the repo (cwd may be anywhere in it, or in any
//                          of its worktrees)
//   /code/gct-feat-x       feat-x's worktree  ◄── the pane's cwd
//
// One worktree per branch: asking again reuses it, wherever it lives. New
// branches start from the HEAD of the checkout cwd is in. Removing one is
// `git worktree remove`, yours to run.

import Foundation

struct WorktreeError: Error, CustomStringConvertible {
    let description: String
}

enum Worktrees {
    private static let noPrompt = "GIT_TERMINAL_PROMPT"
    private static let gitDirSuffix = "/.git"
    private static let localRef = "refs/heads/"
    private static let originRef = "refs/remotes/origin/"
    private static let entryPrefix = "worktree "
    private static let branchPrefix = "branch "

    /// The worktree for `branch` of the repo `cwd` is in, made if missing.
    static func ensure(_ branch: String, from cwd: String) throws -> String {
        guard let name = try? git(["check-ref-format", "--branch", branch], in: cwd), !name.isEmpty else {
            throw WorktreeError(description: "\(branch) is not a branch name")
        }
        guard let common = try? git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: cwd) else {
            throw WorktreeError(description: "\(cwd) is not in a git repo")
        }
        guard common.hasSuffix(gitDirSuffix) else {
            throw WorktreeError(description: "\(common) is a bare repo: open the pane in one of its checkouts")
        }

        if let found = try existing(name, in: cwd) {
            return found
        }

        let repo = String(common.dropLast(gitDirSuffix.count))
        let path = sibling(of: repo, for: name)
        guard !FileManager.default.fileExists(atPath: path) else {
            throw WorktreeError(description: "\(path) exists and is not \(name)'s worktree")
        }

        // A branch that exists (here, or on origin to track) is checked out;
        // any other is made from HEAD.
        let known = has(localRef + name, in: cwd) || has(originRef + name, in: cwd)
        let add = known ? ["worktree", "add", "--quiet", path, name] : ["worktree", "add", "--quiet", "-b", name, path]
        _ = try git(add, in: cwd)
        return path
    }

    // /code/gct + feat/x ─► /code/gct-feat-x
    private static func sibling(of repo: String, for branch: String) -> String {
        let slug = branch.replacingOccurrences(of: "/", with: "-")
        return repo + "-" + slug
    }

    // Porcelain blocks: "worktree <path>", …, "branch refs/heads/<name>".
    private static func existing(_ branch: String, in cwd: String) throws -> String? {
        let list = try git(["worktree", "list", "--porcelain"], in: cwd)
        var path: String?
        for line in list.split(separator: "\n").map(String.init) {
            if line.hasPrefix(entryPrefix) {
                path = String(line.dropFirst(entryPrefix.count))
                continue
            }
            if line == branchPrefix + localRef + branch {
                return path
            }
        }
        return nil
    }

    private static func has(_ ref: String, in cwd: String) -> Bool {
        (try? git(["show-ref", "--verify", "--quiet", ref], in: cwd)) != nil
    }

    // git -C cwd …, never prompting: a daemon has nobody to answer.
    private static func git(_ args: [String], in cwd: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git", "-C", cwd] + args

        var env = ProcessInfo.processInfo.environment
        env[noPrompt] = "0"
        p.environment = env
        p.standardInput = FileHandle.nullDevice

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe

        do {
            try p.run()
        } catch {
            throw WorktreeError(description: "can't run git: \(error.localizedDescription)")
        }

        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        p.waitUntilExit()

        guard p.terminationStatus == 0 else {
            throw WorktreeError(description: text.isEmpty ? "git \(args.first ?? "") failed" : text)
        }
        return text
    }
}
