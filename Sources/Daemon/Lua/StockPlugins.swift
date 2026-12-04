// Plugins that ship inside gctd: `gctd plugin install stats` writes one into
// plugins/ like any other, pinned as "stock:stats" at this gctd's version.
// `update` rewrites it from whatever gctd is installed now.
//
//   stats   a HUD per machine: CPU per core, memory, GPU (`gctd stats`)
//   quota   a HUD with Claude Code's and Codex's plan windows (`gctd quota`)

import Foundation

enum StockPlugins {
    static let sourcePrefix = "stock:"

    static func files(_ name: String) -> [String: String]? {
        all[name]
    }

    static var names: [String] {
        all.keys.sorted()
    }

    private static let all: [String: [String: String]] = [
        "stats": ["init.lua": statsLua, "plugin.toml": manifest("a HUD per machine: CPU, memory, GPU")],
        "quota": ["init.lua": quotaLua, "plugin.toml": manifest("a HUD with Claude Code and Codex plan usage")],
    ]

    private static func manifest(_ description: String) -> String {
        "version = \"\(GCTVersion)\"\ndescription = \"\(description)\"\n"
    }

    // Shared by both: find our HUDs by name, replace them, stack them.
    private static let hudKit = """
    -- Saved panes come back as bare shells after a daemon restart, and a
    -- config edit restarts the plugin: either way, replace what we opened.
    local function close_named(prefix)
      local list = gct.pane.list{} or {}
      for _, p in ipairs(list.panes or {}) do
        if p.name and p.name:sub(1, #prefix) == prefix then
          gct.pane.close{ pane = p.id }
        end
      end
    end

    -- "a, b" or ["a", "b"]: config values arrive as text.
    local function words(s)
      local out = {}
      for w in tostring(s or ""):gmatch("[^,%s%[%]\\"']+") do
        table.insert(out, w)
      end
      return out
    end

    -- HUD i (from 0) at `corner`, `step` points further from it than i-1.
    local function open_hud(i, o)
      local ok, err = gct.pane.open{
        name = o.name, cmd = o.cmd, host = o.host, hud = o.corner,
        cells = o.cells, dx = 16, dy = 16 + i * o.step,
      }
      if not ok then
        print(o.name .. ": " .. tostring(err))
      end
    end
    """

    private static let statsLua = """
    -- stats: a HUD per machine with its CPU, memory and GPU (`gctd stats`).
    --
    --   [plugin.stats]
    --   hosts = "enterprise, serenity"   # peers to watch too; default: this one
    --   corner = "top-right"
    --   cells = "44,20"
    --   step = 390                       # points between stacked HUDs
    --   gctd = "gctd"                    # the binary, if PATH doesn't have it

    \(hudKit)

    local PREFIX = "stats "

    return {
      setup = function(opts)
        close_named(PREFIX)

        local machines = { false }
        for _, h in ipairs(words(opts.hosts)) do
          table.insert(machines, h)
        end
        for i, host in ipairs(machines) do
          open_hud(i - 1, {
            name = PREFIX .. (host or "here"), cmd = (opts.gctd or "gctd") .. " stats", host = host or nil,
            corner = opts.corner or "top-right", cells = opts.cells or "44,20",
            step = tonumber(opts.step) or 390,
          })
        end
      end,
    }
    """

    private static let quotaLua = """
    -- quota: a HUD with how much of Claude Code's and Codex's plan is used
    -- (`gctd quota`). Claude Code needs its statusLine pointed at
    -- `gctd agent statusline` first; see `gctd help quota`.
    --
    --   [plugin.quota]
    --   corner = "bottom-right"
    --   cells = "50,20"
    --   gctd = "gctd"                    # the binary, if PATH doesn't have it

    \(hudKit)

    local NAME = "agent quota"

    return {
      setup = function(opts)
        close_named(NAME)
        open_hud(0, {
          name = NAME, cmd = (opts.gctd or "gctd") .. " quota",
          corner = opts.corner or "bottom-right", cells = opts.cells or "50,20", step = 0,
        })
      end,
    }
    """
}
