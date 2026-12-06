---@mod nvim-fugitive.buffers.reader.navigate Moving around object and pager buffers.
---
---What the cursor line points to (a tree entry, a header's object, a line
---of a diff), the actions of object and pager buffers, and upstream's `~`,
---`P`, `C` and `-`.

local object = require("nvim-fugitive.object")
local repo_mod = require("nvim-fugitive.git.repo")
local notify = require("nvim-fugitive.ui.notify")

local M = {}

local function reader()
  return require("nvim-fugitive.buffers.reader")
end

local function line_at(buf, l)
  return vim.api.nvim_buf_get_lines(buf, l - 1, l, false)[1] or ""
end

---The commit a line of a pager/commit buffer belongs to.
local function containing_commit(buf, lnum, repo)
  local obj = object.parse(vim.api.nvim_buf_get_name(buf))
  if obj and obj.commit:match("^%x+$") and #obj.commit >= 40 and obj.path == nil then
    return obj.commit
  end
  for l = lnum, 1, -1 do
    local sha = line_at(buf, l):match("^commit (%x+)")
    if sha then
      return repo:rev_parse(sha)
    end
  end
end

---A tree entry: at a stage, at a commit, or (a bare tree id) by its own id.
local function tree_target(repo, obj, line)
  local base = obj.path and (obj.path ~= "" and obj.path .. "/" or "") or ""
  local entry = line:gsub("/$", "")
  if obj.path == nil and not obj.commit:match("^[0-3]$") then
    local sha = repo:rev_parse(obj.commit .. ":" .. entry)
    return sha and object.format(repo.git_dir, sha) or nil
  end
  return object.format(repo.git_dir, obj.commit, base .. entry)
end

---The object a header line names: tree/parent/object, or a commit (a
---`commit` line, a log line, a graph line).
local function header_target(repo, line)
  local sha = line:match("^tree (%x+)$")
    or line:match("^parent (%x+)$")
    or line:match("^object (%x+)$")
  if sha then
    return object.format(repo.git_dir, sha)
  end
  sha = line:match("^commit (%x+)")
    or line:match("^(%x%x%x%x%x%x%x+) ")
    or line:match("^[|*\\/ ]+(%x%x%x%x%x%x%x+) ")
  local full = sha and repo:rev_parse(sha .. "^{commit}")
  return full and object.format(repo.git_dir, full) or nil
end

