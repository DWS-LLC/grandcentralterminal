// Agent-facing text, embedded so the binary carries it: nothing to stage,
// nothing to fetch. `stub` is the only thing `gctd agent setup` installs;
// `guide` is what the stub tells the agent to read via `gctd agent show`,
// so upgrading gctd upgrades what every agent knows.
//
//   agent's skill dir          gctd
//   SKILL.md (stub)  ──────▶  `gctd agent show`  ──▶  guide
//   (never changes)            (always current)

import Foundation

enum AgentGuide {
    // Marks a SKILL.md as ours; a `gct` skill without it is someone else's.
    static let marker = "<!-- managed by `gctd agent setup`; edits are overwritten -->"

    // Installs before the stub copied the whole guide. Still ours, outdated.
    static let legacyMark = "Grand Central Terminal agent skill"

    static func isOurs(_ text: String) -> Bool {
        text.contains(marker) || text.contains(legacyMark)
    }

    static let stub = #"""
---
name: gct
description: Use INSTEAD of run_in_background / native background tasks. Run every dev server, watcher, build, test run, or log tail in a Grand Central Terminal pane (`gctd open`), and inspect terminals with `gctd dump`. Also for small always-on-screen monitors (stats, charts, log watchers, dashboards) as HUD panes, and when the user mentions GCT, panes, or showing terminal output.
---
\#(marker)

Run `gctd agent show` and follow what it prints. The guide lives in the
installed gctd, so upgrading gctd updates it.

No `gctd` on PATH: `~/Library/Application Support/Grand Central Terminal/bin/gctd agent show`.

"""#

    static let guide = #"""
# GCT — Grand Central Terminal

Terminals on an infinite canvas. The daemon (`gctd`) owns every PTY, so panes
outlive the app and the agent. Anything that outlives one command goes in a
pane the user can watch; `run_in_background` is invisible to them.

## Where you are

Every pane has `GCT_PANE_ID` and `GCT_SOCK`; `self` means your pane. The
`gctd` on PATH matches the daemon. If a startup file reordered PATH, call
`$GCT_BIN_DIR/gctd`. No `GCT_PANE_ID` means you are outside GCT: `gctd list`,
pick the pane, and ask if it isn't obvious.

## Pick the target

| The user says | Target |
|---|---|
| "here", "beside you", nothing | `self`. Open from your own pane; it lands next to you |
| a name | the pane or group with that name. A name always beats `self` |
| "the focused pane", "the current tab" | the daemon can't see focus. Ask for a name |

`<pane>` is a uuid, a unique id prefix or suffix (4+ chars), an exact name, or
`self`. Ambiguous exits 3 and lists the candidates.

## Do it

| The user asks | You run |
|---|---|
| start the dev server, tell me when it's up | `ID=$(gctd open name=dev job=server cmd="npm run dev")`, then `gctd dump $ID --strip-ansi limit=2000` until it says ready |
| run the tests, fix what fails | `ID=$(gctd open --keep-open name=tests side=right size=50%,100% cmd="pytest -q")`, `gctd wait $ID for=10m`, then `gctd dump $ID --strip-ansi limit=2000` for the failures, fix, `gctd close $ID` |
| only need pass or fail | `gctd open --wait name=build job=server cmd="make"`. Exit status is the command's; on failure the pane stays, so `dump` then `gctd close` it |
| type into a REPL (psql) | `gctd send psql "select count(*) from users;"`, then `gctd dump psql --strip-ansi limit=2000` |
| tail a log | `gctd open name=api-log job=log cmd="tail -f api.log"` |
| hand work to a subagent | `gctd open name=<task> job=agent cmd="claude ..."`: big enough that the user can follow its log |
| subagents on separate branches, same repo | add `worktree=<branch>` to each: its own checkout beside the repo (`/code/app-<branch>`), made once, reused after, so two agents never edit the same files |
| run it on another machine | add `host=<peer>`; `gctd hosts` lists them |
| ping me when it's done | `gctd notify self "tests are green"` |
| react to events, hold a timer, script several steps | `gctd lua script.lua` or `gctd lua -e '...'`: `gct.on("terminal.child_exited", fn)`, `gct.pane.open{...}`. See docs/scripting.md in the repo |
| close what you opened | `gctd close <id>` for each id you kept, then `gctd list` |
| what is running, did it exit | `gctd list --json` (one line, stable keys: `jq -r '.panes[] \| select(.exited \| not) \| .name'`), `gctd inspect <pane> --json` for one pane in full |
| name or rename a pane | `gctd rename <pane> name=server` |
| tie a pane to the one it came from | `gctd open parent=<id> ...` wires a cable to `<id>`; opening from a pane does it for you |
| show a pane's progress in its titlebar | print OSC 7501: `printf '\033]7501;state=working:app=build:progress=40\033\\'`. States `working`, `blocked`, `done`, `error`; `msg=<base64>` adds text |
| "top in a narrow pane on the right" | `gctd open name=top side=right job=column cmd=top` |
| "put it below / to the left" | `side=below size=100%,30%`, `side=left size=40%,100%` |
| "keep it on screen while I move around", a stat monitor, chart or log watcher | a HUD: `gctd open name=mon hud=top-left job=column cmd=<tui>`. See HUDs below |
| make the text bigger or smaller | `gctd font +2`, `gctd font -2`, `gctd font reset` (add a pane to change only it) |
| switch to session "X" | `gctd session X` (`local` or a name from `gctd hosts`). The canvas then hears only X's daemon, so to switch back run `gctd session local` from a pane on X |

