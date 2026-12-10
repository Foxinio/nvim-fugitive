---@mod nvim-fugitive.buffers.reader Read-only fugitive:// buffers (F12, MVP).
---
---Blobs (`sha:path`, `:N:path`), trees and commits. Only what the diff,
---summary and navigation features need; `:Gedit` & co. are backlog.

local compat = require("nvim-fugitive.compat")
local object = require("nvim-fugitive.object")
local repo_mod = require("nvim-fugitive.git.repo")
local notify = require("nvim-fugitive.ui.notify")

local M = {}

local pending_lines

---Internal: the set_lines body, run under :lockmarks.
---@param buf integer
function M._apply_pending(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, pending_lines or {})
  pending_lines = nil
end

local function set_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.bo[buf].readonly = false
  -- :lockmarks like upstream's read: filling a fresh buffer must not shift
  -- marks or quickfix entries that already point into it (:Gclog, :Ggrep)
  pending_lines = lines
  vim.cmd(("lockmarks lua require('nvim-fugitive.buffers.reader')._apply_pending(%d)"):format(buf))
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true
  vim.bo[buf].modified = false
end

local function split(text)
  text = text:gsub("\n$", "")
  if text == "" then
    return {}
  end
  return vim.split(text, "\n", { plain = true })
end

---Content of a commit object as upstream shows it: raw header, message,
---then the diff against its parent(s).
---@param repo fugitive.Repo
---@param sha string
---@return string[]? lines, string? err
function M.commit_lines(repo, sha)
  local raw = repo:sync({ "cat-file", "commit", sha })
  if raw.code ~= 0 then
    return nil, require("nvim-fugitive.git.exec").error_text(raw)
  end
  local lines = split(raw.stdout)
  local d = repo:sync({
    "diff-tree",
    "--no-color",
    "--no-ext-diff",
    "--no-commit-id",
    "-p",
    "--cc",
    "--root",
    "-M",
    sha,
  })
  local dl = split(d.stdout)
  if #dl > 0 then
    table.insert(lines, "")
    vim.list_extend(lines, dl)
  end
  return lines
end

---@param repo fugitive.Repo
---@param treeish string
---@return string[]? lines, string? err
function M.tree_lines(repo, treeish, header)
  local res = repo:sync({ "ls-tree", "-z", treeish })
  if res.code ~= 0 then
    return nil, require("nvim-fugitive.git.exec").error_text(res)
  end
  local lines = { "tree " .. header, "" }
  for entry in res.stdout:gmatch("([^%z]+)") do
    local mode, kind, _, name = entry:match("^(%d+) (%S+) (%x+)\t(.*)$")
    if name then
      table.insert(lines, name .. ((kind == "tree" or mode == "040000") and "/" or ""))
    end
  end
  return lines
end

---An object named by a commit (or tree, tag, blob id) alone.
local function by_id(repo, obj)
  local kind = repo:chomp({ "cat-file", "-t", obj.commit })
  if kind == "commit" then
    local lines, err = M.commit_lines(repo, obj.commit)
    return { lines = lines, err = err, ftype = "commit", filetype = "git" }
  elseif kind == "tree" then
    local lines, err = M.tree_lines(repo, obj.commit, obj.commit)
    return { lines = lines, err = err, ftype = "tree", filetype = "git" }
  elseif kind == "tag" then
    local res = repo:sync({ "cat-file", "tag", obj.commit })
    return { lines = split(res.stdout), ftype = "tag", filetype = "git" }
  elseif kind == "blob" then
    local res = repo:sync({ "cat-file", "blob", obj.commit })
    return { lines = split(res.stdout), ftype = "blob" }
  end
  return { err = "not a valid object: " .. obj.commit }
end

