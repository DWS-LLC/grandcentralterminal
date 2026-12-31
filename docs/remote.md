# Remote daemons

`gctd` runs on macOS (`.app`-bundled) and Linux. Every machine has one session:
its own canvas. You can create panes on other machines from yours, and you can
attach to their sessions.

Machines link one of two ways:

```
ticket  ─► gctnet: iroh QUIC, hole punching, relays. Post-quantum or nothing.
ssh     ─► ssh user@box gctd bridge. No open port; ssh is the door.
```

![Three remote hosts in formation around local panes, each in its own color](media/remote.jpg)

## Install the daemon

Grab `gctd-<ver>-linux-<arch>.tar.gz` from the releases page (static, runs on
any distro), or build and deploy over ssh. Swift builds in a container on the
remote, so you only need ssh and podman there. This installs a systemd user
service (linger on, restart on failure).

```sh
scripts/build-remote.sh user@host 7420
scripts/install-remote.sh user@host 7420   # prints the [host] table to paste

# or by hand
gctd --port=7420        # on the network: UDP 7420, relay on 7422
gctd token rotate       # make a token; prints it
gctd ticket             # prints gct1…
```

## Point the canvas at it

```toml
# ~/.config/gct/config.toml
[host.enterprise]
ticket = "gct1…"    # `gctd ticket` there
token = "<token>"   # `gctd token` there
color = "#f59e0b"   # optional; default = hashed onto your ghostty palette
# color-dark / color-light override per mode; "palette:N" works too
```

`⌘⇧R` reloads config; the canvas connects and the host's panes join.

Don't want a port open at all? Use ssh. The canvas runs
`ssh <dest> gctd bridge` (key/agent auth only, no prompts), which pipes to
that daemon's unix socket. No ticket, no token, no `--port`:

```toml
[host.enterprise]
ssh = "user@host"   # or an ~/.ssh/config alias, or "-J user@bastion host"
```

`gctd` has to be on the remote's `PATH` (`~/.local/bin` is added for you).

## What a ticket link gives you

```
you ──QUIC, X25519MLKEM768──► their gctd       direct, LAN or hole-punched
  └──────► a relay ──────────► their gctd       when no direct path opens
```

- **Post-quantum only.** Key exchange is X25519MLKEM768 and nothing else; a
  peer that can't do it fails the handshake. No downgrade to negotiate.
- **Post-quantum identity.** iroh names a daemon by an Ed25519 key, which a
  quantum computer forges. So each daemon also has an ML-DSA-65 key, the
  ticket carries its hash, and the daemon signs the session with it. Your
  token is sent only after that signature checks out. A forged Ed25519 key
  gets a connection and nothing else.
- **Hole punching.** Two machines behind NAT find a direct path when one
  exists. A ticket's addresses go stale; the daemon it names doesn't, so an
  old ticket keeps working while any address or relay in it still answers.
- **Relays, bundled.** Every `gctd --port` is also a relay (TCP+UDP 7422):
  whoever links to it can use it to reach anyone else, and tickets carry it.
  Relays see ciphertext. Each client gets 4 MiB/s through one. `--relay=off`
  if you'd rather not; `--relay-host=box.example.com` if it has a name (an
  IPv6-only relay needs one). A relay you want before any ticket names it:

  ```toml
  [relay.home]        # `gctd ticket --relays` there prints these three
  url = "https://box.example.com:7422"
  pin = "<sha-256 of its cert>"
  port = 7422
  ```

  Relays use a self-signed cert pinned by hash, so no CA is involved.
- Keys live in `net/` next to `state.json`, 0600. Delete them and the daemon
  is a new daemon: every ticket for it is dead.

## Tokens

```sh
gctd token              # show it
gctd token rotate       # new random 256-bit one, live
gctd token set <token>  # yours, live
```

Changing it takes effect at once: every machine linked with the old one is
dropped and has to come back with the new. It's kept in a 0600 file next to
`state.json`. `--token`/`GCT_TOKEN` at launch still work and beat the file.
No token means the ticket alone gets in, so set one before a ticket leaves
your hands. `ticket` and `token` only answer on the machine itself.

## Connect without config

Right-click → Session → "Connect to Session…" (also the last row of `⌘P`, and
"Connect To Session" in `⌘⇧P`) opens a sheet like Finder's Connect to Server:
paste a ticket or type `ssh user@host`, or pick a session from the list. The list holds the
hosts you already have and every daemon on the LAN that announced itself.
Then:

1. The token (masked; empty if the daemon has none; not asked for ssh).
2. The session attaches and shows, like any other. Until you save it, it
   lasts this run: it redials when it drops, and quitting forgets it.
3. "Add to config?" writes a `[host.<name>]` table to `config.toml` (name
   and color are asked for) and the host is a normal one from then on.
   "Not Now" asks again next time; "Never for This Host" and "Don't ask again"
   stop it, for that host or every host.

