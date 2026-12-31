# Using the canvas

Shortcuts are in [keybindings.md](keybindings.md); knobs are in
[configuration.md](configuration.md).

## Moving around

Drag empty space to pan. Scroll over a terminal scrolls the terminal (wheel or
trackpad, no modifier); scroll over empty canvas pans (two-finger trackpad) or
zooms toward the cursor (mouse wheel). Pinch zooms too. Zoom runs 0.03-4.0×
by default; above 1.0 the texture magnifies, so use per-pane `⌘+/-` for sharp
big text.

`⌘0` fits all panes. Two-finger double-tap toggles actual size vs fit-all.
`⌘P` browses every attached session's panes, most recently used first (the one you were on before is picked, like alt-tab), and glides the camera to the pick. Pick a session's row instead to switch to it, attaching the host first if it isn't.
`⌘⇧P` opens the command palette: every action, and the ones plugins add.
`⌘H/J/K/L` focuses the nearest pane in that direction; the camera centers and
zooms to fit it (both configurable).

`⌘Z` focus-zooms a pane into a sharp local fullscreen: the surface reflows and
re-renders vector-crisp, never a raster upscale. A `⤢` marker and accent
chrome show while zoomed. The toggle restores frame and camera; focus moves,
`⌘0`, titlebar/resize grabs, and double-tap exit; pan, wheel, and pinch hold.
The expanded pane follows the available space when you change monitors or
resolution. Leaving fullscreen restores the original pane and camera.

## Panes

`⌘T` opens a pane beside the focused one (direction and size configurable),
focuses and centers it. It inherits the focused pane's cwd and `⌘+/-` zoom,
but starts independent work: no group membership or spawn cable.
`⌘⇧H/J/K/L` splits on a fixed side and stays with the current work.
`⌘W` closes, `⌘R` renames (the
`✻`-style names in the titlebar; on a grouped pane it renames the group).
Opt-drag on empty space draws a pane of whatever size you drag.

Drag the titlebar to move (the whole band grabs), edges and corners to
resize; the PTY reflows live. Click focuses (`focus-follows-mouse = true`
focuses on hover). Click-drag inside a terminal selects text.

Mouse drags never shove anything aside: they slide along collisions and hold
when wedged. Only keyboard grow shoves (`allow-mouse-drag-to-push = true` opts
mouse drags in).

## Names

A pane you haven't named wears an auto name, so a canvas of shells reads at a
glance:

