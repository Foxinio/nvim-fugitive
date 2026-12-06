---@mod nvim-fugitive.buffers.summary.actions.commands Ignore, patch, discard and rebase helpers.

local notify = require("nvim-fugitive.ui.notify")
local util = require("nvim-fugitive.buffers.summary.actions.util")
local state = util.state
local range = util.range
local has_head = util.has_head
local git = util.git
local open = require("nvim-fugitive.buffers.summary.actions.open")
local stage = require("nvim-fugitive.buffers.summary.actions.stage")

local M = {}

---Where an interactive rebase starts: the parent of the commit under the
---cursor, or nothing (git's default, the upstream branch).
---@return string[]
function M.rebase_base(buf)
  local c = open.cursor_commit(buf)
  return c and { c .. "^" } or {}
end

function M.rebase_retodo(buf, word)
  local group = vim.api.nvim_create_augroup("fugitive_rebase_retodo", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "FugitiveEditor",
    once = true,
    callback = function(ev)
      local b = ev.data and ev.data.buf
      if b and vim.api.nvim_buf_get_name(b):match("git%-rebase%-todo$") then
        local first = vim.api.nvim_buf_get_lines(b, 0, 1, false)[1] or ""
        local new = first:gsub("^pick", word, 1)
        vim.api.nvim_buf_set_lines(b, 0, 1, false, { new })
      end
    end,
  })
  git(buf, vim.list_extend({ "rebase", "--interactive" }, M.rebase_base(buf)))
end

-- ---------------------------------------------------------------------------
-- Ignore / exclude

local function exclude_path(repo, count)
  if count and count > 0 then
    return repo:abs(".gitignore")
  end
  return repo.common_dir .. "/info/exclude"
end

function M.ignore(buf, visual)
  local st = state(buf)
  local l1, l2 = range(visual)
  local paths, seen = {}, {}
  for _, it in ipairs(stage.selection(buf, l1, l2)) do
    -- a directory line (tree view) ignores the directory, not each file
    local p = it.info and it.info.kind == "dir" and it.info.dir
      or (it.type == "file" and it.entry.path)
    if p and not seen[p] then
      seen[p] = true
      table.insert(paths, p)
    end
  end
  local file = exclude_path(st.repo, vim.v.count)
  vim.fn.mkdir(vim.fn.fnamemodify(file, ":h"), "p")
  vim.cmd("split " .. vim.fn.fnameescape(file))
  if #paths > 0 then
    local lines = {}
    for _, p in ipairs(paths) do
      table.insert(lines, "/" .. p:gsub("([%[%]*?!#\\])", "\\%1"))
    end
    local last = vim.api.nvim_buf_line_count(0)
    if last == 1 and vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] == "" then
      vim.api.nvim_buf_set_lines(0, 0, 1, false, lines)
    else
      vim.api.nvim_buf_set_lines(0, last, last, false, lines)
    end
    vim.cmd("silent write")
    vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(0), 0 })
    require("nvim-fugitive").changed(st.repo)
  end
end

function M.open_exclude(buf)
  local st = state(buf)
  local file = exclude_path(st.repo, vim.v.count)
  vim.fn.mkdir(vim.fn.fnamemodify(file, ":h"), "p")
  vim.cmd("split " .. vim.fn.fnameescape(file))
end

-- ---------------------------------------------------------------------------
-- Patch (interactive) and discard

function M.patch(buf, visual)
  local st = state(buf)
  local l1, l2 = range(visual)
  local add, reset, intent = {}, {}, {}
  for _, it in ipairs(stage.selection(buf, l1, l2)) do
    local entries = it.type == "section" and it.entries or (it.entry and { it.entry }) or {}
    for _, e in ipairs(entries) do
      if it.section == "Staged" then
        table.insert(reset, e.path)
      elseif it.section == "Untracked" then
        table.insert(intent, e.path)
        table.insert(add, e.path)
      elseif it.section == "Unstaged" then
        table.insert(add, e.path)
      end
    end
  end
  if #intent > 0 then
    st.repo:sync(vim.list_extend({ "add", "--intent-to-add", "--" }, intent))
  end
  local term = require("nvim-fugitive.ui.terminal")
  local done = function()
    require("nvim-fugitive").changed(st.repo)
  end
  if #reset > 0 then
    term.run(st.repo, vim.list_extend({ "reset", "--patch", "--" }, reset), { on_exit = done })
  elseif #add > 0 then
    term.run(st.repo, vim.list_extend({ "add", "--patch", "--" }, add), { on_exit = done })
  else
    notify.warn("nothing to patch")
  end
end

function M.discard(buf, visual)
  local st = state(buf)
  -- vim-fugitive's 2X / 3X: take ours / theirs
  local resolve = ({ [2] = "ours", [3] = "theirs" })[vim.v.count]
  local l1, l2 = range(visual)
  local items = stage.selection(buf, l1, l2)
  require("nvim-fugitive.discard").discard(
    st.repo,
    items,
    { resolve = resolve, has_head = has_head(st), snap = st.snap }
  )
end

---Resolve the unmerged file under the cursor: "ours", "theirs" (as 2X/3X),
---"both" or "none" (every conflict block of the file).
function M.choose(buf, choice)
  local st = state(buf)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  require("nvim-fugitive.discard").discard(
    st.repo,
    stage.selection(buf, lnum, lnum),
    { resolve = choice, has_head = has_head(st), snap = st.snap }
  )
end

function M.restore_discard(buf)
  local st = state(buf)
  if vim.v.count > 0 then
    return require("nvim-fugitive.discard").pick(nil, st.repo)
  end
  require("nvim-fugitive.discard").restore_latest(st.repo)
end

---gq: close the summary's window, or leave the summary when it is the
---tab's only window (quit when nothing else is open).
function M.close()
  local listed = vim.fn.getbufinfo({ buflisted = 1 })
  if #vim.api.nvim_list_wins() == 1 and #listed <= 1 then
    vim.cmd("quit")
  elseif #vim.api.nvim_tabpage_list_wins(0) > 1 then
    vim.api.nvim_win_close(0, false)
  else
    vim.cmd("bdelete")
  end
end

---.: a command line with the path, commit or stash under the cursor.
function M.cmdline(buf)
  local i = state(buf).info[vim.fn.line(".")]
  local word = ""
  if i and i.entry then
    word = vim.fn.fnameescape(i.entry.path)
  elseif i and i.commit then
    word = i.commit
  elseif i and i.ref then
    word = i.ref
  end
  util.cmdline(" " .. word, true)
end

---Open stash `ref` as a commit.
---@return boolean found
function M.view_stash(buf, ref)
  local url = require("nvim-fugitive.object").resolve(state(buf).repo, ref)
  if url then
    require("nvim-fugitive.buffers.reader").open(url, "edit")
  end
  return url ~= nil
end

---Open stash@{count} as a commit; say so when there is none.
function M.view_counted_stash(buf)
  local ref = "stash@{" .. vim.v.count .. "}"
  if not M.view_stash(buf, ref) then
    notify.error("no stash " .. ref)
  end
end

return M
