---@mod nvim-fugitive.buffers.summary.render Snapshot -> buffer lines + line info.
---
---The text matches upstream's summary buffer ("Head: main", "Unstaged (2)",
---"M file", inline "@@" hunks, "Unpushed to origin/main (1)", …). Next to the
---text we keep a parallel array describing every line so actions never have
---to parse buffer text.

local fold = require("nvim-fugitive.buffers.summary.fold")
local tree = require("nvim-fugitive.buffers.summary.tree")

local M = {}

---@class fugitive.LineInfo
---@field kind "header"|"section"|"file"|"dir"|"diffmeta"|"hunk"|"diffline"|"commit"|"rebase"|"stash"|"blank"|"discarded"
---@field section? string the section's kind: Untracked/Unstaged/Staged/Unmerged/Unpushed/Unpulled/Rebasing/Sequencing/Stash
---@field section_id? string the section itself: its kind, or for commit
---sections one of "Unpushed:push", "Unpushed:upstream", "Unpushed:any",
---"Unpulled:push", "Unpulled:upstream"
---@field key? string header key
---@field value? string header value
---@field entry? fugitive.StatusEntry
---@field file? fugitive.FileDiff
---@field hunk_index? integer
---@field line_index? integer
---@field commit? string
---@field subject? string
---@field ref? string stash ref
---@field label? string section heading text
---@field note? string virtual text shown after the line (submodule state)
---@field path? string submodule path (uninitialized section)
---@field depth? integer file or directory: how many directory lines enclose it
---@field dir? string directory: its path, with a trailing slash
---@field entries? fugitive.StatusEntry[] directory: every file under it
---@field collapsed? boolean directory: folded, its files not shown
---@field fold? fugitive.FoldNode directory, file, commit or stash: its node
---@field open? boolean file, commit or stash: its diff (or files) shown
---@field parent? fugitive.LineInfo the line this one sits under: a file's
---directory line or expanded untracked directory, a diff line's file
---@field name_col? integer file or directory: byte column where its name starts
---@field name_end? integer file or directory: byte column after its name
---@field marker_col? integer directory: byte column of its ▾/▸ marker
---@field item? fugitive.LineInfo the item this line is part of (a head line;
---itself for a head)
---@field first? integer item: its own line
---@field last? integer item: the last line under it (its diff, files)
---@field section_item? fugitive.LineInfo item: the heading of its section

---@class fugitive.RenderOpts
---@field tree? boolean files as a directory tree
---@field compact? boolean no level for a lone file or a single-subdirectory chain
---@field paths? "name"|"full" files under a directory: name only, or full path
---@field letters? boolean a status letter before each file (else two blanks)

M.marker_open = "▾"
M.marker_closed = "▸"

---State of a submodule entry from its "S<c><m><u>" field, like git status.
---@param e fugitive.StatusEntry
---@return string?
function M.submodule_note(e)
  if not e.submodule or not e.sub then
    return nil
  end
  local parts = {}
  if e.sub:sub(2, 2) == "C" then
    table.insert(parts, "new commits")
  end
  if e.sub:sub(3, 3) == "M" then
    table.insert(parts, "modified content")
  end
  if e.sub:sub(4, 4) == "U" then
    table.insert(parts, "untracked content")
  end
  if #parts == 0 then
    return nil
  end
  return table.concat(parts, ", ")
end

---Lines that are an item of their own: what the user acts on. A diff's
---meta lines belong to their file (commit, stash), its lines to their hunk.
local heads = {
  header = true,
  discarded = true,
  section = true,
  dir = true,
  file = true,
  commit = true,
  rebase = true,
  stash = true,
  submodule = true,
  hunk = true,
}

---Give every line its item (`item`), and every item its lines (`first`,
---`last`: its own line through the last line under it) and its section
---(`section_item`). Items are the head lines themselves; a file, dir,
---commit or stash links to what encloses it through `parent`.
---@param info fugitive.LineInfo[]
function M.link_items(info)
  local sec, hunk
  for l, i in ipairs(info) do
    if i.kind == "section" then
      sec = i
    elseif i.kind == "blank" then
      sec = nil
    end
    if heads[i.kind] then
      i.item, i.first, i.last = i, l, l
      if i.kind ~= "section" then
        i.section_item = sec
      end
      if i.kind == "hunk" then
        hunk = i
      end
    elseif i.kind == "diffmeta" then
      i.item = i.parent
    elseif i.kind == "diffline" then
      local own = hunk and hunk.parent == i.parent and hunk.hunk_index == i.hunk_index
      i.item = own and hunk or i.parent
    end
    -- this line is under its item and everything enclosing it
    local h = i.item
    while h do
      h.last = l
      h = h.parent or (h ~= h.section_item and h.section_item) or nil
    end
  end
end

