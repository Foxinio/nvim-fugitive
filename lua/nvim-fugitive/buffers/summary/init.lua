---@mod nvim-fugitive.buffers.summary The `:Git` summary buffer (F5–F8, F26).
---
---Named `fugitive://<git_dir>//` like upstream. The first read is
---synchronous (BufReadCmd semantics); every later refresh is async and
---keeps the cursor on the same item.

local compat = require("nvim-fugitive.compat")
local object = require("nvim-fugitive.object")
local render = require("nvim-fugitive.buffers.summary.render")
local snapshot = require("nvim-fugitive.buffers.summary.snapshot")

local fold = require("nvim-fugitive.buffers.summary.fold")

local M = {}

---summary.animation = "none" and git is changing the repo: hold renders
---until the animation ends (User FugitiveAnimationEnd renders once).
---@param repo fugitive.Repo
---@return boolean
local function held(repo)
  return require("nvim-fugitive.config").get().summary.animation == "none"
    and require("nvim-fugitive.animation").active(repo.git_dir)
end

---Where staging or unstaging moves the cursor.
---@class fugitive.PendingCursor
---@field section string the section the files or hunks leave
---@field paths table<string, true> the files
---@field target {section: string, path: string}? the file to go to once they are gone from it
---@field hunk {index: integer, count: integer}? whole hunks of one file: the first one's index, and how many the file had

---@class fugitive.SummaryState
---@field repo fugitive.Repo
---@field info fugitive.LineInfo[]
---@field open fugitive.FoldState what is open (buffers/summary/fold.lua)
---@field generation integer
---@field running boolean
---@field dirty boolean
---@field tick integer completed renders
---@field snap fugitive.Snapshot?
---@field waiters fun()[]? callbacks waiting for the running refresh
---@field pending_cursor fugitive.PendingCursor?

---@type table<integer, fugitive.SummaryState>
M._state = {}

---@param buf? integer
---@return fugitive.SummaryState?
function M.state(buf)
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  return M._state[buf]
end

---Buffer name of a repo's summary.
---@param repo fugitive.Repo
function M.bufname(repo)
  return object.format(repo.git_dir, "")
end

---Identity of a line for cursor restoration.
local function identity(i)
  if not i then
    return nil
  end
  local path = i.entry and i.entry.path
  return {
    kind = i.kind,
    section = i.section_id,
    path = path,
    hunk_index = i.hunk_index,
    line_index = i.line_index,
    commit = i.commit,
    ref = i.ref,
    key = i.key,
    dir = i.dir,
  }
end

local function find_identity(info, id)
  if not id then
    return nil
  end
  local fallback
  for lnum, i in ipairs(info) do
    local path = i.entry and i.entry.path
    if i.section_id == id.section and path == id.path then
      if
        i.kind == id.kind
        and i.hunk_index == id.hunk_index
        and i.line_index == id.line_index
        and i.commit == id.commit
        and i.ref == id.ref
        and i.key == id.key
        and i.dir == id.dir
      then
        return lnum
      end
      if i.kind == "file" and id.path then
        fallback = fallback or lnum
      end
    end
  end
  if fallback then
    return fallback
  end
  -- the file moved to another section (staged → unstaged): follow the path
  if id.path then
    for lnum, i in ipairs(info) do
      if i.kind == "file" and i.entry.path == id.path then
        return lnum
      end
    end
  end
end

