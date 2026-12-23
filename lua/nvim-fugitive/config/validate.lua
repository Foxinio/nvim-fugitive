---@mod nvim-fugitive.config.validate Checking user options before they merge.
---
---One function per group of options; each raises an error naming the option
---and what it must be.

local M = {}

---Is `key` a "sub" or "sub word" key (of `routes` or `args`)? `flag_word`
---allows a flag as the word ("reset --hard").
local function sub_key(key, flag_word)
  if type(key) ~= "string" then
    return false
  end
  local word = key:match("^%S+%s+(%S+)$")
  if not word then
    return key:match("^%S+$") ~= nil
  end
  return flag_word or word:sub(1, 1) ~= "-"
end

local function one_of(name, value, allowed)
  if value ~= nil and not vim.tbl_contains(allowed, value) then
    error(
      string.format(
        'fugitive: %s must be "%s", not %s',
        name,
        table.concat(allowed, '" or "'),
        vim.inspect(value)
      )
    )
  end
end

---Every group, when given, is a table.
local function groups(opts)
  vim.validate("opts", opts, "table")
  for _, key in ipairs({
    "maps",
    "routes",
    "notify",
    "output",
    "log",
    "float",
    "editor",
    "discard",
    "watch",
    "long_running",
    "browse",
    "integrations",
    "summary",
    "args",
  }) do
    vim.validate("opts." .. key, opts[key], "table", true)
  end
end

local function routes(opts)
  local r = require("nvim-fugitive.cmd.routes")
  for key, target in pairs(opts.routes or {}) do
    if not sub_key(key, true) then
      error(
        string.format('fugitive: invalid routes key %q (use "sub" or "sub word")', tostring(key))
      )
    end
    if type(target) ~= "string" or not r.targets[r.normalize(target)] then
      error(string.format("fugitive: invalid output target %q for %q", tostring(target), key))
    end
  end
end

local function maps(opts)
  local config = require("nvim-fugitive.config")
  local preset = opts.maps and opts.maps.preset
  if preset ~= nil and not config.presets[preset] then
    error(
      string.format(
        'fugitive: maps.preset must be "default" or "upstream", not %s',
        vim.inspect(preset)
      )
    )
  end
  for buftype, tbl in pairs(opts.maps or {}) do
    if buftype ~= "preset" and not config.defaults.maps[buftype] then
      error(string.format("fugitive: unknown map table %q", buftype))
    end
    for lhs, action in pairs(buftype ~= "preset" and tbl or {}) do
      if action ~= false and type(action) ~= "string" and type(action) ~= "function" then
        error(
          string.format(
            "fugitive: maps.%s[%q] must be an action name, a function or false",
            buftype,
            lhs
          )
        )
      end
    end
  end
end

local function args(opts)
  for key, list in pairs(opts.args or {}) do
    -- arguments go right after the last word, which a flag cannot be
    if not sub_key(key, false) then
      error(string.format('fugitive: invalid args key %q (use "sub" or "sub word")', tostring(key)))
    end
    local ok = type(list) == "table" and vim.islist(list)
    for _, a in ipairs(ok and list or {}) do
      ok = ok and type(a) == "string"
    end
    if not ok then
      error(string.format("fugitive: args[%q] must be a list of strings", key))
    end
  end
end

local function status(value)
  if type(value) == "string" then
    error(
      "fugitive: summary.status is now a table: { letters = true } or"
        .. " { color = { ... } } (:h fugitive-summary-tree)"
    )
  end
  if value == nil then
    return
  end
  vim.validate("opts.summary.status", value, "table")
  vim.validate("opts.summary.status.letters", value.letters, "boolean", true)
  local color = value.color
  if color ~= nil then
    vim.validate("opts.summary.status.color", color, "table")
    vim.validate("opts.summary.status.color.enabled", color.enabled, "boolean", true)
    one_of("summary.status.color.from", color.from, { "name", "line" })
    one_of("summary.status.color.to", color.to, { "name", "line" })
  end
end