## Size it for the job

`open` refuses without a size. Pick it by what the pane is for, in cells:

| The pane is | `job=` | cols x rows |
|---|---|---|
| a subagent the user follows along | `agent` | 100x50 |
| a log tail, wide lines | `log` | 160x40 |
| a dev server, a build | `server` | 100x30 |
| a progress monitor, a wide bar | `progress` | 100x20 |
| an agent or stat monitor, a tall column | `column` | 40x80 |

None fits: `cells=cols,rows`. Nothing under 20x20 cells opens, HUDs
included: `open` refuses it.

`size=w,h` is **points**, not cells: `size=120,30` is a titlebar with no rows,
and gets refused. Use it only for a share of your own pane,
`size=33%,100%`. `side=` picks which edge of your pane it lands on: `right`
(default), `left`, `above`, `below`. Both need you to be in a pane (or
`parent=`), and the daemon still keeps clear of everything else.
`open` never takes focus from the user, so a server can start behind their
work. `gctd focus <id>` brings one forward when they ask.

`cmd=` runs through the
login shell, so `&&`, pipes and quotes work. Omit `cmd=` for a plain shell.

A pane closes when its command exits 0 and takes the scrollback with it. One
that fails stays, dimmed and marked "dead", so `gctd dump` still shows why
(`^C` closes it). `--keep-open` keeps it on success too. A dead pane goes when you `gctd close` it,
or after `keep-open-ttl` in config.toml (default 7d, `0` = until closed).
Don't leave them lying around.

`gctd wait <pane> for=10m` blocks until the program ends and exits with its
status, or exits 124 when the time is up (the pane keeps running). `for=` also
works on `open --wait`.

## Example: tests in a split

Runs beside you, closes itself on green, zooms and stays open on red or on
timeout.

```sh
#!/bin/sh
cmd="${1:-make test}"

id=$(gctd open --keep-open name=tests side=right size=50%,100% cmd="$cmd")

if ! gctd wait "$id" for=10m; then
  gctd do zoom-pane "$id"
  exit 1
fi
gctd close "$id"
```

## HUDs: stats, charts, log watchers

A HUD is a pane docked to the screen instead of the canvas. The camera never
moves or zooms it, and it stays up when the user switches session. That makes
it the place for something to glance at while working: a stat monitor, a
chart, a log watcher. A server, a build or anything the user drives is still
a normal pane.

```sh
gctd open name=load hud=top-left job=column cmd="..."
```

Two are ready-made: `cmd="gctd stats"` (CPU per core, memory, GPU of the
machine it runs on; add `host=<peer>` for another) and `cmd="gctd quota"`
(Claude Code and Codex plan usage). `gctd stats --once` and `gctd quota --once`
answer in one line when you only need the numbers.

Put HUDs along the edges, like a sidebar, so the canvas keeps one big open
area: camera fits, `⌘Z` and `⌘⇧Z` land beside HUDs, never under them.

1. **Left edge first.** One `hud=top-left job=column` for agent or stat
   monitors. A second goes below it at `dy = 16 + h above + 16` (`h` from
   `gctd list --json`); `cells=40,20` keeps a stack short.
2. **Then the bottom edge.** `hud=bottom-left job=progress` for progress bars
   and log watchers, the next at `dx = 16 + w before + 16`. `bottom-right` ends
   the row.