---The line staging or unstaging moves the cursor to, once this render shows
---what moved as gone: for files (or the hunks emptying them) the next file of
---the section they left; for hunks of a file that keeps others, the hunk that
---took their place, else the one above.
---@param st fugitive.SummaryState
---@param info fugitive.LineInfo[]
---@return integer? lnum
local function take_pending(st, info)
  local pending = st.pending_cursor
  if not pending then
    return nil
  end
  local target, hunk = pending.target, pending.hunk
  local gone, target_line = true, nil
  local hunk_lines = {}
  for lnum, i in ipairs(info) do
    local left = i.entry and i.section == pending.section and pending.paths[i.entry.path]
    if i.kind == "file" then
      if left then
        gone = false
      elseif target and i.section == target.section and i.entry.path == target.path then
        target_line = lnum
      end
    elseif i.kind == "hunk" and left then
      table.insert(hunk_lines, lnum)
    end
  end
  if gone then
    st.pending_cursor = nil
    return target_line
  end
  if hunk and #hunk_lines > 0 and #hunk_lines < hunk.count then
    st.pending_cursor = nil
    return hunk_lines[math.min(hunk.index, #hunk_lines)]
  end
end

---Write lines + info into the buffer, preserving cursor positions.
---@param buf integer
---@param st fugitive.SummaryState
---@param snap fugitive.Snapshot
local function apply(buf, st, snap)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  -- prune expansion state of files that are gone
  local cfg = require("nvim-fugitive.config").get().summary
  local lines, info = render.render(snap, st.open, {
    tree = cfg.tree,
    compact = cfg.compact,
    paths = cfg.paths,
    letters = cfg.status.letters,
  })
  local wins = vim.fn.win_findbuf(buf)
  local cursors = {}
  for _, win in ipairs(wins) do
    local c = vim.api.nvim_win_get_cursor(win)
    cursors[win] =
      { lnum = c[1], col = c[2], id = identity(st.info[c[1]]), topline = vim.fn.line("w0", win) }
  end
  -- before setting the lines: 'foldexpr' reads st.info as they change
  st.info = info
  st.snap = snap
  -- a refresh that found nothing new leaves the text (and so the folds and
  -- the view) alone: only its line info and highlights are renewed
  if not vim.deep_equal(lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false)) then
    vim.bo[buf].modifiable = true
    vim.bo[buf].readonly = false
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.bo[buf].readonly = true
    vim.bo[buf].modified = false
  end
  require("nvim-fugitive.buffers.summary.highlight").apply(buf, info)
  local moved_to = take_pending(st, info)
  for win, c in pairs(cursors) do
    local lnum = moved_to or find_identity(info, c.id) or math.min(c.lnum, #lines)
    pcall(vim.api.nvim_win_set_cursor, win, { math.max(1, lnum), c.col })
  end
  st.tick = st.tick + 1
  vim.b[buf].fugitive_tick = st.tick
  vim.api.nvim_exec_autocmds(
    "User",
    { pattern = "FugitiveSummaryRendered", modeline = false, data = { buf = buf } }
  )
end

---Synchronous (re)load; used by BufReadCmd and `R`.
---@param buf integer
---@param repo fugitive.Repo
function M.load(buf, repo)
  local st = M._state[buf]
  if not st then
    st = {
      repo = repo,
      info = {},
      open = fold.new(),
      generation = 0,
      running = false,
      dirty = false,
      tick = 0,
    }
    M._state[buf] = st
    M.setup_buffer(buf, repo)
  end
  st.generation = st.generation + 1
  local snap = snapshot.gather(repo, function(args)
    return repo:sync(args)
  end, fold.expansions(st.open))
  apply(buf, st, snap)
  if snap.error then
    require("nvim-fugitive.ui.notify").error(snap.error)
  end
end

---Run a refresh callback with the summary as the current buffer. Callbacks
---move "the" cursor (window 0); the refresh can end after another window took
---the focus, say the commit message editor that `cc` opened while a slow
---status ran, and the jump must not land there.
---@param buf integer
---@param fn function
local function in_summary(buf, fn)
  if vim.api.nvim_get_current_buf() == buf or not vim.api.nvim_buf_is_valid(buf) then
    return fn()
  end
  vim.api.nvim_buf_call(buf, fn)
end

---Async refresh. Coalesces concurrent requests.
---@param buf integer
---@param cb? fun()
function M.refresh(buf, cb)
  local st = M._state[buf]
  if not st or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if st.running then
    st.dirty = true
    if cb then
      st.waiters = st.waiters or {}
      table.insert(st.waiters, cb)
    end
    return
  end
  st.running = true
  st.generation = st.generation + 1
  local generation = st.generation
  local exec = require("nvim-fugitive.git.exec")
  local repo = st.repo
  exec.async(function()
    return snapshot.gather(repo, function(args)
      return exec.await(args, { repo = repo })
    end, fold.expansions(st.open))
  end, function(ok, snap)
    vim.schedule(function()
      st.running = false
      if not ok then
        require("nvim-fugitive.ui.notify").error("summary refresh failed: " .. tostring(snap))
        snap = nil
      end
      if st.generation == generation and snap then
        apply(buf, st, snap)
      end
      if st.dirty then
        st.dirty = false
        M.refresh(buf, cb)
        return
      end
      local waiters = st.waiters or {}
      st.waiters = nil
      if cb then
        in_summary(buf, cb)
      end
      for _, w in ipairs(waiters) do
        in_summary(buf, w)
      end
    end)
  end)
end

---Refresh every summary buffer (of `git_dir`, or all).
---@param git_dir? string
function M.refresh_all(git_dir)
  for buf, st in pairs(M._state) do
    if not vim.api.nvim_buf_is_valid(buf) then
      M._state[buf] = nil
    elseif not git_dir or st.repo.git_dir == git_dir then
      M.refresh(buf)
    end
  end
end

---Whether a window shows a summary of the repository at `git_dir`.
---@param git_dir string
---@return boolean
function M.visible(git_dir)
  for buf, st in pairs(M._state) do
    if st.repo.git_dir == git_dir and #vim.fn.win_findbuf(buf) > 0 then
      return true
    end
  end
  return false
end

---Refresh the summaries whose work tree holds `path`. Saving a file does
---not touch .git, so the watcher misses it; without this the summary would
---show its old state until entered (BufEnter refreshes too, but only once
---you are already looking at it).
---@param path string absolute
function M.refresh_path(path)
  local real = vim.uv.fs_realpath(path) or path
  for buf, st in pairs(M._state) do
    local wt = st.repo.worktree
    if not vim.api.nvim_buf_is_valid(buf) then
      M._state[buf] = nil
    elseif wt and (real == wt or real:sub(1, #wt + 1) == wt .. "/") then
      M.refresh(buf)
    end
  end
end

---Folding (F26): sections, directories (tree view) and each expanded
---file's inline diff. An item enclosed by `depth` directory lines sits at
---level 1 + depth; what it shows below it (files, a diff) one deeper.
---@param lnum integer
---@return string|integer
function M.foldexpr(lnum)
  local st = M._state[vim.api.nvim_get_current_buf()]
  local i = st and st.info[lnum]
  local it = i and i.item
  if not it or it.kind == "header" or it.kind == "discarded" then
    return 0
  end
  if it.kind == "section" then
    return ">1"
  end
  -- a hunk doesn't fold on its own: its lines are its file's (commit's)
  if it.kind == "hunk" and it.parent then
    it = it.parent --[[@as fugitive.LineInfo]]
  end
  local items = require("nvim-fugitive.buffers.summary.items")
  local depth = items.depth(it)
  if lnum ~= it.first then
    return depth
  end
  return it.last > it.first and (">" .. depth) or (depth - 1)
end

function M.setup_buffer(buf, repo)
  vim.bo[buf].buftype = "nowrite"
  vim.bo[buf].swapfile = false
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].modifiable = false
  vim.b[buf].git_dir = repo.git_dir
  vim.b[buf].fugitive_type = "index"
  vim.bo[buf].filetype = "fugitive"
  require("nvim-fugitive.maps").apply(
    buf,
    "summary",
    require("nvim-fugitive.buffers.summary.actions").actions(buf)
  )
  local group = vim.api.nvim_create_augroup("fugitive_summary_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "FugitiveChanged",
    callback = function(ev)
      if not vim.api.nvim_buf_is_valid(buf) then
        return true
      end
      local gd = ev.data and ev.data.git_dir
      if (gd == nil or gd == repo.git_dir or gd == repo.common_dir) and not held(repo) then
        M.refresh(buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = { "FugitiveAnimationStart", "FugitiveAnimationEnd" },
    -- (BufWipeout deletes the group: buf is valid here)
    callback = function(ev)
      if not (ev.data and ev.data.git_dir == repo.git_dir) then
        return
      end
      local mode = require("nvim-fugitive.config").get().summary.animation
      local started = ev.match == "FugitiveAnimationStart"
      if mode == "complex" then
        require("nvim-fugitive.buffers.summary.highlight").spinner(buf, started)
      elseif mode == "none" and not started then
        -- the one render of what the animation left
        require("nvim-fugitive.git.repo").invalidate(repo.git_dir)
        M.refresh(buf)
      end
    end,
  })
  compat.autocmd("CursorMoved", {
    group = group,
    buffer = buf,
    callback = function()
      M.snap_cursor(buf)
    end,
  })
  compat.autocmd("BufEnter", {
    group = group,
    buffer = buf,
    callback = function()
      if not held(repo) then
        M.refresh(buf)
      end
    end,
  })
  compat.autocmd("BufWinEnter", {
    group = group,
    buffer = buf,
    callback = function()
      M.setup_window(vim.api.nvim_get_current_win())
      require("nvim-fugitive.buffers.summary.highlight").show_title(buf)
    end,
  })
  compat.autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    callback = function()
      M._state[buf] = nil
      require("nvim-fugitive.buffers.summary.highlight").spinner(buf, false)
      require("nvim-fugitive.watch").unwatch(repo.git_dir)
      pcall(vim.api.nvim_del_augroup_by_id, group)
    end,
  })
  require("nvim-fugitive.watch").watch(repo)
  require("nvim-fugitive.api").event("FugitiveIndex", buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    M.setup_window(win)
  end
end

function M.setup_window(win)
  vim.wo[win][0].foldmethod = "expr"
  vim.wo[win][0].foldexpr = "v:lua.require'nvim-fugitive.buffers.summary'.foldexpr(v:lnum)"
  vim.wo[win][0].foldlevel = 99
  vim.wo[win][0].foldenable = true
  vim.wo[win][0].number = false
  vim.wo[win][0].relativenumber = false
  vim.wo[win][0].list = false
  vim.wo[win][0].spell = false
end

---Keep the cursor on actionable lines: when a motion lands on a blank
---separator, continue in the direction of travel (or back, at the edge).
---Visual mode is left alone so selections can span sections.
---@param buf integer
function M.snap_cursor(buf)
  local st = M._state[buf]
  if not st or vim.api.nvim_get_current_buf() ~= buf then
    return
  end
  if vim.api.nvim_get_mode().mode:match("^[vV\22]") then
    return
  end
  local win = vim.api.nvim_get_current_win()
  local lnum = vim.api.nvim_win_get_cursor(win)[1]
  local last = vim.w[win].fugitive_summary_line or lnum
  local info = st.info
  local target = lnum
  local i = info[lnum]
  if i and i.kind == "blank" then
    local dir = lnum >= last and 1 or -1
    local function scan(d)
      local l = lnum + d
      while l >= 1 and l <= #info do
        if info[l].kind ~= "blank" then
          return l
        end
        l = l + d
      end
    end
    target = scan(dir) or scan(-dir) or lnum
    if target ~= lnum then
      vim.api.nvim_win_set_cursor(win, { target, 0 })
    end
  end
  vim.w[win].fugitive_summary_line = target
end

---Window modifiers for a split that spans the tab, like upstream's
---s:Mods(mods, 'Edge'): without a position of their own, the split goes
---across the top (`topleft`) or, with 'splitbelow', the bottom (`botright`);
---a vertical one to the left, or with 'splitright' the right.
---@param mods string
---@return string
function M.edge(mods)
  local positions =
    { "aboveleft", "belowright", "leftabove", "rightbelow", "topleft", "botright", "tab" }
  for _, p in ipairs(positions) do
    if mods:match("%f[%w]%d*" .. p .. "%f[%W]") then
      return mods
    end
  end
  local vertical = mods:match("%f[%w]vert%a*%f[%W]") ~= nil
  local after = vertical and vim.o.splitright or (not vertical and vim.o.splitbelow)
  return vim.trim((after and "botright " or "topleft ") .. mods)
end

---Open (or focus) the summary of `repo`.
---@param repo fugitive.Repo
---@param opts? {mods?: string}
---@return integer buf
function M.open(repo, opts)
  opts = opts or {}
  local name = M.bufname(repo)
  local existing = vim.fn.bufnr("^" .. vim.fn.escape(name, "\\/.*$^~[]") .. "$")
  -- already visible in this tab: focus it
  if existing > 0 and not (opts.mods and opts.mods:match("%S")) then
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_buf(win) == existing then
        vim.api.nvim_set_current_win(win)
        M.refresh(existing)
        return existing
      end
    end
  end
  local style = require("nvim-fugitive.config").get().summary.window
  local cmd
  local cur = vim.api.nvim_get_current_buf()
  local reuse = vim.api.nvim_buf_get_name(cur) == ""
    and vim.bo[cur].buftype == ""
    and not vim.bo[cur].modified
    and vim.api.nvim_buf_line_count(cur) <= 1
  if opts.mods and opts.mods:match("%S") then
    cmd = M.edge(opts.mods) .. " split"
  elseif reuse or style == "current" then
    cmd = "edit"
  elseif style == "vsplit" then
    cmd = M.edge("vertical") .. " split"
  elseif style == "tab" then
    cmd = "tab split"
  else
    cmd = M.edge("") .. " split"
  end
  local before = existing > 0 and M._state[existing] and M._state[existing].tick or -1
  vim.cmd(cmd .. " " .. vim.fn.fnameescape(name))
  if cmd:match(" split$") and not cmd:match("tab") then
    M.size_window(vim.api.nvim_get_current_win(), cmd:match("vertical") ~= nil)
  end
  local buf = vim.api.nvim_get_current_buf()
  if not M._state[buf] then
    -- BufReadCmd did not fire (buffer already loaded): load explicitly
    M.load(buf, repo)
  elseif M._state[buf].tick == before then
    M.refresh(buf)
  end
  M.setup_window(vim.api.nvim_get_current_win())
  -- start on the first file, like upstream
  local st = M._state[buf]
  if st then
    for lnum, i in ipairs(st.info) do
      if i.kind == "file" or i.kind == "commit" or i.kind == "rebase" then
        pcall(vim.api.nvim_win_set_cursor, 0, { lnum, 0 })
        break
      end
    end
  end
  return buf
end

---Size a summary split to `summary.size` (a fraction of the tab, or lines /
---columns; false: leave it), and keep it there when other windows open or
---`<C-w>=` runs ('winfixheight' / 'winfixwidth').
---@param win integer
---@param vertical boolean
function M.size_window(win, vertical)
  local size = require("nvim-fugitive.config").get().summary.size
  if not size then
    return
  end
  local total = vertical and vim.o.columns
    or vim.o.lines
      - vim.o.cmdheight
      - (vim.fn.tabpagenr("$") > 1 and vim.o.showtabline > 0 and 1 or 0)
  local n = size < 1 and math.floor(total * size + 0.5) or math.floor(size)
  n = math.max(n, vertical and 20 or 10)
  if vertical then
    compat.resize(win, n)
    vim.wo[win].winfixwidth = true
  else
    compat.resize(win, nil, n)
    vim.wo[win].winfixheight = true
  end
end

---Help float for a buffer type: map table grouped by action.
---@param buftype string a key of config.maps
function M.show_help(buftype)
  local keys = require("nvim-fugitive.maps").keys_for(buftype)
  local names = vim.tbl_keys(keys)
  table.sort(names)
  local desc = {}
  if buftype == "summary" then
    local registry = require("nvim-fugitive.buffers.summary.actions.registry")
    for _, e in ipairs(registry.list) do
      desc[e.name] = e.desc
    end
    for name, d in pairs(registry.cfile_desc) do
      desc[name] = d
    end
  end
  local lines =
    { "nvim-fugitive " .. buftype .. " maps (see :help fugitive-" .. buftype .. "-maps)", "" }
  for _, n in ipairs(names) do
    local what = desc[n] or n:gsub("_", " ")
    table.insert(lines, string.format("  %-16s %s", table.concat(keys[n], " "), what))
  end
  require("nvim-fugitive.ui.float").show(
    lines,
    { title = "Fugitive help", filetype = "fugitivehelp" }
  )
end

return M
