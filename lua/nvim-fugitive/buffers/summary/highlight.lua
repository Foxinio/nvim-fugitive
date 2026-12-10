---@mod nvim-fugitive.buffers.summary.highlight The summary's colours, title and hints.
---
---Extmarks over the rendered lines: diff lines, directory markers, the
---status colours of file names, the title above the first line, the keys
---after each section's heading and submodule notes.

local M = {}

local ns = vim.api.nvim_create_namespace("fugitive_summary")
-- the title alone: the spinner redraws it without the other marks
local ns_title = vim.api.nvim_create_namespace("fugitive_summary_title")

---Colours of `status.color`, by status letter; each is a
---highlight group the user (or a colorscheme) can override.
M.status_groups = {
  M = "FugitiveStatusModified",
  A = "FugitiveStatusAdded",
  D = "FugitiveStatusDeleted",
  R = "FugitiveStatusRenamed",
  C = "FugitiveStatusRenamed",
  ["?"] = "FugitiveStatusUntracked",
  U = "FugitiveStatusUnmerged",
  T = "FugitiveStatusTypechange",
}

---Define the summary's highlight groups. The status colours come from the
---colorscheme (buffers/summary/colors.lua) and follow it; the others are
---links, with `default` so a colorscheme's or the user's own definition wins.
function M.define_highlights()
  require("nvim-fugitive.buffers.summary.colors").setup()
  vim.api.nvim_set_hl(0, "FugitiveDirectory", { link = "Directory", default = true })
  vim.api.nvim_set_hl(0, "FugitiveFoldMarker", { link = "Special", default = true })
  for i, link in ipairs(M.spinner_links) do
    vim.api.nvim_set_hl(0, "FugitiveSpinner" .. i, { link = link, default = true })
  end
end

---The colour group of a file line in the colour style.
---@param i fugitive.LineInfo
---@return string?
function M.status_group(i)
  if i.section == "Unmerged" then
    return "FugitiveStatusUnmerged"
  end
  return M.status_groups[i.entry.status]
end

---The key `maps.summary` binds to each action: the shortest, then the
---first in byte order.
local function keys_by_action()
  local key_of = {}
  for lhs, action in pairs(require("nvim-fugitive.config").get().maps.summary or {}) do
    if type(action) == "string" then
      local cur = key_of[action]
      if not cur or #lhs < #cur or (#lhs == #cur and lhs < cur) then
        key_of[action] = lhs
      end
    end
  end
  return key_of
end

---Each section's hints as { pos, text }, from every action's declaration.
local function hints_by_section(key_of)
  local by_section = {}
  local function add(section, pos, action, word, count)
    if key_of[action] then
      by_section[section] = by_section[section] or {}
      local text = string.format("(%s%s: %s)", count or "", key_of[action], word)
      table.insert(by_section[section], { pos = pos, text = text })
    end
  end
  local registry = require("nvim-fugitive.buffers.summary.actions.registry")
  for k, e in ipairs(registry.list) do
    for section, h in pairs(e.hint or {}) do
      add(section, h[2], e.name, h[1])
    end
    -- per-section actions follow the general ones, in declaration order
    for section, s in pairs(e.on or {}) do
      if s.hint ~= false then
        if key_of[e.name] then
          add(section, 100 + k, e.name, s.word)
        elseif s.fallback then
          add(section, 100 + k, s.fallback[1], s.word, s.fallback.count)
        end
      end
    end
  end
  return by_section
end

---The hint text of each section, "(s: stage) (X: discard) …", with the keys
---`maps.summary` binds to the actions (the shortest when several do);
---actions without a key are left out.
---@return table<string, string>
function M.hint_keys()
  local out = {}
  if not require("nvim-fugitive.config").get().summary.hints then
    return out
  end
  for section, parts in pairs(hints_by_section(keys_by_action())) do
    table.sort(parts, function(x, y)
      return x.pos < y.pos
    end)
    out[section] = table.concat(
      vim.tbl_map(function(p)
        return p.text
      end, parts),
      " "
    )
  end
  return out
end

