import Foundation

/// Standard paths on disk. Everything is stored in the user's home directory.
enum NookPaths {
    static var supportDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Nook", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // Also for folders created by older versions or another tool: only the user may enter (the hook socket relies on it).
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }()

    /// Empty working folder for the Claude Code brain, outside the support folder, so it never sees Nook's own data.
    static var brainScratchDirectory: URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nook-brain", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// Empty folder an ACP agent opens a session in when Nook asks it for its models (`AcpModelProbe`); sessions there are
    /// never listed as yours.
    static var modelProbeDirectory: URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nook-models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// Whether `path` is one of Nook's own working folders in the temporary directory: the brain's (or a run folder in
    /// it) or the model probe's. Conversations an agent keeps there are Nook's own calls, never sessions of the user's.
    /// Worked out from the text alone, as the history scan asks for every transcript; `/private` is stripped from both
    /// sides, as agents write the resolved temporary folder (`/private/var/folders/…`).
    static func isOwnScratch(_ path: String, temporaryDirectory: String = ownScratchBase) -> Bool {
        let strip = { (text: String) -> String in
            let trimmed = text.hasSuffix("/") ? String(text.dropLast()) : text
            return trimmed.hasPrefix("/private/") ? String(trimmed.dropFirst("/private".count)) : trimmed
        }
        let base = strip(temporaryDirectory)
        let target = strip(path)
        return ["nook-brain", "nook-models"].contains { name in
            let folder = base + "/" + name
            return target == folder || target.hasPrefix(folder + "/")
        }
    }

    private static let ownScratchBase = FileManager.default.temporaryDirectory.path

    static var socketURL: URL { supportDirectory.appendingPathComponent("hub.sock") }
    static var hookScriptURL: URL { supportDirectory.appendingPathComponent("nook-hook.sh") }
    /// Symlink to the hook script at a path without spaces (~/.nook/nook-hook), for agents that do not parse quoted commands.
    static var spaceFreeHookURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".nook/nook-hook")
    }
    /// The workspace bridge: the socket agents' MCP server talks to, and the server script itself (see WorkspaceBridgeScript).
    static var bridgeSocketURL: URL { supportDirectory.appendingPathComponent("bridge.sock") }
    /// What ssh forwards a session on another machine to (`RemoteBridge`): never `bridge.sock`.
    static var remoteBridgeSocketURL: URL { supportDirectory.appendingPathComponent("bridge-remote.sock") }
    static var bridgeScriptURL: URL { supportDirectory.appendingPathComponent("nook-mcp") }
    /// One file per session with its bridge token (`BridgeTokenFiles`), so the token stays off the agent's command line.
    static var bridgeTokenDirectory: URL { supportDirectory.appendingPathComponent("bridge-tokens", isDirectory: true) }
    /// The MCP servers chosen for a session, as files only that session's agent reads (`SessionMCP`, 0600 in 0700).
    static var sessionMCPDirectory: URL { supportDirectory.appendingPathComponent("session-mcp", isDirectory: true) }
    /// The `sudo -A` helper every session Nook starts gets as `SUDO_ASKPASS` (see SudoAskpass).
    static var askpassScriptURL: URL { supportDirectory.appendingPathComponent("nook-askpass") }
    /// Symlink to the bridge script without spaces (~/.nook/nook-mcp), for commands typed in a shell.
    static var spaceFreeBridgeURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".nook/nook-mcp")
    }
    /// The command line for scripts (`NookCommandLine`).
    static var commandLineURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".nook/nook")
    }
    /// One folder per kept agent (`SessionKeeper`): short, since a socket's path must be.
    static var keeperDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".nook/keep", isDirectory: true)
    }
    /// Nook's browser extension: the socket its native messaging host talks to, the host script, and the copy of the
    /// extension a browser loads (see BrowserExtensionHost).
    static var browserSocketURL: URL { supportDirectory.appendingPathComponent("browser.sock") }
    static var browserHostScriptURL: URL { supportDirectory.appendingPathComponent("nook-browser-host") }
    static var browserExtensionDirectory: URL { supportDirectory.appendingPathComponent("Browser Extension", isDirectory: true) }
    static var databaseURL: URL { supportDirectory.appendingPathComponent("nook.sqlite") }
    /// Folders of sessions started without a project (`ScratchProjects`): ~/.nook/scratch, beside ~/.nook/worktrees.
    /// Made once: the agent list asks for it for every row on every redraw, and looking up the home folder each time
    /// cost a noticeable share of the main thread.
    static let scratchDirectory: URL =
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".nook/scratch")
}
