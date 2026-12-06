---@mod nvim-fugitive.buffers.summary.actions.open Opening the item under the cursor, and diffs.

local object = require("nvim-fugitive.object")
local diff_mod = require("nvim-fugitive.git.diff")
local notify = require("nvim-fugitive.ui.notify")
local util = require("nvim-fugitive.buffers.summary.actions.util")
local summary = util.summary
local state = util.state

local M = {}

local function at_index(repo, path)
  return object.format(repo.git_dir, "0", path)
end

local function at_head(repo, path)
  local url = object.resolve(repo, "HEAD:" .. path)
  return url
end

---A line of an expanded stash or commit: its file at that line (a removed
---line: the parent's file).
local function rev_line_target(repo, i)
  local file = i.file --[[@as fugitive.FileDiff]]
  local at
  if i.kind ~= "diffmeta" then
    local hunk = file.hunks[i.hunk_index]
    local nums = i.kind == "diffline" and diff_mod.line_numbers(hunk)[i.line_index]
      or { new = hunk.new_start }
    at = nums.new or nums.old
    if nums.new == nil and nums.old then
      return {
        target = object.resolve(repo, i.ref .. "^:" .. (file.old_path or file.path)),
        lnum = at,
      }
    end
  end
  return { target = object.resolve(repo, i.ref .. ":" .. file.path), lnum = at }
end

---A file line: the side its section shows (a deletion: the side that has it).
local function file_target(repo, i)
  local e = i.entry --[[@as fugitive.StatusEntry]]
  if e.submodule then
    return { submodule = repo:abs(e.path) }
  end
  if i.section == "Staged" then
    if e.status == "D" then
      return { target = at_head(repo, e.path) }
    end
    return { target = at_index(repo, e.path) }
  end
  if i.section == "Unstaged" and e.status == "D" then
    return { target = at_index(repo, e.path) }
  end
  return { target = repo:abs(e.path) }
end

---A combined (merge) hunk: the work tree file; a removed line goes to the
---next line kept.
local function combined_target(repo, i, hunk)
  local at = hunk.new_start
  if i.kind == "diffline" then
    local nums = diff_mod.line_numbers(hunk)
    for k = i.line_index, #nums do
      if nums[k].new then
        at = nums[k].new
        break
      end
    end
  end
  return { target = repo:abs(i.entry.path), lnum = math.max(at, 1) }
end

---A hunk or diff line: the file at that line, on the side the line is on.
local function hunk_target(repo, i)
  local e = i.entry --[[@as fugitive.StatusEntry]]
  local file = i.file --[[@as fugitive.FileDiff]]
  local hunk = file.hunks[i.hunk_index]
  if hunk.submodule then
    return { target = repo:abs(e.path) }
  end
  if hunk.combined then
    return combined_target(repo, i, hunk)
  end
  local nums = i.kind == "diffline" and diff_mod.line_numbers(hunk)[i.line_index]
    or { new = hunk.new_start, old = hunk.old_start }
  local minus = i.kind == "diffline" and nums.new == nil
  if i.section == "Staged" then
    if minus then
      return { target = at_head(repo, file.old_path or e.path), lnum = nums.old }
    end
    return { target = at_index(repo, e.path), lnum = nums.new }
  end
  if minus then
    return { target = at_index(repo, file.old_path or e.path), lnum = nums.old }
  end
  return { target = repo:abs(e.path), lnum = nums.new }
end

---Target under the cursor: path/URL, line, and special handling.
---@return {target?: string, lnum?: integer, submodule?: string, err?: string}
function M.target(buf, lnum)
  local st = state(buf)
  local repo = st.repo
  local i = st.info[lnum]
  if not i then
    return {}
  end
  if i.ref and i.file then
    return rev_line_target(repo, i)
  end
  if i.kind == "file" or i.kind == "diffmeta" then
    return file_target(repo, i)
  end
  if i.kind == "hunk" or i.kind == "diffline" then
    return hunk_target(repo, i)
  end
  if i.kind == "commit" or i.kind == "rebase" then
    return { target = object.resolve(repo, i.commit) }
  end
  if i.kind == "stash" then
    return { target = object.resolve(repo, i.ref) }
  end
  if i.kind == "header" and i.key ~= "Help" and i.key ~= "Error" then
    local rev = i.key == "Head" and "HEAD" or i.value
    return {
      target = object.resolve(repo, rev --[[@as string]]),
    }
  end
  return {}
end

---Can opening from the summary replace what `win` shows? vim-fugitive's
---s:UsableWin.
---@param win integer
---@param buf integer summary buffer
---@return boolean
function M.usable(win, buf)
  if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_config(win).relative ~= "" then
    return false
  end
  local b = vim.api.nvim_win_get_buf(win)
  local bt = vim.bo[b].buftype
  return b ~= buf
    and vim.bo[b].filetype ~= "fugitive"
    and not vim.wo[win].previewwindow
    and not vim.wo[win].winfixwidth
    and not vim.wo[win].winfixbuf
    and vim.bo[b].filetype ~= "gitcommit"
    and vim.bo[b].filetype ~= "gitrebase"
    and bt ~= "nofile"
    and bt ~= "help"
    and bt ~= "quickfix"
    and bt ~= "terminal"
end

---Make current the window an open from the summary replaces, and end the
---diff it is in, so the new view replaces the whole diff. Returns nil when
---the user cancelled the choice.
---
---With `summary.target = "upstream"` it is vim-fugitive's s:BlurStatus: the
---previous window if usable, else the first usable one, else a new window
---below. Otherwise ui/window_select.lua asks among the usable windows (a
---fugitive diff counts as one), when there is more than one.
---@param buf integer summary buffer
---@return integer? win
function M.edit_window(buf)
  local how = (require("nvim-fugitive.config").get().summary or {}).target or "window-picker"
  local wins = {}
  if how == "upstream" then
    local order = { vim.fn.winnr("#") }
    for nr = 1, vim.fn.winnr("$") do
      table.insert(order, nr)
    end
    for _, nr in ipairs(order) do
      local w = vim.fn.win_getid(nr)
      if w ~= 0 and M.usable(w, buf) then
        wins = { w }
        break
      end
    end
  else
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if M.usable(w, buf) then
        table.insert(wins, w)
      end
    end
    wins = require("nvim-fugitive.buffers.diffsplit").one_per_group(wins)
  end
  local win
  if #wins == 0 then
    vim.cmd("belowright new")
    return vim.api.nvim_get_current_win()
  elseif #wins == 1 then
    win = wins[1]
  else
    win = require("nvim-fugitive.ui.window_select").select(wins, how)
    if not win or not vim.api.nvim_win_is_valid(win) then
      return nil
    end
  end
  require("nvim-fugitive.buffers.diffsplit").collapse(win)
  vim.api.nvim_set_current_win(win)
  return win
end

function M.open(buf, how)
  local t = M.target(buf, vim.fn.line("."))
  if t.submodule then
    local sub = require("nvim-fugitive.git.repo").find(t.submodule)
    if not sub or sub.worktree ~= t.submodule then
      notify.warn("submodule is not checked out: " .. t.submodule)
      return
    end
    local mods = ({ split = "", vsplit = "vertical", tab = "tab" })[how]
    if how == "float" then
      return summary().open(sub, { mods = "aboveleft" })
    end
    if how == "edit" then
      vim.cmd("edit " .. vim.fn.fnameescape(summary().bufname(sub)))
      return
    end
    return summary().open(sub, { mods = mods ~= "" and mods or "aboveleft" })
  end
  if not t.target then
    local d = state(buf).info[vim.fn.line(".")]
    if d and d.kind == "dir" then
      notify.warn(d.dir .. " is a directory: open one of its files (= folds it)")
      return
    end
    if how == "edit" then
      local i = state(buf).info[vim.fn.line(".")]
      if i and i.kind == "header" and i.key == "Help" then
        return summary().show_help("summary")
      end
      if i and i.kind == "discarded" then
        return require("nvim-fugitive.discard").restore_latest(state(buf).repo)
      end
    end
    notify.warn("nothing to open under the cursor")
    return
  end
  if how == "edit" or how == "left" or how == "above" then
    if not M.edit_window(buf) then
      return
    end
  elseif how == "split" then
    -- below the summary, whatever 'splitbelow' says
    how = "below"
  end
  require("nvim-fugitive.buffers.reader").open(t.target, how, t.lnum)
  if
    (how == "edit" or how == "left" or how == "above")
    and vim.wo.diff
    and not vim.w.fugitive_diff_group
  then
    -- the buffer brought 'diff' from a window of a diff it is in: this one
    -- is not part of that diff
    vim.cmd("diffoff")
  end
end

-- ---------------------------------------------------------------------------
-- Diffs

---After a diff opened from the summary: the line under the summary's cursor
---(M.target) in the window that shows its file, so diff mode lines the
---other windows up with it. Like upstream's +offset.
---@param t {target?: string, lnum?: integer}
local function goto_target_line(t)
  local want = t.lnum
  if not t.target or not want then
    return
  end
  local name = vim.fn.fnamemodify(t.target, ":p")
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local b = vim.api.nvim_win_get_buf(w)
    local bname = vim.api.nvim_buf_get_name(b)
    if bname == t.target or vim.fn.fnamemodify(bname, ":p") == name then
      local lnum = math.min(math.max(want, 1), vim.api.nvim_buf_line_count(b))
      pcall(vim.api.nvim_win_set_cursor, w, { lnum, 0 })
      vim.api.nvim_win_call(w, function()
        vim.cmd("normal! zv")
      end)
    end
  end
end

function M.diff(buf, layout)
  local t = M.target(buf, vim.fn.line("."))
  local result = M.diff_open(buf, layout)
  goto_target_line(t)
  return result
end

---Open the diff of the file under the cursor (M.diff, without the line).
function M.diff_open(buf, layout)
  local st = state(buf)
  local i = st.info[vim.fn.line(".")]
  if i and i.kind == "dir" then
    notify.warn(i.dir .. " is a directory: diff one of its files, or dp for all of them")
    return
  end
  if not i or not i.entry then
    notify.warn("no file under the cursor")
    return
  end
  local e = i.entry --[[@as fugitive.StatusEntry]]
  local ds = require("nvim-fugitive.buffers.diffsplit")
  local repo = st.repo
  if i.section == "Untracked" or e.submodule then
    notify.warn("nothing to diff for " .. e.path)
    return
  end
  -- in the window <CR> would use, replacing what it shows (a diff included)
  if not M.edit_window(buf) then
    return
  end
  if i.section == "Unmerged" then
    vim.cmd("edit " .. vim.fn.fnameescape(repo:abs(e.path)))
    return ds.split({ three_way = true, layout = layout })
  end
  if i.section == "Staged" then
    if e.status == "D" then
      local url = object.resolve(repo, "HEAD:" .. e.path)
      if url then
        require("nvim-fugitive.buffers.reader").open(url, "edit")
      end
      return
    end
    require("nvim-fugitive.buffers.reader").open(object.format(repo.git_dir, "0", e.path), "edit")
    return ds.split({ against = "HEAD", layout = layout })
  end
  if e.status == "D" then
    require("nvim-fugitive.buffers.reader").open(object.format(repo.git_dir, "0", e.path), "edit")
    return
  end
  vim.cmd("edit " .. vim.fn.fnameescape(repo:abs(e.path)))
  return ds.split({ layout = layout })
end

function M.diff_patch(buf)
  local st = state(buf)
  local i = st.info[vim.fn.line(".")]
  local args = { "diff" }
  if i and i.section == "Staged" then
    table.insert(args, "--cached")
  end
  if i and i.entry then
    vim.list_extend(args, { "--", i.entry.path })
  elseif i and i.kind == "dir" then
    vim.list_extend(args, { "--", i.dir })
  end
  require("nvim-fugitive.cmd.git").run(args, { repo = st.repo })
end

-- ---------------------------------------------------------------------------
-- Commands on the cursor commit

---`-- <path>` of the submodule under the cursor, or {} when not on one.
---@param buf integer
---@return string[]
function M.cursor_submodule(buf)
  local i = require("nvim-fugitive.buffers.summary.items").at(state(buf), vim.fn.line("."))
  if i and i.kind == "submodule" and i.path then
    return { "--", i.path }
  end
  if i and i.entry and i.entry.submodule then
    return { "--", i.entry.path }
  end
  return {}
end

---The commit under the cursor, or nil.
---@return string?
function M.cursor_commit(buf)
  local i = require("nvim-fugitive.buffers.summary.items").at(state(buf), vim.fn.line("."))
  if i and (i.kind == "commit" or i.kind == "rebase") then
    return i.commit
  end
end

return M