---The lines being built: the snapshot, what is open, the options, and the
---text and info so far.
---@class fugitive.RenderBuild
---@field snap fugitive.Snapshot
---@field open fugitive.FoldState
---@field opts fugitive.RenderOpts
---@field lines string[]
---@field info fugitive.LineInfo[]
---@field current? string id of the section being rendered

---@param b fugitive.RenderBuild
local function add(b, text, i)
  if i.section then
    i.section_id = i.section_id or b.current
  end
  table.insert(b.lines, text)
  table.insert(b.info, i)
end

local function section(b, name, label, n, suffix, id)
  add(b, "", { kind = "blank" })
  b.current = id or name
  add(
    b,
    string.format("%s (%d%s)", label, n, suffix or ""),
    { kind = "section", section = name, label = label }
  )
end

---The header lines and the note of the last discard.
local function headers(b)
  for _, h in ipairs(b.snap.headers) do
    add(b, h.key .. ": " .. h.value, { kind = "header", key = h.key, value = h.value })
  end
  local d = b.snap.discarded --[[@as fugitive.DiscardEntry?]]
  if d then
    add(
      b,
      string.format(
        "Discarded: %s (%s) — u or g- restores",
        d.path,
        (d.worktree_blob or d.kind or ""):sub(1, 7)
      ),
      { kind = "discarded", entry = nil, value = d.path }
    )
  end
end

---A diff line's info: `base` (section, entry, file, parent, …) plus `extra`.
local function diff_info(base, extra)
  return vim.tbl_extend("error", base, extra)
end