---A path at a commit or stage: a tree, a blob or a submodule's commit.
local function by_path(repo, obj)
  local name = object.git_name(obj)
  local kind = repo:chomp({ "cat-file", "-t", name })
  if kind == "tree" then
    local lines, err = M.tree_lines(repo, name, name)
    return { lines = lines, err = err, ftype = "tree", filetype = "git" }
  elseif kind == "blob" then
    local res = repo:sync({ "cat-file", "blob", name })
    if res.code ~= 0 then
      return { err = require("nvim-fugitive.git.exec").error_text(res) }
    end
    local noeol = res.stdout ~= "" and res.stdout:sub(-1) ~= "\n"
    return { lines = split(res.stdout), ftype = "blob", noeol = noeol }
  elseif kind == "commit" then
    -- a submodule entry
    local line = "commit " .. repo:chomp({ "rev-parse", name })
    return { lines = { line }, ftype = "commit", filetype = "git" }
  end
  return { err = "path not found: " .. object.describe(obj) }
end

---What a fugitive URL holds: its lines, type and filetype, or an error.
---@return {lines?: string[], err?: string, ftype?: string, filetype?: string, noeol?: boolean}
local function load_content(repo, obj)
  if obj.commit:match("^[0-3]$") and (obj.path == nil or obj.path == "") then
    local ls = repo:sync({ "ls-files", "--stage" })
    return { lines = split(ls.stdout), ftype = "index", filetype = "git" }
  end
  return obj.path == nil and by_id(repo, obj) or by_path(repo, obj)
end

---Upstream's User event for each object type.
local type_events = {}
type_events.commit = "FugitiveCommit"
type_events.tree = "FugitiveTree"
type_events.blob = "FugitiveBlob"
type_events.tag = "FugitiveTag"

---Set up a buffer with its content: options (the index is writable), the
---filetype, the maps, then upstream's User events for extensions.
local function finish_buffer(buf, repo, obj, c)
  set_lines(buf, c.lines or {})
  vim.b[buf].fugitive_type = c.ftype
  if c.noeol then
    vim.bo[buf].eol = false
    vim.bo[buf].fixeol = false
  end
  local filetype = c.filetype
  if c.ftype == "blob" then
    if obj.commit == "0" then
      -- the index is writable: :w stages the buffer (BufWriteCmd)
      vim.bo[buf].buftype = "acwrite"
      vim.bo[buf].readonly = false
      vim.bo[buf].modifiable = true
    end
    filetype = obj.path and vim.filetype.match({ filename = obj.path, buf = buf }) or nil
  end
  M.setup_object(buf, repo)
  if filetype then
    -- a broken ftplugin (e.g. a missing treesitter parser) must not break
    -- reading the object
    local ok, ft_err = pcall(function()
      vim.bo[buf].filetype = filetype
    end)
    if not ok then
      notify.warn("filetype " .. filetype .. ": " .. tostring(ft_err))
    end
  end
  local api = require("nvim-fugitive.api")
  api.event("FugitiveObject", buf)
  if type_events[c.ftype] then
    api.event(type_events[c.ftype], buf)
  end
end

---BufReadCmd handler for fugitive://*
---@param buf integer
function M.read(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  local obj = object.parse(name)
  if not obj then
    notify.error("invalid fugitive URL: " .. name)
    return
  end
  local repo = repo_mod.new(obj.git_dir)
  vim.b[buf].git_dir = repo.git_dir
  if obj.commit == "" then
    return require("nvim-fugitive.buffers.summary").load(buf, repo)
  end
  vim.bo[buf].swapfile = false
  vim.bo[buf].buftype = "nowrite"
  vim.bo[buf].bufhidden = vim.bo[buf].bufhidden ~= "" and vim.bo[buf].bufhidden or "hide"
  local c = load_content(repo, obj)
  if c.err then
    set_lines(buf, {})
    vim.b[buf].fugitive_type = "missing"
    notify.error(c.err)
    return
  end
  finish_buffer(buf, repo, obj, c)
end

-- ---------------------------------------------------------------------------
-- Navigation in object and pager buffers

---Open a fugitive URL or path.
---@param target string
---@param how? "edit"|"split"|"below"|"vsplit"|"tab"|"pedit"|"float"
---@param lnum? integer
function M.open(target, how, lnum)
  if how == "float" then
    return M.open_float(target, lnum)
  end
  local cmds = {
    edit = "edit",
    split = "split",
    below = "belowright split",
    left = "aboveleft vsplit",
    above = "aboveleft split",
    vsplit = "vsplit",
    tab = "tabedit",
    pedit = "pedit",
  }
  local cmd = cmds[how or "edit"] or "edit"
  -- leave a float before opening a real window
  local win = vim.api.nvim_get_current_win()
  if how ~= "pedit" and vim.api.nvim_win_get_config(win).relative ~= "" then
    pcall(vim.api.nvim_win_close, win, false)
  end
  vim.cmd(cmd .. " " .. vim.fn.fnameescape(target))
  if lnum and how ~= "pedit" then
    pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, lnum), 0 })
    vim.cmd("normal! zv")
  end
