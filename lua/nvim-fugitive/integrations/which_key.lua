---@mod nvim-fugitive.integrations.which_key which-key.nvim labels for fugitive's maps.
---
---Labels the keys that remain after the config (unbound ones are never set,
---custom ones are labelled too), names the summary's key groups and marks
---everything with git's icon (or a "git: " prefix without an icon plugin).
---Buffer types set to false are hidden from which-key instead. Does nothing
---without which-key.

local M = {}

---Buffer types and whether they are labelled (true) or hidden (false) by
---default. Any other buffer type (worktree: the user's own keys) is left
---alone.
M.defaults = { summary = true, object = true, blame = true, pager = true, conflict = true }

local ICON = { cat = "filetype", name = "git" }

---What to do with `buftype`'s keys: "label", "hide", or nil (nothing).
---@param buftype string
---@return "label"|"hide"|nil
function M.how(buftype)
  local opt = require("nvim-fugitive.config").get().integrations.which_key
  if opt == false or M.defaults[buftype] == nil then
    return nil
  end
  local on = M.defaults[buftype]
  if type(opt) == "table" and opt[buftype] ~= nil then
    on = opt[buftype]
  end
  return on and "label" or "hide"
end

---The which-key module, when installed and new enough (wk.add).
local function which_key()
  local ok, wk = pcall(require, "which-key")
  if ok and type(wk) == "table" and type(wk.add) == "function" then
    return wk
  end
end

---Whether which-key can draw git's icon (an icon plugin is installed).
local function has_icons()
  local ok, have = pcall(function()
    return require("which-key.icons").have()
  end)
  return ok and have == true
end

---The short label of `name` in `buftype` ("Custom" for a function).
---@param buftype string
---@param name string|function
---@return string
function M.label(buftype, name)
  if type(name) ~= "string" then
    return "Custom"
  end
  local labels = require("nvim-fugitive.integrations.which_key.labels")
  local label = (labels.by_type[buftype] or {})[name] or labels.common[name]
  if label then
    return label
  end
  local words = name:gsub("_", " ")
  return (words:gsub("^%l", string.upper))
end

---Groups of `buftype` that have a mapped key under them.
local function groups(buf, buftype, lhss)
  local spec = {}
  local names = require("nvim-fugitive.integrations.which_key.labels").groups[buftype] or {}
  for prefix, group in pairs(names) do
    for _, lhs in ipairs(lhss) do
      if #lhs > #prefix and lhs:sub(1, #prefix) == prefix then
        table.insert(spec, { prefix, group = group, icon = ICON, buffer = buf })
        break
      end
    end
  end
  return spec
end

---Remove `buf`'s entries from which-key: its queue (before setup) and its
---mapping list; only those of `lhss` when given. which-key has no API for
---it; both are guarded.
---@param buf integer
---@param specs table<table, true>
---@param lhss? table<string, true>
local function forget(buf, specs, lhss)
  local wk = package.loaded["which-key"]
  local queue = type(wk) == "table" and rawget(wk, "_queue")
  if type(queue) == "table" then
    for i = #queue, 1, -1 do
      if specs[queue[i].spec] then
        table.remove(queue, i)
      end
    end
  end
  local cfg = package.loaded["which-key.config"]
  local mappings = type(cfg) == "table" and rawget(cfg, "mappings")
  if type(mappings) == "table" then
    for i = #mappings, 1, -1 do
      local m = mappings[i]
      if type(m) == "table" and m.buffer == buf and (not lhss or lhss[m.lhs] or m.group) then
        table.remove(mappings, i)
      end
    end
  end
end

---which-key keeps what it is given for good: once the buffer is gone, drop
---its entries, so a buffer that reuses the number gets none of them.
local function forget_on_wipe(buf, spec)
  local specs = vim.b[buf].fugitive_which_key and M._specs[buf]
  if specs then
    specs[spec] = true
    return
  end
  vim.b[buf].fugitive_which_key = true
  M._specs[buf] = { [spec] = true }
  require("nvim-fugitive.compat").autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      pcall(forget, buf, M._specs[buf] or {})
      M._specs[buf] = nil
    end,
  })
end

---Specs given to which-key per buffer, to find them in its queue.
---@type table<integer, table<table, true>>
M._specs = {}

---One which-key entry per key.
local function entries_spec(buf, buftype, entries, how)
  local spec, lhss = {}, {}
  local prefix = has_icons() and "" or "git: "
  for _, e in ipairs(entries) do
    table.insert(lhss, e.lhs)
    local item = { e.lhs, mode = e.modes, buffer = buf, real = true }
    if how == "hide" then
      item.hidden = true
    else
      item.desc = prefix .. M.label(buftype, e.name)
      item.icon = ICON
    end
    table.insert(spec, item)
  end
  return spec, lhss
end

---Tell which-key about `buf`'s maps of `buftype`.
---@param buf integer
---@param buftype string
---@param entries {lhs: string, name: string|function, modes: string[]}[]
function M.add(buf, buftype, entries)
  local how = M.how(buftype)
  local wk = how and #entries > 0 and which_key()
  if not wk then
    return
  end
  local spec, lhss = entries_spec(buf, buftype, entries, how)
  if how == "label" then
    vim.list_extend(spec, groups(buf, buftype, lhss))
  end
  forget_on_wipe(buf, spec)
  wk.add(spec)
end

---Drop the entries of `buf`'s keys `lhss` (keys fugitive unmapped while the
---buffer lives on: a file's conflict maps once it is resolved).
---@param buf integer
---@param lhss string[]
function M.remove(buf, lhss)
  local specs = M._specs[buf]
  if not specs or #lhss == 0 then
    return
  end
  local keys = {}
  for _, lhs in ipairs(lhss) do
    keys[lhs] = true
  end
  local gone = {}
  for spec in pairs(specs) do
    local only = true
    for _, item in ipairs(spec) do
      if not item.group and not keys[item[1]] then
        only = false
      end
    end
    if only then
      gone[spec] = true
      specs[spec] = nil
    end
  end
  pcall(forget, buf, gone, keys)
end

return M
