// gctd help text: one table feeds both `gctd help` and `gctd help <cmd>`
// (also `gctd <cmd> --help`), so a synopsis is written exactly once.

import Foundation

struct CommandHelp {
    let name: String
    let synopsis: String
    let summary: String
    var notes: String = ""
}

private let paneRef = "<pane> is a uuid (or pane:<uuid>), a unique id prefix or suffix (4+ chars), an exact name, or self."
let moveUsage = "move <pane> rect=x,y,w,h [manual=true|false]"

let commandHelp: [CommandHelp] = [
    CommandHelp(name: "stop", synopsis: "stop",
                summary: "kill daemon + panes"),
    CommandHelp(name: "version", synopsis: "version",
                summary: "print the gctd version (--version)"),
    CommandHelp(name: "help", synopsis: "help [command]",
                summary: "all commands, or the details of one"),

    CommandHelp(name: "open",
                synopsis: "open [cwd=..] [name=..] [cmd=..] [group=..] [parent=<pane>] [side=right|left|above|below] [job=..|cells=cols,rows|size=w,h|w%,h%|rect=x,y,w,h] [hud=<corner>] [host=<peer>] [worktree=<branch>] [--keep-open] [--wait [for=<span>]]",
                summary: "open a pane beside focused/origin, print its id",
                notes: """
                side= the caller's edge it lands on (default right).
                One size, required: job= sizes by what it's for, in cells:
                agent 100x50, log 160x40, server 100x30, progress 100x20, column 40x80.
                cells=cols,rows for anything else. size= is world points, or a share
                of the caller: size=33%,100% beside a 900x560 caller is 297x560.
                rect= pins spot and size. Under 20x20 cells is refused, HUDs too.
                The pane never takes focus (unless nothing is focused); `gctd focus` does.
                parent= wires it to that pane, whoever calls.
                host= runs it on a [host.<peer>] machine.
                worktree=feat-x runs it in branch feat-x's git worktree of the repo cwd is
                in, made beside the repo (/code/gct-feat-x) the first time, reused after.
                A new branch starts from cwd's HEAD. One agent per worktree, no stepping
                on each other. On host=, give a cwd= in a repo there.
                hud=top-left (or bottom-left, top-right, bottom-right) docks it to the
                screen instead of the layout: it stays put while the camera moves and
                across sessions. job=, cells= or size=w,h in screen points; dx= dy= set the gap
                from that corner (default 16). No side=, rect= or group.
                --wait blocks until the pane's program ends and exits with its status
                (id is printed first), like `rex run --wait`. for=10m gives up after
                that long and exits 124.
                a cmd= that fails leaves its pane (dimmed, "dead") with its scrollback,
                so you can dump it; --keep-open does on success too. It goes on `gctd close`, or after
                keep-open-ttl in config.toml (default 7d, 0 = until closed).
                """),
    CommandHelp(name: "tie", synopsis: "tie <parent> <child>... [at=0.4]",
                summary: "tie the cables from <parent> to each <child> into one bundle; prints the tie id"),
    CommandHelp(name: "untie", synopsis: "untie <tie>",
                summary: "remove a tie"),
    CommandHelp(name: "move", synopsis: moveUsage,
                summary: "place a pane; manual=true keeps its position during workspace compaction"),
    CommandHelp(name: "hud", synopsis: "hud <pane> on|off [corner=top-left] [size=w,h] [dx=..] [dy=..]",
                summary: "dock a pane to the screen (a HUD), or send it back to the canvas",
                notes: """
                A HUD keeps its place on screen while the camera pans and zooms, and
                stays up when you switch session. Good for a monitor TUI.
                on: corner= top-left (default), bottom-left, top-right or bottom-right;
                size= screen points (default: the pane's own size); dx= dy= the gap
                from that corner (default 16).
                off: back on the canvas, at the spot it had before it was docked.
                """),
    CommandHelp(name: "list", synopsis: "list [--json]",
                summary: "panes + groups, one per line (alias: status)",
                notes: """
                --json prints one object: panes, guests, groups, peers, ties,
                with full ids and fixed keys. Parse that, not the lines.
                """),
    CommandHelp(name: "inspect", synopsis: "inspect [<pane>] [--json]",
                summary: "everything the daemon knows about one pane (default: self)",
                notes: "name, state, host, cwd, foreground process, repo, group, parent, placement."),
    CommandHelp(name: "hosts", synopsis: "hosts [--json]",
                summary: "peer machines this daemon dials, and whether each link is up"),
    CommandHelp(name: "ticket", synopsis: "ticket [--relays]",
                summary: "what another machine needs to link to this daemon (needs --port)",
                notes: """
                "gct1…": who this daemon is (its endpoint id and post-quantum identity)
                and where (addresses, relays). Not a secret: the token is. Paste it
                as `ticket =` in a [host.<name>], into Connect to Session, or --remote.
                It changes as addresses do; an old one keeps working while any of its
                addresses or relays still does.
                --relays prints this daemon's relays as `<url> <pin> <port>` lines, for
                a [relay.<name>] table elsewhere. Local only: never over --remote.
                """),
    CommandHelp(name: "token", synopsis: "token [set <token> | rotate]",
                summary: "show or change the token machines need to link here, live",
                notes: """
                rotate makes a random 256-bit one and prints it. Either way the daemon
                switches at once, drops every machine linked with the old token, and
                keeps the new one in a 0600 file next to state.json for its next launch.
                `token set ""` opens it: the ticket alone gets in. The web door stays
                shut without one, and a new token logs out every browser too.
                A --token/GCT_TOKEN at launch beats the file, every launch.
                Local only: never over --remote.
                """),
    CommandHelp(name: "tunnel", synopsis: "tunnel <host> <port>",
                summary: "localhost here to localhost:<port> on another machine; prints the local end",
                notes: """
                <host> is a [host.<name>], a ticket (with --token) or an ssh destination.
                The local port is <port> too when it's free here, else any.
                Prints localhost:<port> and holds the tunnel open until ^C: a dev
                server on that machine opens in a browser on this one. It rides the
                same link as everything else: gctnet for a ticket, `ssh -L` for ssh.
                The canvas does this by itself when you ⌘-click a localhost URL in
                a remote pane.
                """),
    CommandHelp(name: "stats", synopsis: "stats [--once]",
                summary: "this machine's CPU (per core), memory, swap, GPU and load, live",
                notes: """
                Redraws every 2s, sized to the pane: made for a HUD (the stock `stats`
                plugin opens one per host). GPU: Apple Silicon and AMD via IOKit on macOS;
                AMD/Intel sysfs or nvidia-smi on Linux. --once prints one line and exits.
                """),
    CommandHelp(name: "quota", synopsis: "quota [--once]",
                summary: "how much of Claude Code's and Codex's plan windows is used, live",
                notes: """
                Codex: read from its newest session file (ChatGPT sign-in). Claude Code
                says it only to its statusline, so set "statusLine" to
                `gctd agent statusline [your own statusline command]` in
                ~/.claude/settings.json: it keeps a copy and prints what yours prints.
                Snapshots as of each agent's last reply. --once prints plain lines.
                """),
    CommandHelp(name: "bridge", synopsis: "bridge",
                summary: "pipe stdin/stdout to this daemon's socket (what an `ssh =` host runs)",
                notes: """
                `ssh me@box gctd bridge` is a link with no open port on box: ssh decides
                who gets in. [host.<name>] ssh = "me@box" runs exactly that.
                """),
    CommandHelp(name: "wait", synopsis: "wait <pane> [for=<span>]",
                summary: "block until a pane's program ends; exit with its status",
                notes: """
                Exit(n) is n, death by signal is 128+signal. A pane closed by a
                client has no status: exit 1. Panes that ended recently (last 256)
                still answer; older or unknown ones exit 3.
                for=90s, 10m, 2h gives up after that long and exits 124; the pane keeps running.
                """),
    CommandHelp(name: "dump", synopsis: "dump <pane> [limit=N] [--strip-ansi]",
                summary: "scrollback snapshot (id prefix, name, or self)"),
    CommandHelp(name: "send", synopsis: "send <pane> [text]... [--no-newline] [--paste]",
                summary: "type text into a pane (presses Enter after; --no-newline to skip; --paste brackets it; \\xHH/\\e/\\n/\\t escapes; no text reads stdin)"),
    CommandHelp(name: "browse", synopsis: "browse <url | file>",
                summary: "open a link or a file on the machine showing this pane",
                notes: """
                In remote panes $BROWSER, xdg-open and open already end up here. The canvas
                asks first unless you're looking at the pane. Files open as a preview.
                """),
    CommandHelp(name: "notify", synopsis: "notify <pane> [title=..] <text>...  |  notify <pane> --hook",
                summary: "desktop notification, click focuses the pane (--hook: Claude Code hook payload on stdin)"),
    CommandHelp(name: "close", synopsis: "close <pane>",
                summary: "terminate a pane"),
    CommandHelp(name: "rename", synopsis: "rename <pane> name=..",
                summary: "name a pane"),
    CommandHelp(name: "group", synopsis: "group <pane>... name=.. [color=#..]",
                summary: "group panes (2+), print group id"),
    CommandHelp(name: "ungroup", synopsis: "ungroup <group>",
                summary: "dissolve a group (panes survive)"),
    CommandHelp(name: "focus", synopsis: "focus <pane>",
                summary: "focus + center a pane on the canvas"),
    CommandHelp(name: "camera", synopsis: "camera [pane] [x=.. y=..] [zoom=..] [dur=..]",
                summary: "glide the camera to a world point or pane"),
    CommandHelp(name: "do", synopsis: "do <action> [pane] [dur=..]",
                summary: "run a keybind action (fit-all, zoom-pane..)"),
    CommandHelp(name: "font", synopsis: "font <+N|-N|reset> [pane]",
                summary: "grow or shrink terminal text (points) on every pane, or one; lasts until relaunch"),
    CommandHelp(name: "session", synopsis: "session <name>",
                summary: "show a machine's canvas: local or a [host.<name>] (`gctd hosts`)",
                notes: """
                The canvas talks to one daemon at a time, and only that daemon's gctd
                reaches it. After `session enterprise` it hears enterprise's gctd, not
                this machine's: to come back, run `gctd session local` on enterprise.
                """),
    CommandHelp(name: "lua", synopsis: "lua <file.lua | -e code | -> [key=value]... [--args json|@file] [--json] [--for <span>] [--fail-fast] [--pane <pane>] [--plugin <name>]",
                summary: "run a Lua script against this daemon: open panes, react to events, keep timers",
                notes: """
                A file ends in .lua or has a slash; -e takes code, - reads stdin. key=value
                words reach the script as gct.args (3, 1.5, true, false keep their type);
                --args takes JSON, inline or @file. A returned value prints as JSON.
                The script runs here, in this process: gctd itself never executes it. With
                gct.on handlers or timers it stays up until gct.stop(), --for <span>, ^C or
                the daemon going away. Handler errors print and the script carries on;
                --fail-fast exits 1 on the first. --pane acts as that pane (default: the
                caller). Scripts in ~/.config/gct/autoload/ start with the daemon.
                --plugin runs an installed plugin by name (see `gctd help plugin`).
                See docs/scripting.md.
                """),
    CommandHelp(name: "plugin", synopsis: "plugin install [owner/repo | url] [--name NAME] [--ref REF] | list [--json] | update [name] | remove <name>",
                summary: "install, list, update and remove Lua plugins in ~/.config/gct/plugins/",
                notes: """
                install  clone owner/repo (GitHub) or a git URL, pin its commit in plugins.lock;
                         with no argument, put back every plugin plugins.lock names
                list     name, version, commit and source; (local) means a folder you made
                update   fetch and move to the ref's tip (a tag or commit stays put), re-pin
                remove   delete a plugin gctd installed; your own folders are left alone
                --name   folder name (default: the repo's)   --ref  a branch, tag or commit
                A plugin is a folder with init.lua returning { setup = function(opts) end };
                opts come from [plugin.<name>] in config.toml (`enabled = false` keeps it off).
                Plugins start with the daemon, one process each. A plugin runs with your
                permissions: read it before you install it. See docs/scripting.md.
                """),
    CommandHelp(name: "agent", synopsis: "agent setup|status|remove|show|context|guard|statusline [--agent NAME]... [--project] [--dry-run] [--force] [--json]",
                summary: "teach coding agents about GCT: a skill and session hooks",
                notes: """
                setup    install both for each agent found (claude, codex, opencode, pi); safe to rerun
                status   current, outdated, missing, foreign, unreadable or unsupported; exit 1 unless all current
                remove   take both back out, for every known agent
                show     print the guide the installed skill points at (upgrading gctd updates it)
                context  where the caller is, one line (what the SessionStart hook prints)
                guard    PreToolUse hook (claude): denies Bash run_in_background inside a pane
                statusline  Claude Code statusLine tap for `gctd quota`; runs your own after it
                --agent NAME  only that agent, found or not; repeat for several
                --project     the current repository instead of your account
                --dry-run     report what would change
                --force       replace a `gct` skill gctd didn't install
                --json        machine-readable result
                """),
]