A host already in your config skips the token and just opens. A saved host
shows up under "New remote pane" (a session-only one can only be attached,
because your daemon doesn't know it).

**Discovery.** A `gctd` on the network (`--port`) broadcasts its ticket over
UDP port 7421 every 3 seconds, on every subnet it sits on; never a token.
The canvas listens only while the sheet is open. `GCT_BEACON=0` keeps a
daemon off the list. Broadcasts don't cross routers, so a host on another
subnet is pasted in. The first time, macOS asks to let the
canvas find devices on your local network.

## Sessions

```
canvas ─► local gctd ─ your session ─┬─ local pty
                                     └─ proxy ─gctnet─► enterprise gctd (guest pty)
```

- **Your session** is the local canvas. Right-click empty canvas → "New remote
  pane" → host runs the pty on that machine, but the pane sits in *your*
  layout: it groups, ties and arranges like any other, and wears the host's
  color. `gctd open host=enterprise size=640,360` does the same from the CLI.
- **Their session** is what's on that machine's own canvas. Right-click →
  "Session" attaches the host (nothing attaches on its own, and a relaunch
  starts local-only) and shows it; `⌘⇧E` cycles the attached ones. The sets of
  panes are independent, and each session remembers its camera.
- **Attached sessions stay live.** One is on screen, the rest are parked:
  hidden, not rendering, but still running, so a bell, OSC 9 or agent hook in
  a parked session posts a banner naming its host, and clicking it switches
  there. The Session menu lists every configured host (attached,
  reconnecting, not attached) with unread counts and a Detach row; the window
  title shows how many sessions are attached. `gctd font` and `gctd session`
  from any attached daemon reach the canvas; `gctd camera` and `gctd do` act
  only on the session on screen.
- Your daemon dials every `[host.*]` itself and re-reads `config.toml` when it
  changes, so `⌘⇧R` reaches it too.

## Paste, links and ports

A remote pane's program runs there; your clipboard, browser and Finder are
here. These cross that gap for you:

```
⌘V         an image, copied files ─► put on that machine ─► the path is pasted
⌘-click    http://localhost:3000  ─► tunnel ─► http://localhost:3000 opens here
⌘-click    src/shot.png:12        ─► found from the pane's cwd, there ─► a copy opens here
⇧⌘-click   the same file          ─► Quick Look (or ⌘Y over it)
$BROWSER, xdg-open, open          ─► your browser, or Quick Look
```

"There" is wherever the program is, and the pane's daemon works that out:

```
canvas ─► gctd ─┬─ a pane here
                ├─ a pane here, someone typed `ssh box` in it ─► box
                └─ a pane on a [host.*] ─► its gctd ─► the same question again
```

- **Paste.** Text pastes as text. An image (a screenshot, "Copy Image") is
  written to a private temp dir on the pane's machine, 0600, and its path is
  pasted, which is what Claude Code and friends want. Copied files go the
  same way to a remote pane; to a local one their paths are pasted as they
  are. 16 MiB a file; pastes are swept after a day.
- **Localhost links.** ⌘-click a `localhost`, `127.0.0.1`, `[::1]` or
  `0.0.0.0` http(s) URL in a remote pane and it opens through a tunnel to
  that machine: gctnet for a ticket host, `ssh -L` for an ssh one. The local
  port is the same number when it's free here, so OAuth, CORS and cookies
  hold; when it's taken you get another, and the pane says which. The tunnel
  closes with the pane, or when the pane leaves that ssh. From a shell:

  ```sh
  gctd tunnel enterprise 3000    # prints localhost:<port>, holds until ^C
  ```

- **Sign-ins.** A URL with a localhost `redirect_uri` gets its tunnel before
  the page opens, so the browser finds its way back to the program waiting.
- **Paths.** ⌘-click a path and it's resolved from the pane's cwd, on the
  pane's machine: `src/a.swift`, `./a.png`, `~/notes.md`, with a trailing
  `:12` or `:12:3` dropped. A local file opens in place. A remote one is
  fetched, a chunk at a time, to
  `~/Library/Caches/Grand Central Terminal/remote/<host>/…` and that copy
  opens: read-only, never executable, quarantined like a download. 4 GiB at
  most. Edits to it go nowhere.
- **Quick Look.** ⇧⌘-click, or ⌘Y with the pointer on the path; ⌘Y again puts
  it away. While a program has the mouse (vim, htop), ⇧⌘-click opens instead:
  there it's the only click that reaches a link.
- **Links programs open.** In a remote pane `$BROWSER` and `open`/`xdg-open`
  run `gctd browse`, which hands the link to the canvas you last typed at.
  It opens at once if you're looking at the pane, and asks first if you
  aren't, or if it's the second in two seconds. http(s) and files only; files
  are only previewed. With no canvas attached the box's own tool runs. If
  your shell's startup files reset `PATH`, `$BROWSER` still works; for the
  rest put `~/.config/gct/shims` first.
  A Mac reached with `ssh =` doesn't get these yet; `gctd browse` works there.

### Ports that forward themselves

```toml
[host.enterprise]
ticket = "gct1…"
forward = "auto"    # default "click"
```

As soon as a program in one of that host's panes listens on a port, it's on
this Mac too: type `localhost:3000` in the browser, no click. It closes when
the program does. Only processes the pane started count, not the rest of the
box, and only while a canvas is open. An attached session picks the setting up
the next time you attach it.

### In a typed ssh

An `ssh box` you typed works too: links, paths and ⌘V go to `box`. GCT logs in
a second time, so it needs a key or an agent; a `ControlPath` in your ssh
config is reused, password logins included. Nothing needs installing there.

- Relative paths need the far shell to report its cwd (OSC 7; fish does, bash
  and zsh need a line in their rc). Without it they start at `~`.
- `xdg-open` and `forward = "auto"` need a gctd on the box, so not here.
- Only the first ssh counts: from `ssh a`, then `ssh b`, you get `a`.

Only the daemon that owns the pty serves files and ports, and only to links it
already admitted. Remote machines need this version of `gctd` too; with an older
one ⌘-click still works, the rest doesn't.

## From a browser

```sh
gctd --web=7443                                  # self-signed
gctd --web=7443 --web-cert=a.pem --web-key=b.pem # your own (Let's Encrypt, …)
```

The daemon the app starts takes no flags, so for it put the port in
`config.toml` (read at launch; flags and `GCT_WEB*` win):

```toml
[web]
port = 7443
# cert = "/path/fullchain.pem"
# key = "/path/privkey.pem"
```

`https://<machine>:7443` is the session's canvas: panes where the Mac put
them, groups, HUDs in their corners. Drag or wheel to pan,
pinch or ctrl-wheel to zoom, tap a pane to type in it, drag a titlebar to
move it, double-tap it to rename. ⤢ fits everything, ◎ frames the focused
pane. Log in with the token; a daemon without one keeps the door shut, and
`gctd token rotate` logs every browser out. On a phone, Add to Home Screen
makes it an app, with a key bar for esc, tab, ctrl and arrows.

- TLS 1.3 with X25519MLKEM768 only, same as everything else. Current
  Chrome, Firefox and Safari (iOS/macOS 26) speak it; older ones fail the
  handshake rather than fall back.
- The self-signed cert lives in `net/web.der`. The daemon logs its SHA-256;
  check it against the browser's warning once. iOS wants it trusted
  (Settings ▸ General ▸ About ▸ Certificate Trust) before it installs the app.
- Panes keep the grid the canvas gave them; the text scales instead, so a
  browser never resizes your ptys. ◎ stops at 1:1 text. Panes attach as
  they scroll into view.
- Wrong tokens wait their turn: one guess a second, from everyone combined.

## Rules

- Remote panes are PTYs on the remote; scrollback, resize, groups and
  persistence work. Your daemon keeps its own copy of the scrollback.
- `⌘T` and directional splits follow the focused pane's host.
- A host that drops greys its panes (`○`) and keeps them in the layout. Your
  daemon redials with backoff (2s up to 60s); a greyed row under "New remote
  pane" has a retry button. When it's back, panes reattach; if the remote
  restarted, they come back as fresh shells in the same spot.
- Guests belong to the daemon that made them. If you lose the pane for one
  (crash, closed while the host was down) the host reaps it at the next
  reconnect; one whose owner never returns goes after 7 days. `gctd list` on
  the host shows them as `guest-of=`; `gctd close <id>` kills one.
- Attaching to a host's session needs only the canvas to reach it, but "New
  remote pane" needs *your daemon* to. Both read the same `[host.*]`.
- On macOS the daemon runs inside its own background app, `GCT Daemon.app` (in
  the canvas bundle, no Dock icon). macOS ties a process's LAN access to the app
  that started it, so a daemon started by the canvas lost its peer links the
  moment the canvas quit. As its own app it keeps them across canvas restarts.
  If macOS asks to let "GCT Daemon" find devices on your local network, allow it;
  peers stay down until you do. The daemon's log is `daemon.log` next to
  `state.json`.
- Agents in a remote pane talk to that machine's gctd: `gctd open` there lands
  in its own session, not yours.
- Switching sessions closes the old connection, so panes of a session you
  aren't looking at can't ping you.

## CLI against a remote

```sh
gctd --remote=enterprise list                 # a [host.<name>]; env: GCT_REMOTE
gctd --remote=gct1… --token=<token> list      # a ticket; env: GCT_TOKEN
gctd --remote="ssh user@host" list            # over ssh
gctd --port=7420                              # serve; env: GCT_PORT, GCT_RELAY, GCT_RELAY_HOST
```

Paths honor `$HOME` first; `GCT_HOME` overrides the base dir (Linux default
`~/.config/gct`).