end

---Open a file or fugitive object in the big float (`config.float`). It closes
---with `:q` or when another window is entered, like a preview.
---@param target string path or fugitive:// URL
---@param lnum? integer
---@return integer win
function M.open_float(target, lnum)
  local float = require("nvim-fugitive.ui.float")
  local obj = object.parse(target)
  local title = obj and object.git_name(obj) or vim.fn.fnamemodify(target, ":~:.")
  -- a float in a float: replace it
  local current = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_config(current).relative ~= "" then
    pcall(vim.api.nvim_win_close, current, false)
  end
  local scratch = vim.api.nvim_create_buf(false, true)
  vim.bo[scratch].bufhidden = "wipe"
  local win = vim.api.nvim_open_win(scratch, true, float.window_config(title))
  vim.cmd("edit " .. vim.fn.fnameescape(target))
  if lnum then
    pcall(vim.api.nvim_win_set_cursor, win, { math.max(1, lnum), 0 })
    vim.cmd("normal! zv")
  end
  vim.api.nvim_create_autocmd("WinLeave", {
    callback = function()
      if vim.api.nvim_get_current_win() ~= win then
        return
      end
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(win) then
          pcall(vim.api.nvim_win_close, win, false)
        end
      end)
      return true
    end,
  })
  return win
end

---Folding of diffs in commit/pager buffers (F26): one fold per file.
---@param lnum integer
---@return string
function M.foldexpr(lnum)
  local line = vim.fn.getline(lnum)
  if line:match("^diff ") then
    return ">1"
  end
  if line:match("^commit %x") then
    return "0"
  end
  return "="
end