private let helpFooter = """

      <pane>    \(paneRef)
      Env:      GCT_PANE_ID (this pane), GCT_SOCK (this daemon), GCT_BIN_DIR (the gctd
                matching this daemon, first on PATH inside panes)
      Remote:   --remote=<[host] name | ticket | ssh dest> (GCT_REMOTE) runs the command
                on that daemon; --token=.. (GCT_TOKEN) is its token
      Serve:    gctd --port=N puts the daemon on the network (iroh QUIC on UDP N,
                post-quantum key exchange only) with a relay on --relay=M (7422,
                TCP+UDP; "off" for none), advertised as --relay-host=name,..
      Web:      gctd --web=N serves the session to browsers on TCP N (HTTPS, PQ key
                exchange only, token login; installs as an app on phones).
                Self-signed unless --web-cert=a.pem --web-key=b.pem. [web] port = N in
                config.toml does the same for the daemon the app starts
      Exit:     0 ok, 1 failed, 2 bad command line, 3 target missing or ambiguous,
                4 daemon unreachable, 124 wait for= timed out; wait/open --wait
                return the program's status
    """

private func indented(_ text: String, by pad: String) -> String {
    text.split(separator: "\n", omittingEmptySubsequences: false)
        .map { $0.isEmpty ? "" : pad + $0 }
        .joined(separator: "\n")
}

// Text for `help [cmd]`; nil when cmd is not a command.
func helpText(_ command: String?) -> String? {
    guard let command else {
        var out = "usage: gctd <command> [args]   (no command runs the daemon itself)\n\n"
        for c in commandHelp {
            out += "    \(c.synopsis)\n\(indented(c.summary, by: "          "))\n"
        }
        return out + helpFooter + "\n"
    }

    let key = command == "--version" ? "version" : (command == "status" ? "list" : command)
    guard let c = commandHelp.first(where: { $0.name == key }) else { return nil }

    var out = "gctd \(c.synopsis)\n\n  \(c.summary)\n"
    if !c.notes.isEmpty { out += "\n" + indented(c.notes, by: "  ") + "\n" }
    if c.synopsis.contains("<pane>") { out += "\n  \(paneRef)\n" }
    return out
}

func printHelp(_ command: String?) -> Never {
    guard let text = helpText(command) else {
        bad("no help for \(command ?? ""); try `gctd help`")
    }
    fputs(text, stdout)
    exit(CLIExit.ok.rawValue)
}