---Where a diff line sits: its file's new and old paths, and its hunk's line
---and starting numbers, read upwards to the `diff` line.
local function diff_location(buf, lnum)
  local loc = {}
  for l = lnum, 1, -1 do
    local text = line_at(buf, l)
    if not loc.hunk_line and text:match("^@@") then
      loc.hunk_line = l
      loc.old_start, loc.new_start = text:match("^@@ %-(%d+),?%d* %+(%d+)")
    end
    loc.path = loc.path or text:match("^%+%+%+ b/(.*)$")
    loc.old_path = loc.old_path or text:match("^%-%-%- a/(.*)$")
    if text:match("^diff ") then
      -- no ---/+++ lines (a mode change): the path from "diff --git a/x b/x"
      local rest = not (loc.path or loc.old_path) and text:match("^diff %-%-git (.*)$")
      if rest and #rest % 2 == 1 then
        loc.path = rest:sub((#rest + 1) / 2 + 3)
      end
      break
    end
  end
  return loc
end

---The line in the file that a diff line is, counting the hunk's lines
---except those of the other side (`skip`: "+" for old, "-" for new).
local function file_line(buf, lnum, loc, start, skip)
  local n = tonumber(start)
  for l = loc.hunk_line + 1, lnum - 1 do
    if line_at(buf, l):sub(1, 1) ~= skip then
      n = n + 1
    end
  end
  return n
end

---The file and line a diff line points to: the old side (at the parent) for
---"-" and "---" lines, else the new side.
local function diff_target(buf, repo, lnum, line, commit)
  local loc = diff_location(buf, lnum)
  if not loc.path and not loc.old_path then
    return object.format(repo.git_dir, commit)
  end
  if line:match("^%-%-%- ") or (line:sub(1, 1) == "-" and loc.hunk_line) then
    local parent = repo:rev_parse(commit .. "^")
    if not parent or not loc.old_path then
      return nil
    end
    local l = loc.hunk_line
      and lnum > loc.hunk_line
      and file_line(buf, lnum, loc, loc.old_start, "+")
    return object.format(repo.git_dir, parent, loc.old_path), l or nil
  end
  if not loc.path then
    return nil
  end
  local l = loc.hunk_line
    and lnum >= loc.hunk_line
    and file_line(buf, lnum, loc, loc.new_start, "-")
  return object.format(repo.git_dir, commit, loc.path), l or nil
end

---What the cursor line of a git-ish buffer points to.
---@param buf integer
---@param repo fugitive.Repo
---@return string? url, integer? lnum
function M.target_under_cursor(buf, repo)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local line = vim.api.nvim_get_current_line()
  local obj = object.parse(vim.api.nvim_buf_get_name(buf))
  if vim.b[buf].fugitive_type == "tree" and obj and lnum > 2 and line ~= "" then
    return tree_target(repo, obj, line)
  end
  local header = header_target(repo, line)
  if header then
    return header
  end
  local commit = containing_commit(buf, lnum, repo)
  if commit then
    return diff_target(buf, repo, lnum, line, commit)
  end
end

local function jump(pattern, dir, count)
  count = count or vim.v.count1
  local flags = dir > 0 and "W" or "bW"
  for _ = 1, count do
    if vim.fn.search(pattern, flags) == 0 then
      break
    end
  end
end

local item_pattern = [[\v^(diff |commit \x|\x{7,} |\@\@)]]

---The previous or next hunk: Vim's [c/]c in a diff window.
local function hunk(dir)
  if vim.wo.diff then
    return vim.cmd("normal! " .. vim.v.count1 .. (dir > 0 and "]c" or "[c"))
  end
  jump([[^@@]], dir)
end

---Close a float or one of several windows; else delete the buffer.
local function close()
  local win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_config(win).relative ~= "" or #vim.api.nvim_tabpage_list_wins(0) > 1 then
    pcall(vim.api.nvim_win_close, win, false)
  else
    pcall(vim.cmd.bdelete)
  end
end

---`.`: a command line with the object's name.
local function cmdline(buf)
  local obj = object.parse(vim.api.nvim_buf_get_name(buf))
  local word = obj and (obj.path and object.git_name(obj) or obj.commit) or ""
  local keys = ": " .. vim.fn.fnameescape(word) .. "<Home>"
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "n", false)
end

local function parent(buf)
  if vim.v.count == 0 then
    notify.warn("Use ~ (or provide a count)")
    return
  end
  M.navigate(buf, "parent", vim.v.count1)
end

---Actions of object/pager buffers.
---@param buf integer
---@param repo fugitive.Repo
function M.actions(buf, repo)
  local cfile = require("nvim-fugitive.maps").cfile_actions(buf)
  local function open(how)
    return function()
      local target, lnum = M.target_under_cursor(buf, repo)
      if not target then
        return notify.warn("nothing to open under the cursor")
      end
      reader().open(target, how, lnum)
    end
  end
  local function nav(how, counted)
    return function()
      M.navigate(buf, how, counted and vim.v.count1 or nil)
    end
  end
  return {
    cfile_edit = cfile.cfile_edit,
    cfile_split = cfile.cfile_split,
    cfile_tab = cfile.cfile_tab,
    open = open("edit"),
    open_split = open("split"),
    open_vsplit = open("vsplit"),
    open_tab = open("tab"),
    prev_item = function()
      jump(item_pattern, -1)
    end,
    next_item = function()
      jump(item_pattern, 1)
    end,
    prev_hunk = function()
      hunk(-1)
    end,
    next_hunk = function()
      hunk(1)
    end,
    diff_close = function()
      require("nvim-fugitive.buffers.diffsplit").close()
    end,
    close = close,
    help = function()
      require("nvim-fugitive.buffers.summary").show_help("object")
    end,
    ancestor = nav("ancestor", true),
    parent = function()
      parent(buf)
    end,
    containing_commit = nav("commit", false),
    navigate_up = nav("up", true),
    cmdline = function()
      cmdline(buf)
    end,
  }
end

---`-` from a blob or tree: its tree, `count` levels up; past the root tree,
---the commit (nil path).
local function up_path(path, count)
  for _ = 1, count do
    if path == nil then
      break
    elseif path == "" then
      path = nil
    else
      local dir = path:gsub("/$", ""):match("^(.*)/[^/]*$")
      path = dir and (dir .. "/") or ""
    end
  end
  return path
end

---Open the tree above `obj` with the cursor on the entry it came from.
local function open_tree(repo, obj, path)
  local child = obj.path and obj.path:gsub("/$", ""):match("([^/]+)$")
  reader().open(object.format(repo.git_dir, obj.commit, path), "edit")
  if child then
    vim.fn.search("^" .. vim.fn.escape(child, "\\.*$^~[]") .. "/\\=$", "wc")
  end
end

---Object-buffer navigation (upstream `~`, `P`, `C`, `-`).
---@param buf integer
---@param how "ancestor"|"parent"|"commit"|"up"
---@param count? integer
function M.navigate(buf, how, count)
  local obj = object.parse(vim.api.nvim_buf_get_name(buf))
  if not obj or not obj.commit:match("^%x+$") or #obj.commit < 40 then
    notify.warn("not a commit, tree or blob at a commit")
    return
  end
  local repo = repo_mod.new(obj.git_dir)
  local suffix = obj.path and (":" .. obj.path) or ""
  local spec = obj.commit
  if how == "ancestor" then
    spec = obj.commit .. "~" .. (count or 1) .. suffix
  elseif how == "parent" then
    spec = obj.commit .. "^" .. (count or 1) .. suffix
  elseif how == "up" then
    local path = up_path(obj.path, count or 1)
    if path ~= nil then
      return open_tree(repo, obj, path)
    end
  end
  local url, err = object.resolve(repo, spec)
  if not url then
    notify.error(err or ("no such object: " .. spec))
    return
  end
  reader().open(url, "edit")
end

return M