local function setup_folds(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    vim.wo[win][0].foldmethod = "expr"
    vim.wo[win][0].foldexpr = "v:lua.require'nvim-fugitive.buffers.reader'.foldexpr(v:lnum)"
    vim.wo[win][0].foldlevel = 99
  end
  compat.autocmd("BufWinEnter", {
    buffer = buf,
    callback = function()
      vim.wo[0][0].foldmethod = "expr"
      vim.wo[0][0].foldexpr = "v:lua.require'nvim-fugitive.buffers.reader'.foldexpr(v:lnum)"
      vim.wo[0][0].foldlevel = 99
    end,
  })
end

---Bytes of a buffer as they would be written to a file.
---@param buf integer
---@return string
function M.buffer_bytes(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local text = table.concat(lines, "\n")
  if
    #lines > 0
    and (vim.bo[buf].eol or vim.bo[buf].fixeol)
    and not (#lines == 1 and lines[1] == "")
  then
    text = text .. "\n"
  end
  return text
end

---Write `content` as the stage-0 index entry of `rel` (resolving any
---conflict stages). Keeps the existing mode.
---@param repo fugitive.Repo
---@param rel string
---@param content string
---@return boolean ok, string? err
function M.write_index(repo, rel, content)
  local hash = repo:sync({ "hash-object", "-w", "--stdin", "--no-filters" }, { stdin = content })
  if hash.code ~= 0 then
    return false, require("nvim-fugitive.git.exec").error_text(hash)
  end
  local sha = vim.trim(hash.stdout)
  local mode = "100644"
  local ls = repo:sync({ "ls-files", "-s", "-z", "--", rel })
  for rec in ls.stdout:gmatch("([^%z]+)") do
    local m, _, stage = rec:match("^(%d+) (%x+) (%d)\t")
    if m and (stage == "0" or stage == "2") then
      mode = m
    end
  end
  if mode == "160000" or mode == "120000" and content:find("\n") then
    return false, "refusing to write " .. rel .. " (mode " .. mode .. ")"
  end
  local info = "0 "
    .. string.rep("0", 40)
    .. "\t"
    .. rel
    .. "\n"
    .. mode
    .. " "
    .. sha
    .. " 0\t"
    .. rel
    .. "\n"
  local res = repo:sync({ "update-index", "--index-info" }, { stdin = info })
  if res.code ~= 0 then
    return false, require("nvim-fugitive.git.exec").error_text(res)
  end
  return true
end

---BufWriteCmd for fugitive:// buffers: stage-0 blobs write to the index,
---everything else is read-only.
---@param buf integer
function M.write(buf)
  local obj = object.parse(vim.api.nvim_buf_get_name(buf))
  if not obj or obj.commit ~= "0" or not obj.path or obj.path == "" then
    notify.error("this fugitive:// buffer is read-only; only the index (//0/) is writable")
    return
  end
  local repo = repo_mod.new(obj.git_dir)
  local ok, err = M.write_index(repo, obj.path, M.buffer_bytes(buf))
  if not ok then
    notify.error(err or "could not write the index")
    return
  end
  vim.bo[buf].modified = false
  require("nvim-fugitive").changed(repo)
end

---Maps and folds for fugitive:// object buffers.
---@param buf integer
---@param repo fugitive.Repo
function M.setup_object(buf, repo)
  if vim.b[buf].fugitive_object_setup then
    return
  end
  vim.b[buf].fugitive_object_setup = true
  local ftype = vim.b[buf].fugitive_type
  local actions = require("nvim-fugitive.buffers.reader.navigate").actions(buf, repo)
  if ftype == "blob" and vim.bo[buf].modifiable then
    -- the editable index keeps every editing key
    actions = { diff_close = actions.diff_close, close = actions.close, help = actions.help }
  elseif ftype == "blob" then
    -- blob buffers keep the user's normal editing maps; navigation only.
    -- <CR>/o/gO/O/p open the commit that introduced the cursor line.
    local blame = require("nvim-fugitive.buffers.blame")
    local function line_commit(how)
      return function()
        blame.line_commit(how)
      end
    end
    actions = {
      open = line_commit("edit"),
      open_split = line_commit("split"),
      open_vsplit = line_commit("vsplit"),
      open_tab = line_commit("tab"),
      open_preview = line_commit("pedit"),
      diff_close = actions.diff_close,
      close = actions.close,
      help = actions.help,
      ancestor = actions.ancestor,
      parent = actions.parent,
      containing_commit = actions.containing_commit,
      navigate_up = actions.navigate_up,
      cmdline = actions.cmdline,
    }
  end
  require("nvim-fugitive.maps").apply(buf, "object", actions)
  if ftype == "commit" then
    setup_folds(buf)
  end
end

---Maps and folds for pager output buffers (`:Git log`, `:Git show`, …).
---@param buf integer
---@param repo fugitive.Repo
function M.setup_pager(buf, repo)
  local actions = require("nvim-fugitive.buffers.reader.navigate").actions(buf, repo)
  actions.close = nil -- the pager table owns q/<Esc>
  local cfg = require("nvim-fugitive.config").get().maps
  -- object maps, but never shadow the pager's own keys
  local pager_keys = {}
  for lhs in pairs(cfg.pager) do
    pager_keys[lhs] = true
  end
  local set = {}
  for lhs, name in pairs(cfg.object) do
    local fn = name and (type(name) == "function" and name or actions[name])
    if fn and not pager_keys[lhs] then
      compat.keymap(
        "n",
        lhs,
        fn,
        { buffer = buf, nowait = true, silent = true, desc = "fugitive: " .. tostring(name) }
      )
      table.insert(set, { lhs = lhs, name = name, modes = { "n" } })
    end
  end
  require("nvim-fugitive.integrations.which_key").add(buf, "object", set)
  setup_folds(buf)
end

return M
