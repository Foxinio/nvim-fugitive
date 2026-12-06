---@mod nvim-fugitive.buffers.summary.actions.dispatch Looking up and binding the summary's actions.
---
---Reads the declarations in registry.lua: finds an action by name, sends a
---per-section action to its section's entry (or warns where it works), and
---builds the functions maps.apply binds.

local notify = require("nvim-fugitive.ui.notify")
local registry = require("nvim-fugitive.buffers.summary.actions.registry")
local state = require("nvim-fugitive.buffers.summary.actions.util").state

local M = {}

local by_name = {}
for _, e in ipairs(registry.list) do
  by_name[e.name] = e
end

---@param name string
---@return fugitive.RegistryEntry?
function M.get(name)
  return by_name[name]
end

---The order sections are listed in, and how a warning names each.
M.order = {
  "Unmerged",
  "Untracked",
  "Unstaged",
  "Staged",
  "Uninitialized",
  "Rebasing",
  "Unpushed",
  "Unpulled",
  "Stash",
}
M.what = {
  Untracked = "Untracked files",
  Unstaged = "Unstaged files",
  Staged = "Staged files",
  Unmerged = "Unmerged files",
  Uninitialized = "submodules",
  Rebasing = "Rebasing commits",
  Unpushed = "Unpushed commits",
  Unpulled = "Unpulled commits",
  Stash = "stashes",
}

---The key bound to `name` (the shortest), or the name itself.
function M.key_of(name)
  local key
  for lhs, action in pairs(require("nvim-fugitive.config").get().maps.summary or {}) do
    if action == name and (not key or #lhs < #key) then
      key = lhs
    end
  end
  return key or name
end

---What a per-section action does: the entry for the cursor line's section,
---or else a warning naming where it works.
local function dispatch(entry)
  local function warn()
    local where = {}
    for _, s in ipairs(M.order) do
      if entry.on[s] then
        table.insert(where, M.what[s] or s)
      end
    end
    notify.warn(string.format("%s: works on %s", M.key_of(entry.name), table.concat(where, ", ")))
  end
  return function(ctx)
    local st = state(ctx.buf)
    local info =
      require("nvim-fugitive.buffers.summary.items").at(st, vim.api.nvim_win_get_cursor(0)[1])
    local e = info and entry.on[info.section]
    if not e then
      return warn()
    end
    e.run(vim.tbl_extend("force", ctx, { info = info, warn = warn }))
  end
end

---The summary's actions for maps.apply: name -> function, or { n, x } for
---the ones that also take a selection.
---@param buf integer
---@return table<string, fugitive.Action>
function M.actions_for(buf)
  local out = {}
  for _, e in ipairs(registry.list) do
    local fn = e.on and dispatch(e) or e.run
    if fn then
      local function call_in(v)
        return function()
          fn({ buf = buf, visual = v })
        end
      end
      out[e.name] = registry.takes_selection[fn] and { n = call_in(false), x = call_in(true) }
        or call_in(false)
    end
  end
  for name, fn in pairs(require("nvim-fugitive.maps").cfile_actions(buf)) do
    out[name] = fn
  end
  return out
end

return M