local function summary(opts)
  local s = opts.summary or {}
  vim.validate("opts.summary.tree", s.tree, "boolean", true)
  vim.validate("opts.summary.compact", s.compact, "boolean", true)
  one_of("summary.paths", s.paths, { "name", "full" })
  if s.size ~= nil and s.size ~= false and (type(s.size) ~= "number" or s.size <= 0) then
    error(
      "fugitive: summary.size must be a number above 0 (a fraction below 1) or false, not "
        .. vim.inspect(s.size),
      0
    )
  end
  status(s.status)
  vim.validate("opts.summary.hints", s.hints, "boolean", true)
  one_of("summary.target", s.target, { "window-picker", "builtin", "upstream" })
  one_of("summary.animation", s.animation, { "simple", "none", "complex" })
  vim.validate("opts.summary.block_input", s.block_input, "boolean", true)
end

---output, log, watch and notify: numbers and levels.
local function limits(opts)
  for _, key in ipairs({ "ring_size", "errors" }) do
    local n = opts.output and opts.output[key]
    if n ~= nil and (type(n) ~= "number" or n < 0 or n % 1 ~= 0) then
      error(string.format("fugitive: output.%s must be a whole number >= 0", key))
    end
  end
  local log = opts.log or {}
  if log.size ~= nil and (type(log.size) ~= "number" or log.size < 1) then
    error("fugitive: log.size must be a number >= 1")
  end
  one_of("log.level", log.level, { "user", "all" })
  local recheck = opts.watch and opts.watch.recheck
  if recheck ~= nil and (type(recheck) ~= "number" or recheck < 0) then
    error(
      "fugitive: watch.recheck must be a number of ms (0 turns it off), not "
        .. vim.inspect(recheck)
    )
  end
  local quiet = opts.watch and opts.watch.settle_quiet
  if quiet ~= nil and (type(quiet) ~= "number" or quiet < 1) then
    error("fugitive: watch.settle_quiet must be a number of ms >= 1, not " .. vim.inspect(quiet))
  end
  vim.validate("opts.notify.max_lines", opts.notify and opts.notify.max_lines, "number", true)
end

local function which_key(opts)
  local wk = opts.integrations and opts.integrations.which_key
  if wk == nil or type(wk) == "boolean" then
    return
  end
  if type(wk) ~= "table" then
    error("fugitive: integrations.which_key must be a boolean or a table, not " .. vim.inspect(wk))
  end
  local types = require("nvim-fugitive.integrations.which_key").defaults
  for key, on in pairs(wk) do
    if types[key] == nil or type(on) ~= "boolean" then
      error(
        string.format(
          "fugitive: integrations.which_key.%s: expected one of summary, object, blame, pager, conflict set to a boolean",
          tostring(key)
        )
      )
    end
  end
end

local function gitsigns(opts)
  local gs = opts.integrations and opts.integrations.gitsigns
  if gs == nil or type(gs) == "boolean" then
    return
  end
  if type(gs) ~= "table" then
    error("fugitive: integrations.gitsigns must be a boolean or a table, not " .. vim.inspect(gs))
  end
  for key in pairs(gs) do
    if key ~= "delegate" then
      error("fugitive: integrations.gitsigns." .. tostring(key) .. ": unknown option (delegate)")
    end
  end
  local ok = require("nvim-fugitive.integrations.gitsigns").delegatable
  if gs.delegate ~= nil then
    if not vim.islist(gs.delegate) then
      error(
        "fugitive: integrations.gitsigns.delegate must be a list, not " .. vim.inspect(gs.delegate)
      )
    end
    for _, sub in ipairs(gs.delegate) do
      if not ok[sub] then
        error(
          "fugitive: integrations.gitsigns.delegate: "
            .. vim.inspect(sub)
            .. " can't be delegated (diff, blame)"
        )
      end
    end
  end
end

---Raise an error for the first invalid option in `opts`.
---@param opts table
function M.check(opts)
  groups(opts)
  routes(opts)
  maps(opts)
  args(opts)
  summary(opts)
  limits(opts)
  which_key(opts)
  gitsigns(opts)
end

return M
