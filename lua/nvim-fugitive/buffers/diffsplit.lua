---@mod nvim-fugitive.buffers.diffsplit :Gdiffsplit family (F15, MVP read-only).
---
---The other side of the diff is a read-only fugitive:// buffer (editing the
---index side is backlog). During a merge conflict `:Gdiffsplit!` opens the
---upstream 3-way layout: ours (//2) | working | theirs (//3), with `dp` in
---the side windows and `d2o`/`d3o` in the working copy.

local compat = require("nvim-fugitive.compat")
local object = require("nvim-fugitive.object")
local notify = require("nvim-fugitive.ui.notify")

local M = {}

---Where the current buffer lives: work tree path or fugitive object.
---@param buf integer
---@return fugitive.Repo?, string? rel, fugitive.Object? obj
local function locate(buf)
  local repo = require("nvim-fugitive.git.repo").for_buf(buf)
  if not repo then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(buf)
  local obj = object.parse(name)
  if obj then
    return repo, obj.path, obj
  end
  if name == "" then
    return repo, nil
  end
  return repo, repo:rel(name)
end

---Is `rel` unmerged (has stage 2/3 entries)?
---@param repo fugitive.Repo
---@param rel string
function M.is_conflicted(repo, rel)
  local res = repo:sync({ "ls-files", "--unmerged", "-z", "--", rel })
  return res.code == 0 and res.stdout ~= ""
end

local function modifier(count, layout, mods)
  if mods and mods:match("vertical") then
    return "vertical"
  end
  if layout == "vertical" then
    return "vertical"
  elseif layout == "horizontal" then
    return ""
  end
  local diffopt = vim.o.diffopt
  if diffopt:match("horizontal") and not diffopt:match("vertical") then
    return ""
  elseif diffopt:match("vertical") then
    return "vertical"
  end
  local fdc = tonumber(diffopt:match("foldcolumn:(%d+)")) or 2
  local tw = vim.bo.textwidth > 0 and vim.bo.textwidth or 80
  if vim.api.nvim_win_get_width(0) <= count * (tw + fdc) then
    return ""
  end
  return "vertical"
end

local function diffthis(win)
  vim.api.nvim_win_call(win, function()
    if not vim.wo.diff then
      vim.w.fugitive_diff_restore = true
      vim.cmd("diffthis")
    end
  end)
end

local function map(buf, lhs, rhs)
  compat.keymap(
    "n",
    lhs,
    rhs,
    { buffer = buf, silent = true, nowait = true, desc = "fugitive diff" }
  )
end

---Open `url` in a split next to the current window, diff both.
---@return integer win
local function open_side(url, mods)
  vim.cmd(mods .. " split " .. vim.fn.fnameescape(url))
  local win = vim.api.nvim_get_current_win()
  -- the buffer it was opened for: a window reused since is not a side
  vim.w.fugitive_diff_side = vim.api.nvim_get_current_buf()
  return win
end

---The windows of a diff close together: closing any one of them closes the
---others (`dq` unlinks them first). `file_win` goes last, so it is the one
---kept when the tab has no other window. A window that shows another buffer
---by then has left the diff: it neither closes the others nor closes with them.
---@param sides integer[]
---@param file_win integer
local function link_windows(sides, file_win)
  local wins = vim.list_extend({}, sides)
  table.insert(wins, file_win)
  local bufs = {}
  for _, win in ipairs(wins) do
    bufs[win] = vim.api.nvim_win_get_buf(win)
  end
  local function in_diff(win)
    return vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufs[win]
  end
  local function close_all()
    for _, win in ipairs(wins) do
      if
        in_diff(win)
        and #vim.api.nvim_tabpage_list_wins(vim.api.nvim_win_get_tabpage(win)) > 1
      then
        pcall(vim.api.nvim_win_close, win, false)
      end
    end
  end
  local name = "fugitive_diff_link_" .. file_win
  local group = vim.api.nvim_create_augroup(name, { clear = true })
  for _, win in ipairs(wins) do
    vim.w[win].fugitive_diff_link = name
    vim.api.nvim_create_autocmd("WinClosed", {
      group = group,
      pattern = tostring(win),
      callback = function()
        if in_diff(win) then
          pcall(vim.api.nvim_del_augroup_by_id, group)
          vim.schedule(close_all)
        end
      end,
    })
  end
end

local next_group = 0

---Mark the windows of one diff, so choosing a window to replace counts them
---as one (M.groups, M.collapse).
---@param wins integer[]
local function tag_group(wins)
  next_group = next_group + 1
  for _, w in ipairs(wins) do
    vim.w[w].fugitive_diff_group = next_group
  end
end

---Ours (stage 2) and theirs (stage 3) beside the work tree file, with
---dp/d2o/d3o between them.
local function split_conflict(repo, rel, buf, cur_win, opts, mods_extra)
  local dir = modifier(3, opts.layout, opts.mods)
  local ours = object.format(repo.git_dir, "2", rel)
  local theirs = object.format(repo.git_dir, "3", rel)
  local ow = open_side(ours, vim.trim(mods_extra .. " " .. dir .. " leftabove"))
  local obuf = vim.api.nvim_get_current_buf()
  map(obuf, "dp", "<Cmd>diffput " .. buf .. "<Bar>diffupdate<CR>")
  diffthis(ow)
  vim.api.nvim_set_current_win(cur_win)
  local tw = open_side(theirs, vim.trim(mods_extra .. " " .. dir .. " rightbelow"))
  local tbuf = vim.api.nvim_get_current_buf()
  map(tbuf, "dp", "<Cmd>diffput " .. buf .. "<Bar>diffupdate<CR>")
  diffthis(tw)
  vim.api.nvim_set_current_win(cur_win)
  map(buf, "d2o", "<Cmd>diffget " .. obuf .. "<Bar>diffupdate<CR>")
  map(buf, "d3o", "<Cmd>diffget " .. tbuf .. "<Bar>diffupdate<CR>")
  diffthis(cur_win)
  vim.b[buf].fugitive_diff_3way = true
  link_windows({ ow, tw }, cur_win)
  tag_group({ ow, cur_win, tw })
  vim.cmd("wincmd =")
end

---What a two-way diff compares the buffer with: `against` (a commit means
---the file at it), the work tree for an object, the merge base for a
---conflict, else the index. Nil after reporting a bad `against`.
local function two_way_target(repo, rel, obj, against)
  if against and against ~= "" then
    local spec = against --[[@as string]]
    local r = object.parse_rev(spec)
    if r and r.kind == "commit" then
      spec = spec .. ":" .. rel --[[@as string]]
    end
    local target, err = object.resolve(repo, spec)
    if not target then
      notify.error(err or ("invalid object: " .. spec))
    end
    return target
  elseif obj then
    -- index, stage or commit blob: against the work tree
    return repo:abs(rel)
  elseif M.is_conflicted(repo, rel) then
    notify.warn("Use :Gdiffsplit! for 3 way diff")
    return object.format(repo.git_dir, "1", rel)
  end
  return object.format(repo.git_dir, "0", rel)
end

---@class fugitive.DiffOpts
---@field against? string object spec (commit or rev:path, :N:path)
---@field three_way? boolean
---@field keep_focus? boolean
---@field layout? "auto"|"vertical"|"horizontal"
---@field mods? string

---Diff the current buffer.
---@param opts fugitive.DiffOpts
function M.split(opts)
  opts = opts or {}
  local buf = vim.api.nvim_get_current_buf()
  local cur_win = vim.api.nvim_get_current_win()
  local repo, rel, obj = locate(buf)
  if not repo or not rel or rel == "" then
    notify.error("not a file in a git repository")
    return
  end
  -- a new diff replaces the one already open
  M.close_others(cur_win)
  local mods_extra = (opts.mods or ""):gsub("vertical", ""):gsub("horizontal", "")

  if
    opts.three_way
    or (opts.keep_focus and not opts.against and not obj and M.is_conflicted(repo, rel))
  then
    if M.is_conflicted(repo, rel) then
      return split_conflict(repo, rel, buf, cur_win, opts, mods_extra)
    end
    notify.warn(rel .. " has no conflicts; diffing against the index")
  end

  local target = two_way_target(repo, rel, obj, opts.against)
  if not target then
    return
  end
  local dir = modifier(2, opts.layout, opts.mods)
  -- the work tree version is always placed to the right or bottom
  local target_is_worktree = not target:match("^fugitive://")
  local side = target_is_worktree and "rightbelow" or "leftabove"
  local win = open_side(target, vim.trim(mods_extra .. " " .. dir .. " " .. side))
  diffthis(win)
  if not target_is_worktree then
    vim.bo.bufhidden = "wipe"
  end
  diffthis(cur_win)
  if target_is_worktree then
    link_windows({ cur_win }, win)
  else
    link_windows({ win }, cur_win)
  end
  tag_group({ win, cur_win })
  -- like upstream: focus the new window unless ! (keep focus) was given
  vim.api.nvim_set_current_win(opts.keep_focus and cur_win or win)
end

---Is `win` still a side window of a diff (not reused for another buffer)?
---@param win integer
local function is_side(win)
  local side = vim.w[win].fugitive_diff_side
  return side ~= nil and side == vim.api.nvim_win_get_buf(win)
end

---Unlink the diffs of the current tab, so closing some of their
---windows does not close the others with them.
local function unlink_diffs()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local group = vim.w[win].fugitive_diff_link
    if group then
      pcall(vim.api.nvim_del_augroup_by_name, group)
      vim.w[win].fugitive_diff_link = nil
    end
  end
end

---End every fugitive diff of the current tab but in `keep`: at most one
---diff (two- or three-way) is open at once. Closes the side windows and the
---diffoff what our diffthis set.
---@param keep integer window the new diff goes in
function M.close_others(keep)
  unlink_diffs()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if win ~= keep and vim.api.nvim_win_is_valid(win) and is_side(win) then
      pcall(vim.api.nvim_win_close, win, false)
    end
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.wo[win].diff and vim.w[win].fugitive_diff_restore then
      vim.api.nvim_win_call(win, function()
        vim.cmd("diffoff")
        vim.w.fugitive_diff_restore = nil
      end)
    end
  end
end

---Close the diff: wipe the fugitive side windows, diffoff the rest (dq).
function M.close()
  ---@type integer?
  local cur = vim.api.nvim_get_current_win()
  -- closing the sides here must not close the work tree window with them
  unlink_diffs()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_is_valid(win) and is_side(win) then
      if win == cur then
        -- closing from a side window: return to the work tree window
        cur = nil
      end
      pcall(vim.api.nvim_win_close, win, false)
    end
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.wo[win].diff then
      vim.api.nvim_win_call(win, function()
        vim.cmd("diffoff")
        vim.w.fugitive_diff_restore = nil
      end)
    end
  end
  if cur and vim.api.nvim_win_is_valid(cur) then
    vim.api.nvim_set_current_win(cur)
  end
end

---The diff group of `win`, while it is still in that diff.
---@param win integer
---@return integer?
function M.group(win)
  local g = vim.w[win].fugitive_diff_group
  if g and vim.wo[win].diff then
    return g
  end
end

---`wins` with each diff group reduced to its first window.
---@param wins integer[]
---@return integer[]
function M.one_per_group(wins)
  local seen, out = {}, {}
  for _, w in ipairs(wins) do
    local g = M.group(w)
    if not g or not seen[g] then
      if g then
        seen[g] = true
      end
      table.insert(out, w)
    end
  end
  return out
end

---If `win` is in a diff, end it: close the other windows of its group and
---diffoff `win`, so what opens in `win` replaces the whole diff.
---@param win integer
function M.collapse(win)
  local g = M.group(win)
  if not g then
    return
  end
  unlink_diffs()
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if w ~= win and vim.w[w].fugitive_diff_group == g then
      pcall(vim.api.nvim_win_close, w, false)
    end
  end
  vim.api.nvim_win_call(win, function()
    vim.cmd("diffoff")
  end)
  vim.w[win].fugitive_diff_group = nil
  vim.w[win].fugitive_diff_side = nil
  vim.w[win].fugitive_diff_restore = nil
end

---:Gdiffsplit / :Gvdiffsplit / :Ghdiffsplit
---@param cmd table user command argument
---@param layout "auto"|"vertical"|"horizontal"
function M.command(cmd, layout)
  ---@type string?
  local arg = vim.trim(cmd.args or "")
  if arg == "" then
    arg = nil
  end
  local ok, err = pcall(M.split, {
    against = arg,
    keep_focus = cmd.bang,
    three_way = cmd.bang and not arg and nil,
    layout = layout,
    mods = cmd.mods,
  })
  if not ok then
    notify.error(tostring(err))
  end
end

return M
