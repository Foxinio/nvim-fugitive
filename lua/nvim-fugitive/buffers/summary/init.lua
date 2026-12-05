---@mod nvim-fugitive.buffers.summary The `:Git` summary buffer (F5–F8, F26).
---
---Named `fugitive://<git_dir>//` like upstream. The first read is
---synchronous (BufReadCmd semantics); every later refresh is async and
---keeps the cursor on the same item.

local object = require("nvim-fugitive.object")
local render = require("nvim-fugitive.buffers.summary.render")
local snapshot = require("nvim-fugitive.buffers.summary.snapshot")

local fold = require("nvim-fugitive.buffers.summary.fold")

local M = {}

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
---@field pending_cursor {section: string, paths: table<string, true>, target: {section: string, path: string}?}? where staging/unstaging files moves the cursor

---@type table<integer, fugitive.SummaryState>
M._state = {}

local ns = vim.api.nvim_create_namespace("fugitive_summary")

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
  M.highlight(buf, info)
  -- after staging/unstaging files (or the hunks emptying them): on to the
  -- next file of the section they left, once this render shows them gone
  local moved_to
  local pending = st.pending_cursor
  if pending then
    local gone = true
    local target = pending.target
    for lnum, i in ipairs(info) do
      if i.kind == "file" then
        if i.section == pending.section and pending.paths[i.entry.path] then
          gone = false
        elseif target and i.section == target.section and i.entry.path == target.path then
          moved_to = lnum
        end
      end
    end
    if gone then
      st.pending_cursor = nil
    else
      moved_to = nil
    end
  end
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

---The hint text of each section, "(s: stage) (X: discard) …", with the keys
---`maps.summary` binds to the actions (the shortest when several do);
---actions without a key are left out.
---@return table<string, string>
function M.hint_keys()
  local cfg = require("nvim-fugitive.config").get()
  local out = {}
  if not cfg.summary.hints then
    return out
  end
  local key_of = {}
  for lhs, action in pairs(cfg.maps.summary or {}) do
    if type(action) == "string" then
      local cur = key_of[action]
      if not cur or #lhs < #cur or (#lhs == #cur and lhs < cur) then
        key_of[action] = lhs
      end
    end
  end
  -- section -> { position, text } from every action's hints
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
  for section, parts in pairs(by_section) do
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

---Extmark highlights for sigils and diff lines (the syntax file covers the
---rest; extmarks are robust against text that looks like a header).
function M.highlight(buf, info)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  M.define_highlights()
  local cfg = require("nvim-fugitive.config").get().summary
  local color = cfg.status.color
  local function mark(lnum, col, end_col, group)
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, col, {
      end_col = end_col,
      hl_group = group,
      priority = 150,
    })
  end
  -- the title, on a virtual line above the first: the cursor never lands on it
  vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, {
    virt_lines = { { { "(nvim-fugitive)", "Comment" } } },
    virt_lines_above = true,
  })
  M.show_title(buf)
  local keys = M.hint_keys()
  for lnum, i in ipairs(info) do
    local group
    if i.kind == "diffline" then
      local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
      local c = line:sub(1, 1)
      group = c == "+" and "DiffAdded" or c == "-" and "DiffRemoved" or nil
    elseif i.kind == "hunk" then
      group = "DiffLine"
    elseif i.kind == "diffmeta" then
      group = "DiffFile"
    end
    if group then
      pcall(
        vim.api.nvim_buf_set_extmark,
        buf,
        ns,
        lnum - 1,
        0,
        { line_hl_group = group, priority = 100 }
      )
    end
    if i.kind == "dir" then
      mark(lnum, i.marker_col, i.name_col - 1, "FugitiveFoldMarker")
      mark(lnum, i.name_col, i.name_end, "FugitiveDirectory")
      if i.collapsed then
        local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
        mark(lnum, i.name_end, #line, "Comment")
      end
    elseif i.kind == "file" and color.enabled and i.name_col then
      local g = M.status_group(i)
      if g then
        -- from the name (or the line's start) to the name's end, or through
        -- the end of the line to the window's edge
        local col = color.from == "line" and 0 or i.name_col
        local span = { hl_group = g, priority = 150 }
        if color.to == "name" then
          span.end_col = i.name_end
        else
          span.end_row, span.end_col, span.hl_eol = lnum, 0, true
        end
        pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, col, span)
      end
    end
    if i.kind == "section" and keys[i.section] then
      pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, 0, {
        virt_text = { { keys[i.section], "Comment" } },
        virt_text_pos = "eol",
      })
    end
    if i.note then
      pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, 0, {
        virt_text = { { "(" .. i.note .. ")", "Comment" } },
        virt_text_pos = "eol",
      })
    end
  end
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
        cb()
      end
      for _, w in ipairs(waiters) do
        w()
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
      if gd == nil or gd == repo.git_dir or gd == repo.common_dir then
        M.refresh(buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = group,
    buffer = buf,
    callback = function()
      M.snap_cursor(buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    buffer = buf,
    callback = function()
      M.refresh(buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = buf,
    callback = function()
      M.setup_window(vim.api.nvim_get_current_win())
      M.show_title(buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    callback = function()
      M._state[buf] = nil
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
    vim.api.nvim_win_set_width(win, n)
    vim.wo[win].winfixwidth = true
  else
    vim.api.nvim_win_set_height(win, n)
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