| running | name |
| --- | --- |
| idle shell | `gct`, or `gct/Canvas` (repo, else the shortest dir that tells it from the others: `a/api`, `b/api`) |
| editor, pager, git UI | `nvim · gct` |
| anything else | `make -j8 · gct` |
| coding agent | `claude · gct · pip fit` (the task is the program's own title) |
| linked git worktree | `gct@feat-x` |

`gctd open worktree=feat-x` (or `gct.pane.open{worktree="feat-x"}`) opens the
pane in branch feat-x's worktree of the repo you're in, made beside it as
`<repo>-feat-x` the first time and reused after; a new branch starts from your
HEAD. Agents on parallel branches each get one and never edit the same files.
`git worktree remove` is yours to run.

`⌘R` sets a custom name; renaming to nothing hands it back to auto. A
foreground command only counts once it holds for about a second, so an `ls`
doesn't flicker the title. Remote panes are named per host.

## Cables

A pane that spawned another (`gctd open` from it or `⌘⇧H/J/K/L` from the
focused pane) is wired to it with a cable. Each cable gets one color from your
ghostty palette, hashed from its "start -> end" window names when the cable
first appears; it keeps that color if the windows are renamed later.
`cable-color` paints every cable one hex or `palette:N` instead. Cables are
ropes under gravity, plugged in at window centers. Reels at each window and tie
wind spare rope in to `cable-slack`, and pay out only when the ends move apart.
Every other pane is solid, so cables drape over tops and catch on corners; a
pane that stretches one more than 10% gets passed through instead, until the
rope is clear of it. Cables touching the focused pane sit forward.

Strands leaving one pane side get a **tie** that gathers them into a bundle.
Press on a cable and drag across the strands you want together (a line follows
the mouse); release and they're tied where you crossed. Drag a tie to slide it
along the cable, double-click it to remove it. Empty space still pans. Ties on a
shared cable never pass or overlap each other. The daemon keeps ties, so they
survive a restart; `gctd tie <parent> <child>...` makes one from a script and
`gctd untie <tie>` removes it. A tie only holds strands that can pass it
heading the way the bundle flows (no loops; the direction comes from how the
ports face, so children spread far up and down still tie), and only across one
daemon.
`cables = false` turns all of it off.

## Dim and notices

Unfocused panes that have gone quiet fade (`dim-inactive`, `dim-delay`);
output wakes them. Panes that are blocked (OSC 7501) or have a notice never
dim.

A pane that wants you gets a desktop notification and a `●` in its titlebar
until you focus it or type: OSC 9 / OSC 777, the bell, an OSC 7501
`blocked`/`done`/`error`, or `gctd notify`. Clicking the notification focuses
the pane. Nothing fires for the pane you're looking at. `notifications =
false` turns it off.

Dead keys, accents, and IME composition work: keys route through the text
input system, preedit renders inline at the cursor.

## Groups

Groups are a convenience, not a hierarchy. A pane without one is perfectly
normal.

Multi-select first: right-drag empty space to stage a selection, `⇧`-click a
titlebar to toggle one pane, `⌘D` toggles the focused pane, `⌘⇧D` clears.
Drag a selected titlebar to move the block rigidly. `⌘W` closes every selected
pane. `⌘G` groups the selection into a colored box you can drag, rename, and
recolor from its right-click menu: Auto (hashed from the name onto your
ghostty palette), a 2x8 swatch grid of its ANSI colors, or a custom color. A directional split from a grouped pane
joins that group; loose panes in the way are shoved aside along the split axis
and foreign groups refuse the join. A group with no members left is deleted.

Right-click anywhere off-pane pops one menu: selection actions when live,
group actions on a group background, plus "New pane here".

## Arrange

**Arrange Islands** (`⌘⇧A`, config action `relax-layout`) sorts the whole canvas
into islands, one per project or worktree. The focused pane and the camera hold
still and everything else gathers around them.

```
┌ api ───────────────────┐   ┌ ui ─────────┐
│ claude  build   server │   │ codex  vite │
│ codex   tests          │   └─────────────┘
└────────────────────────┘
```

- In an island, each agent leads the panes it opened. Exited panes go last.
- A shell outside any project joins the island it belongs to, judging by what
  opened it, paths and ports on its screen, your focus switches, and where it
  sits. No clear answer: it stays on its own.
- A subagent alone in a worktree stays with the agent that opened it.
- Related islands (worktrees of one repo, one opened from the other) end up
  next to each other. The rest keep their rough direction.
- Groups move as blocks and floating panes stay put. With a selection, only
  the selection moves.
- Panes you dragged move too. **Undo Arrange** puts them back.

Press it again and nothing moves. **Arrange → Explain Workspace…** lists the
islands and why each stray joined.

**Compact Workspace** (Arrange menu, config action `compact-workspace`, no
default key) is the careful one. It starts from the focused terminal. An explicit group wins. For loose panes, GCT weighs spawn
links, project and task context, focus and input history, and window positions.
It also compares a few signals from visible terminal text, such as local ports
or service names, without saving the text. Proximity or the same cwd alone
won't merge separate tasks. A workspace that already fits may not move at all.

Significantly dragging a pane keeps its chosen position for future compaction,
even if it still belongs to the task. The pane's titlebar menu also offers
**Keep Position in Workspace** and **Allow Workspace to Move This Pane**.
The focused pane and camera stay put, sizes and explicit group membership
don't change, and compaction never runs on its own when a pane opens or closes.

After a compaction, **Explain Workspace…** shows the decision for the focused
workspace, or previews current inference if none is available. It lists which
panes connected, which signals counted, and why other panes stayed out. The
report contains signal names, not terminal text, and can be copied.

**Relation** in the Arrange menu still draws a left-to-right tree of the cables:
children sit to the right of their parent, siblings stack in top-to-bottom
order, and unrelated trees wrap in rows. It uses the selection, else the
focused group, else the whole canvas. Outside a group, groups move as blocks.

Panes glide to their new spots over `camera-animation-duration`, and they don't
fly through each other. They go around, wait their turn, or step aside to let
one out, even panes that weren't going anywhere (never the focused one). A busy
arrange takes up to three times as long. Groups fly as one block. Floating
panes and resizes take the straight line, and so does everything when more than
40 panes move at once.
**Undo Arrange** reverts any of these.

## Floating

`⌘F` floats a pane over its scope: a grouped pane over its siblings, an
ungrouped one over every other ungrouped pane. It stacks above tiled panes
with a `⬆` marker and deeper shadow. Foreign group bounds still block
floaters, tiled panes slide under floaters instead of shoving them, and `⌘F`
again re-tiles it. With `allow-window-overlap = true` everything already
overlaps, so floating only changes stacking and the marker.

## Persistence

The daemon (`gctd`) persists layout and groups to
`~/Library/Application Support/Grand Central Terminal/state.json`. On daemon
restart it respawns shells in their recorded cwd and rects and restores groups
(members pruned to live panes). Scrollback lives with the daemon (8 MiB ring
per pane) and replays on attach. The daemon remembers the alternate screen and
mouse settings that were active at the start of that history. Clicks and
scrolling keep working after you reopen GCT even if a long-running program's
initial setup has scrolled out of the buffer.

Programs can ask to come back after a restart with the Program Resume
Protocol (OSC 7577, [spec](https://www.superlogical.com/rex/docs/build/program-resume)).
A program that finds `OSC7577_TOKEN` in its environment sends a report with its
resume `argv` (and `cwd`), signed with that token. The daemon keeps one record
per pane, in `state.json` (0600), and on restart runs the program in place of
the shell: `exec` through the login shell, so its startup files run first and
the arguments are never parsed as shell source. The record goes when the program
sends `clear`, when it reports something refused, or when its pid has been gone
for two seconds. Restored programs are new processes and must report again.
Root never gets a token (the protocol is off), and a `cwd` that no longer
exists means no resume. Unlike the spec's preference, a restored command is the
pane's first process, not a job of the shell, so it ends the pane when it exits.

`⌘Q` quits the canvas; panes keep running. The Dock menu's "Quit Daemon" kills
every terminal. A Dock click re-summons a doom-hidden window.

```sh
gctd status     # list panes
gctd stop       # kill daemon + panes
gctd version    # print the gctd version
```

## Pane environment

Each pane's shell runs via `ptyexec`, which takes a fresh session, claims the
slave pty as its controlling terminal, and execs the shell. Without the ctty,
`TIOCSWINSZ` never delivers `SIGWINCH` and tty signals (^C, ^Z, job control)
don't work. The environment pins `TERM=xterm-256color`, `COLORTERM=truecolor`,
and `LANG=en_US.UTF-8` (GUI-launched daemons inherit launchd's sparse env,
which turns htop monochrome) and strips `NO_COLOR`, because panes are new
terminals and should color. `GCT_PANE_ID`, `GCT_SOCK` and `GCT_BIN_DIR` tell
`gctd` which pane, daemon and binary it belongs to (see [agents](agents.md#scripting)).

The native canvas supports Kitty graphics through libghostty. Panes set
`TERM_PROGRAM=GrandCentralTerminal-libghostty` so programs such as Codex
can recognize the renderer. Use `GCT_PANE_ID` to detect a GCT pane in a
script. The canvas reports pixel dimensions for image previews at the
display's native scale. Zooming the camera leaves those dimensions alone.