3. **Right and top only when the user asks for it.**

- `hud=` is `top-left`, `bottom-left`, `top-right` or `bottom-right`. `dx=` and
  `dy=` set the gap from that corner (default 16).
- Size with `job=` or `cells=`, like any pane; 20x20 cells is the smallest.
  `size=w,h` is screen points with the titlebar included. No `%`, no `side=`,
  no `rect=`, no `group=`.
- A HUD never takes focus. `gctd hud <pane> off` sends it back to the canvas;
  `gctd hud <pane> on corner=bottom-left` docks a pane you
  already have.
- The user hides every HUD with `⌘⇧O` and brings them back with it. Tell them.

Any command that prints the number or lines you care about becomes a monitor
when it runs in a loop that redraws from the top. `printf '\033[H\033[J'` clears:

```sh
# stats: load and disk, every 2s (top of the left column). Short lines: 40
# columns, and a wrapped line eats a row.
gctd open name=stats hud=top-left cells=40,20 \
  cmd="while :; do printf '\033[H\033[J'; uptime | sed 's/.*load averages*: /load /'; df -h / | awk 'NR==2{print \"disk \" \$5 \" used, \" \$4 \" free\"}'; sleep 2; done"

# log watcher: errors only, follows rotation (wide and short, along the bottom)
gctd open name=errors hud=bottom-left job=progress \
  cmd="tail -F app.log | grep --line-buffered -E 'ERROR|WARN'"

# chart: a sparkline of any number you can print once per sample (load here)
cat > /tmp/gct-load.sh <<'EOF'
sample() { uptime | sed 's/.*load averages*: //' | awk '{gsub(",","");print $1}'; }
while :; do sample; sleep 2; done | awk '
  BEGIN { split("▁ ▂ ▃ ▄ ▅ ▆ ▇ █", b, " "); w = 30 }
  { v[n++] = $1; if (n > w) { for (i = 1; i < n; i++) v[i-1] = v[i]; n = w }
    mx = 0.1; for (i = 0; i < n; i++) if (v[i] > mx) mx = v[i]
    s = ""; for (i = 0; i < n; i++) s = s b[int(v[i] / mx * 7) + 1]
    printf "\033[H\033[Jload  %s\nnow %s  peak %s\n", s, $1, mx; fflush() }'
EOF
# below stats: dy = 16 + stats' h + 16, h from `gctd list --json`
gctd open name=load hud=top-left dy=<16+h+16> cells=40,20 cmd="sh /tmp/gct-load.sh"
```

Swap in what the user watches: `kubectl get pods | head -8`, `gh run list -L 5`,
`curl -s 'localhost:9090/api/v1/query?query=up'`, a Datadog or Prometheus
query through `curl | jq`. Keep the sleep at 2s or more. To turn the titlebar's
status red when a number goes bad, print OSC 7501 from the loop
(`state=error:app=api:msg=<base64>`); `gctd notify` pings the user once.

HUDs sit on top of the user's work. Open one or two, small, on an edge; name
them for what they show; close them with `gctd close` when the job is over.
`gctd list --json` has each one's `hud` corner and size.

## Rules

1. `gctd open`, never `run_in_background`, for anything that outlives one command.
2. Always `name=` (named for the task) and `job=` (or `cells=`): size by what it's for, never by guessing points. Tell the user the name so they can look.
3. One group per task: `gctd group $A $B name=<task>`. Panes opened from a
   grouped pane join its group.
4. `dump --strip-ansi` before you claim what a pane printed. Raw VT lies.
5. `send` is keystrokes. One-shot commands go through `open cmd=`; `send` drives
   programs already running, other agents included: it presses Enter for you.
   `--no-newline` skips that; `\xHH` sends any byte (`\x03` is ^C, `\r` is Enter,
   `\n` only a new line in claude and codex). Messages to an agent: always `--paste`.
6. Keep every id you open. Close your panes (and empty groups, and
   dead ones) when the work lands; a server the user still needs stays, named and grouped.
   `gctd list` before you finish.
7. Never `gctd stop`: it kills the daemon and every pane.
8. Never `rect=` a pane across the canvas. Place with `side=` and `job=`.
9. A HUD is for something the user glances at, small and few. Everything else is a normal pane.
10. Exit status: 0 ok, 1 failed, 2 bad command line, 3 no such pane or ambiguous, 4 daemon unreachable, 124 `for=` ran out.

`gctd help` lists every command; `gctd help <command>` has the details.
"""#
}