---Scroll the summary's windows that show its first line so the title above
---it is visible: Neovim draws virtual lines above line 1 only with topfill.
---@param buf integer
function M.show_title(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    vim.api.nvim_win_call(win, function()
      local view = vim.fn.winsaveview()
      if view.topline == 1 and (view.topfill or 0) == 0 then
        view.topfill = 1
        vim.fn.winrestview(view)
      end
    end)
  end
end

---summary.animation = "complex": the frames of the circle by the title,
---each in its own colour (FugitiveSpinner1…4, links a colorscheme or the
---user can override).
M.spinner_frames = { "◐", "◓", "◑", "◒" }
M.spinner_links = { "DiagnosticInfo", "DiagnosticOk", "DiagnosticWarn", "DiagnosticHint" }
local SPIN_MS = 100

---@type table<integer, {frame: integer, timer: uv.uv_timer_t}>
M._spinning = {}

---The title, on a virtual line above the first (the cursor never lands on
---it, and it can't be selected), with the spinner's frame while it spins.
---@param buf integer
function M.title(buf)
  local chunks = { { "(nvim-fugitive)", "Comment" } }
  local spin = M._spinning[buf]
  if spin then
    table.insert(chunks, { " " })
    table.insert(chunks, { M.spinner_frames[spin.frame], "FugitiveSpinner" .. spin.frame })
  end
  pcall(vim.api.nvim_buf_set_extmark, buf, ns_title, 0, 0, {
    id = 1,
    virt_lines = { chunks },
    virt_lines_above = true,
  })
end

---Start (`on`) or stop the spinner of a summary buffer.
---@param buf integer
---@param on boolean
function M.spinner(buf, on)
  local spin = M._spinning[buf]
  if not on then
    if spin then
      M._spinning[buf] = nil
      spin.timer:stop()
      spin.timer:close()
      if vim.api.nvim_buf_is_valid(buf) then
        M.title(buf)
      end
    end
    return
  end
  if spin then
    return
  end
  M.define_highlights()
  spin = { frame = 1, timer = assert(vim.uv.new_timer()) }
  M._spinning[buf] = spin
  spin.timer:start(SPIN_MS, SPIN_MS, function()
    vim.schedule(function()
      if M._spinning[buf] ~= spin then
        return
      end
      if not vim.api.nvim_buf_is_valid(buf) then
        M.spinner(buf, false)
        return
      end
      spin.frame = spin.frame % #M.spinner_frames + 1
      M.title(buf)
    end)
  end)
  M.title(buf)
end

local function mark(buf, lnum, col, opts)
  pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, col, opts)
end

local function span(buf, lnum, col, end_col, group)
  mark(buf, lnum, col, { end_col = end_col, hl_group = group, priority = 150 })
end

local function text_of(buf, lnum)
  return vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
end

---The whole-line group of a diff line, hunk header or diff meta line.
local function line_group(buf, lnum, i)
  if i.kind == "diffline" then
    local c = text_of(buf, lnum):sub(1, 1)
    return c == "+" and "DiffAdded" or c == "-" and "DiffRemoved" or nil
  end
  return ({ hunk = "DiffLine", diffmeta = "DiffFile" })[i.kind]
end

---A file name in its status colour: from the name (or the line's start) to
---the name's end, or through the end of the line to the window's edge.
local function color_file(buf, lnum, i, color)
  local g = M.status_group(i)
  if not g then
    return
  end
  local col = color.from == "line" and 0 or i.name_col
  local opts = { hl_group = g, priority = 150 }
  if color.to == "name" then
    opts.end_col = i.name_end
  else
    opts.end_row, opts.end_col, opts.hl_eol = lnum, 0, true
  end
  mark(buf, lnum, col, opts)
end

local function color_dir(buf, lnum, i)
  span(buf, lnum, i.marker_col, i.name_col - 1, "FugitiveFoldMarker")
  span(buf, lnum, i.name_col, i.name_end, "FugitiveDirectory")
  if i.collapsed then
    span(buf, lnum, i.name_end, #text_of(buf, lnum), "Comment")
  end
end

local function eol_note(buf, lnum, text)
  mark(buf, lnum, 0, { virt_text = { { text, "Comment" } }, virt_text_pos = "eol" })
end

---Extmark highlights for sigils and diff lines (the syntax file covers the
---rest; extmarks are robust against text that looks like a header).
---@param buf integer
---@param info fugitive.LineInfo[]
function M.apply(buf, info)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  M.define_highlights()
  local color = require("nvim-fugitive.config").get().summary.status.color
  M.title(buf)
  M.show_title(buf)
  local keys = M.hint_keys()
  for lnum, i in ipairs(info) do
    local group = line_group(buf, lnum, i)
    if group then
      mark(buf, lnum, 0, { line_hl_group = group, priority = 100 })
    end
    if i.kind == "dir" then
      color_dir(buf, lnum, i)
    elseif i.kind == "file" and color.enabled and i.name_col then
      color_file(buf, lnum, i, color)
    end
    if i.kind == "section" and keys[i.section] then
      eol_note(buf, lnum, keys[i.section])
    end
    if i.note then
      eol_note(buf, lnum, "(" .. i.note .. ")")
    end
  end
end

return M