---The meta lines and hunks of `f`; `skip` filters the header boilerplate,
---`keep_empty` adds hunks without a header line (a revision's diff).
local function add_file_diff(b, f, base, skip, keep_empty)
  base = vim.tbl_extend("force", base, { file = f })
  for _, h in ipairs(f.header) do
    if not skip(h) then
      add(b, h, diff_info(base, { kind = "diffmeta" }))
    end
  end
  for hi, hunk in ipairs(f.hunks) do
    if keep_empty or hunk.header ~= "" then
      add(b, hunk.header, diff_info(base, { kind = "hunk", hunk_index = hi }))
    end
    for li, l in ipairs(hunk.lines) do
      add(b, l, diff_info(base, { kind = "diffline", hunk_index = hi, line_index = li }))
    end
  end
end

local function boilerplate(h)
  return h:match("^index ") or h:match("^%-%-%- ") or h:match("^%+%+%+ ")
end

---The inline diff of a file line, when it is open: meta lines (new file
---mode, binary, rename, mode change) but not the diff/index/---/+++
---boilerplate, then the hunks.
local function add_diff(b, file)
  local sec, entry = file.section, file.entry
  local f = b.snap.diffs[sec] and b.snap.diffs[sec][entry.path]
  if not fold.is_open(b.open, file.fold) or not f then
    return
  end
  file.open = true
  local base = { section = sec, entry = entry, depth = file.depth, parent = file }
  add_file_diff(b, f, base, function(h)
    return h:match("^diff ") or boilerplate(h)
  end, false)
end

local function rebase_section(b, name, data)
  if not (data and #data.entries > 0) then
    return
  end
  section(b, name, data.label, #data.entries)
  for _, e in ipairs(data.entries) do
    add(b, e.status .. " " .. e.commit .. " " .. e.subject, {
      kind = "rebase",
      section = name,
      commit = e.commit,
      subject = e.subject,
      value = e.status,
    })
  end
end

---A file line: the status letter (or, coloured, two blanks), the indent,
---then its name; `name_col`/`name_end` mark the name for highlighting.
local function add_file(b, name, e, depth, label, parent)
  local opts = b.opts
  -- the flat (upstream) list never indents
  local indent = string.rep("  ", (opts.tree and opts.paths ~= "full") and depth or 0)
  local prefix = (opts.letters and (e.status .. " ") or "  ") .. indent
  local line = {
    kind = "file",
    section = name,
    entry = e,
    note = M.submodule_note(e),
    depth = depth,
    name_col = #prefix,
    name_end = #prefix + #label,
    fold = fold.node("file", name, e.path),
    parent = parent,
  }
  add(b, prefix .. label, line)
  add_diff(b, line)
  return line
end

---An untracked directory expanded with `=`: its files, each its own entry.
local function add_children(b, line)
  local name, e = line.section, line.entry
  local children = b.snap.untracked_children and b.snap.untracked_children[e.path]
  if name ~= "Untracked" or not children then
    return
  end
  line.open = true
  local short = b.opts.tree and b.opts.paths ~= "full"
  for _, c in ipairs(children) do
    add_file(b, name, c, line.depth + 1, short and c.path:sub(#e.path + 1) or c.path, line)
  end
end

---A directory line of the tree, folded or not.
local function add_dir(b, name, node, label, parent)
  local node_fold = fold.node("dir", name, node.dir)
  local folded = not fold.is_open(b.open, node_fold)
  local indent = string.rep("  ", node.depth)
  local marker = folded and M.marker_closed or M.marker_open
  local text = indent .. marker .. " " .. label
  local line = {
    kind = "dir",
    section = name,
    dir = node.dir,
    depth = node.depth,
    entries = node.entries,
    collapsed = folded,
    marker_col = #indent,
    name_col = #indent + #marker + 1,
    name_end = #text,
    fold = node_fold,
    parent = parent,
  }
  add(b, text .. (folded and string.format(" (%d)", #node.entries) or ""), line)
  return line
end

---A section's files as a directory tree; a folded directory hides its lines.
local function add_tree(b, name, list)
  local hidden_below -- depth under a folded directory: its lines are skipped
  local dir_at = {} -- the directory line last shown at each depth
  for _, node in ipairs(tree.build(list, { compact = b.opts.compact ~= false })) do
    if hidden_below and node.depth <= hidden_below then
      hidden_below = nil
    end
    if not hidden_below then
      local label = tree.label(node, b.opts.paths == "full" and "full" or "name")
      local parent = node.depth > 0 and dir_at[node.depth - 1] or nil
      if node.type == "dir" then
        local line = add_dir(b, name, node, label, parent)
        dir_at[node.depth] = line
        hidden_below = line.collapsed and node.depth or nil
      else
        add_children(b, add_file(b, name, node.entry, node.depth, label, parent))
      end
    end
  end
end

local function file_section(b, name, list)
  if #list == 0 then
    return
  end
  section(b, name, name, #list)
  if b.opts.tree then
    return add_tree(b, name, list)
  end
  for _, e in ipairs(list) do
    local label = e.orig and (e.orig .. " -> " .. e.path) or e.path
    add_children(b, add_file(b, name, e, 0, label))
  end
end

local function uninitialized(b)
  local list = b.snap.uninitialized
  if list and #list > 0 then
    section(b, "Uninitialized", "Uninitialized submodules", #list)
    for _, p in ipairs(list) do
      add(b, "- " .. p, { kind = "submodule", section = "Uninitialized", path = p })
    end
  end
end

---Read-only diff of a stash or commit expanded with `=`: its files with
---their hunks, keyed by the revision (`ref`).
local function add_rev_diff(b, sec, rev, files, parent)
  local entry =
    { path = rev, status = "", xy = "", sub = "N...", submodule = false, kind = "stash" }
  for _, f in ipairs(files or {}) do
    add_file_diff(
      b,
      f,
      { section = sec, entry = entry, ref = rev, parent = parent },
      boilerplate,
      true
    )
  end
end

---A commit or stash line, with its diff when it is expanded.
local function add_revision(b, sec, line, text, diffs)
  local rev = line.commit or line.ref
  add(b, text, line)
  if fold.is_open(b.open, line.fold) then
    line.open = true
    add_rev_diff(b, sec, rev, diffs and diffs[rev], line)
  end
end

local function logs(b)
  for _, log in ipairs(b.snap.logs) do
    section(b, log.key, log.label, #log.entries, log.overflow and "+" or "", log.id)
    for _, e in ipairs(log.entries) do
      add_revision(b, log.key, {
        kind = "commit",
        section = log.key,
        commit = e.commit,
        subject = e.subject,
        label = log.label,
        fold = fold.node("commit", log.id, e.commit),
      }, e.commit .. " " .. e.subject, b.snap.commit_diffs)
    end
  end
end

local function stashes(b)
  if #b.snap.stashes == 0 then
    return
  end
  section(b, "Stash", "Stashes", #b.snap.stashes)
  for _, s in ipairs(b.snap.stashes) do
    add_revision(b, "Stash", {
      kind = "stash",
      section = "Stash",
      ref = s.ref,
      subject = s.subject,
      fold = fold.node("stash", "Stash", s.ref),
    }, s.ref .. " " .. s.subject, b.snap.stash_diffs)
  end
end

---@param snap fugitive.Snapshot
---@param open fugitive.FoldState what is open (buffers/summary/fold.lua)
---@param opts? fugitive.RenderOpts
---@return string[] lines, fugitive.LineInfo[] info
function M.render(snap, open, opts)
  ---@type fugitive.RenderBuild
  local b = { snap = snap, open = open, opts = opts or {}, lines = {}, info = {} }
  if snap.error then
    add(b, "Error: " .. snap.error, { kind = "header", key = "Error", value = snap.error })
  else
    headers(b)
    rebase_section(b, "Rebasing", snap.rebasing)
    rebase_section(b, "Sequencing", snap.sequencing)
    rebase_section(b, "Bisecting", snap.bisecting)
    for _, name in ipairs({ "Unmerged", "Untracked", "Unstaged", "Staged" }) do
      file_section(b, name, snap.status[name:lower()])
    end
    uninitialized(b)
    logs(b)
    stashes(b)
  end
  M.link_items(b.info)
  return b.lines, b.info
end

return M
