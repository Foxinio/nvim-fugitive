---@mod nvim-fugitive.buffers.summary.snapshot Gather everything the summary shows.
---
---Written against an abstract `run(args) -> ExecResult` so the same code
---serves the synchronous first read (BufReadCmd) and async refreshes
---(exec.async + exec.await).

local status_mod = require("nvim-fugitive.git.status")
local diff_mod = require("nvim-fugitive.git.diff")

local M = {}

---@class fugitive.LogEntry
---@field commit string abbreviated id
---@field subject string

---@class fugitive.LogSection
---@field label string full heading text without the count
---@field key "Unpushed"|"Unpulled" the section's kind
---@field id string this section ("Unpushed:push", "Unpushed:upstream", "Unpushed:any", "Unpulled:push", "Unpulled:upstream")
---@field entries fugitive.LogEntry[]
---@field overflow boolean

---@class fugitive.RebaseEntry
---@field status string pick/reword/…/done
---@field commit string
---@field subject string

---@class fugitive.Snapshot
---@field status fugitive.Status
---@field error string?
---@field head string displayed head (branch or abbreviated id)
---@field headers {key: string, value: string}[]
---@field rebasing {label: string, entries: fugitive.RebaseEntry[]}?
---@field sequencing {label: string, entries: fugitive.RebaseEntry[]}?
---@field bisecting {label: string, left: string, entries: fugitive.RebaseEntry[]}?
---@field uninitialized string[]? submodule paths that are not checked out
---@field logs fugitive.LogSection[]
---@field stashes {ref: string, subject: string}[]
---@field stash_diffs table<string, fugitive.FileDiff[]> expanded stash ref -> files
---@field commit_diffs table<string, fugitive.FileDiff[]> expanded Unpushed/Unpulled commit -> files
---@field untracked_children table<string, fugitive.StatusEntry[]> expanded untracked directory -> its files
---@field diffs table<string, table<string, fugitive.FileDiff>> section -> path -> diff
---@field discarded fugitive.DiscardEntry? latest discard journal entry of this session

local function lines_of(res)
  if not res or res.code ~= 0 then
    return {}
  end
  local out = res.stdout:gsub("\n$", "")
  if out == "" then
    return {}
  end
  return vim.split(out, "\n", { plain = true })
end

local function read_file(path)
  local fd = io.open(path, "rb")
  if not fd then
    return nil
  end
  local s = fd:read("*a")
  fd:close()
  return s
end

local function falsy(v)
  return v ~= nil and (v == "false" or v == "no" or v == "off" or v == "0" or v == "")
end

---Query `limit` commits of a range (upstream's s:QueryLog).
local function query_log(run, range, limit)
  local args = { "log", "-n", tostring(limit), "--pretty=format:%h%x09%s" }
  vim.list_extend(args, type(range) == "table" and range or { range })
  table.insert(args, "--")
  local res = run(args)
  local entries = {}
  for _, l in ipairs(lines_of(res)) do
    local c, s = l:match("^(%S+)\t(.*)$")
    if c then
      table.insert(entries, { commit = c, subject = s })
    end
  end
  local overflow = false
  if #entries == limit then
    table.remove(entries)
    overflow = true
  end
  return { entries = entries, overflow = overflow, error = res.code ~= 0 }
end

local function short_ref(ref)
  return (ref:gsub("^refs/%w+/", ""))
end

local rebase_abbrevs = {
  p = "pick",
  r = "reword",
  e = "edit",
  s = "squash",
  f = "fixup",
  x = "exec",
  d = "drop",
  l = "label",
  t = "reset",
  m = "merge",
  b = "break",
}

local function parse_todo_lines(lines, len)
  local out = {}
  for _, line in ipairs(lines) do
    local cmd, commit, subject = line:match("^(%l+)%s+(%x%x%x%x+)%s+(.*)$")
    -- git >= 2.5x writes "pick <oid> # <subject>"
    subject = subject and subject:gsub("^# ", "", 1)
    if cmd and not (cmd:match("exec") or cmd:match("merge") or cmd:match("label")) then
      table.insert(out, {
        status = rebase_abbrevs[cmd] or cmd,
        commit = len and commit:sub(1, len) or commit,
        subject = subject,
      })
    end
  end
  return out
end

local function file_lines(path)
  local content = read_file(path)
  if not content then
    return nil
  end
  return vim.split((content:gsub("\n$", "")), "\n", { plain = true })
end

---Rebase state from <git_dir>/rebase-merge or rebase-apply (upstream rules).
local function rebase_state(repo, short_len)
  local dir
  for _, d in ipairs({ "rebase-merge", "rebase-apply" }) do
    if vim.uv.fs_stat(repo.git_dir .. "/" .. d .. "/git-rebase-todo") then
      dir = repo.git_dir .. "/" .. d
      break
    end
  end
  if not dir then
    return nil
  end
  local head_name = (file_lines(dir .. "/head-name") or { "detached HEAD" })[1]:gsub(
    "^refs/heads/",
    ""
  )
  local lines = file_lines(dir .. "/git-rebase-todo") or {}
  local done = file_lines(dir .. "/done")
  if done and #done > 0 and done[1] ~= "" then
    for i, l in ipairs(done) do
      done[i] = l:gsub("^%l+", i == #done and "stop" or "done", 1)
    end
    lines = vim.list_extend(done, lines)
  end
  local reversed = {}
  for i = #lines, 1, -1 do
    table.insert(reversed, lines[i])
  end
  return { label = "Rebasing " .. head_name, entries = parse_todo_lines(reversed, short_len) }
end

---Cherry-pick / revert in progress (sequencer todo, or a single pick).
local function sequencer_state(repo, run)
  local todo = file_lines(repo.git_dir .. "/sequencer/todo")
  if todo then
    local reversed = {}
    for i = #todo, 1, -1 do
      table.insert(reversed, todo[i])
    end
    local entries = parse_todo_lines(reversed)
    if #entries > 0 then
      local label = entries[1].status == "revert" and "Reverting" or "Cherry Picking"
      return { label = label, entries = entries }
    end
    return nil
  end
  for _, kind in ipairs({ "CHERRY_PICK_HEAD", "REVERT_HEAD" }) do
    if vim.uv.fs_stat(repo.git_dir .. "/" .. kind) then
      local short = lines_of(run({ "rev-parse", "--short", kind, "--" }))[1]
      if short then
        local msg = (file_lines(repo.git_dir .. "/MERGE_MSG") or { "" })[1]
        local status = kind == "REVERT_HEAD" and "revert" or "pick"
        return {
          label = status == "revert" and "Reverting" or "Cherry Picking",
          entries = { { status = status, commit = short, subject = msg } },
        }
      end
    end
  end
end

---Bisect state from `git bisect log` and the refs/bisect refs.
---@param repo fugitive.Repo
---@param run fun(args: string[]): fugitive.ExecResult
---@return {label: string, left: string, entries: fugitive.RebaseEntry[]}?
function M.bisect_state(repo, run)
  if not vim.uv.fs_stat(repo.git_dir .. "/BISECT_LOG") then
    return nil
  end
  local entries = {}
  for _, l in ipairs(lines_of(run({ "bisect", "log" }))) do
    local status, sha, subject = l:match("^# (%a[%a-]*): %[(%x+)%]%s*(.*)$")
    if status and status ~= "first" and status ~= "possible" then
      table.insert(entries, 1, { status = status, commit = sha:sub(1, 7), subject = subject })
    end
  end
  local left = "started"
  local bad = repo:rev_parse("refs/bisect/bad")
  if bad then
    local goods = lines_of(run({ "for-each-ref", "--format=%(refname)", "refs/bisect/good-*" }))
    if #goods > 0 then
      local args = { "rev-list", "--count", bad, "--not" }
      vim.list_extend(args, goods)
      local n = lines_of(run(args))[1]
      left = n and (n .. " left to test") or left
    else
      left = "needs a good commit"
    end
  else
    left = "needs a bad commit"
  end
  return { label = "Bisecting", left = left, entries = entries }
end

---Upstream-compatible pull and push refs (s:StatusRetrieve/s:StatusRender).
---@return string pull_ref, string pull_type, string push_ref, string fetch_remote, string push_remote
local function tracking_refs(repo, branch)
  branch = branch or ""
  local fetch_remote = repo:config("branch." .. branch .. ".remote") or "origin"
  local push_remote = repo:config("branch." .. branch .. ".pushRemote")
    or repo:config("remote.pushDefault")
    or fetch_remote
  if fetch_remote ~= "." and (repo:config("remote." .. fetch_remote .. ".fetch") or "") == "" then
    fetch_remote = ""
  end
  if
    push_remote ~= "."
    and (
        repo:config("remote." .. push_remote .. ".push")
        or repo:config("remote." .. push_remote .. ".fetch")
        or ""
      )
      == ""
  then
    push_remote = ""
  end
  local merge = ""
  if fetch_remote ~= "" and branch ~= "" then
    merge = repo:config("branch." .. branch .. ".merge") or ""
  end
  local push_default = repo:config("push.default") or "simple"
  local push
  if push_default == "upstream" then
    push = merge
  elseif push_remote == "" or branch == "" then
    push = ""
  else
    push = "refs/heads/" .. branch
  end
  local pull_type = "Pull"
  if merge ~= "" then
    local rebase = repo:config("branch." .. branch .. ".rebase") or repo:config("pull.rebase") or ""
    local r = rebase:lower()
    if
      r == "true"
      or r == "yes"
      or r == "on"
      or r == "1"
      or r == "interactive"
      or r == "merges"
      or r == "preserve"
    then
      pull_type = "Rebase"
    elseif r == "false" or r == "no|off" or r == "0" or r == "" then
      pull_type = "Merge"
    end
  end
  local pull_ref = merge
  if fetch_remote ~= "." then
    pull_ref = pull_ref:gsub("^refs/heads/", "refs/remotes/" .. fetch_remote .. "/")
  end
  local push_ref = push
  if push_remote ~= "." then
    push_ref = push_ref:gsub("^refs/heads/", "refs/remotes/" .. push_remote .. "/")
  end
  return pull_ref, pull_type, push_ref, fetch_remote, push_remote
end

---Diffs of the expanded files, per section.
---Untracked files inside the untracked directories expanded with `=`.
---@param run fun(args: string[]): fugitive.ExecResult
---@param st fugitive.Status
---@param expanded table<string, boolean> section .. "\0" .. path: open (true)
---or closed (false) by the user
---@return table<string, fugitive.StatusEntry[]> directory -> files
local function untracked_children(run, st, expanded)
  local dirs = {}
  for key, open in pairs(expanded) do
    local dir = open and key:match("^Untracked%z(.+/)$")
    if dir then
      table.insert(dirs, dir)
    end
  end
  ---Expanded itself, or inside an expanded directory that git now reports
  ---in parts (after staging some of its files), unless closed since.
  local function is_expanded(path)
    if expanded["Untracked\0" .. path] == false then
      return false
    end
    for _, dir in ipairs(dirs) do
      if path:sub(1, #dir) == dir then
        return true
      end
    end
    return false
  end
  local children = {}
  for _, e in ipairs(st.untracked) do
    if e.path:match("/$") and is_expanded(e.path) then
      local res = run({ "ls-files", "--others", "--exclude-standard", "-z", "--", e.path })
      local files = {}
      for path in (res.stdout or ""):gmatch("[^%z]+") do
        table.insert(files, {
          status = "?",
          xy = "??",
          path = path,
          sub = "N...",
          submodule = false,
          kind = "untracked",
          parent = e.path,
        })
      end
      children[e.path] = files
    end
  end
  return children
end

---The paths expanded with `=` per file section, or nil when none is.
local function wanted_paths(expanded)
  local want = { Unstaged = {}, Staged = {}, Untracked = {}, Unmerged = {} }
  local any = false
  for key, open in pairs(expanded) do
    local section, path = key:match("^(%w+)%z(.*)$")
    if open and section and want[section] then
      table.insert(want[section], path)
      any = true
    end
  end
  return any and want or nil
end

---Each file section's entries by path; expanded untracked directories add
---their files.
local function entries_by_path(st, children)
  local function by_path(list)
    local m = {}
    for _, e in ipairs(list) do
      m[e.path] = e
    end
    return m
  end
  local entries = {
    Unstaged = by_path(st.unstaged),
    Staged = by_path(st.staged),
    Untracked = by_path(st.untracked),
    Unmerged = by_path(st.unmerged),
  }
  for _, files in pairs(children or {}) do
    for _, e in ipairs(files) do
      entries.Untracked[e.path] = e
    end
  end
  return entries
end

---A submodule's diff as one pseudo-hunk: its commits (--submodule=log) and,
---when its content is dirty, its own short status.
local function submodule_diff(run, base, section, p, e)
  local text = run(vim.list_extend(vim.deepcopy(base), { "--submodule=log", "--", p })).stdout
  local dirty = e.sub and (e.sub:sub(3, 3) == "M" or e.sub:sub(4, 4) == "U")
  if section == "Unstaged" and dirty then
    local inner = run({ "-C", p, "status", "--short" }).stdout or ""
    if inner ~= "" then
      text = text .. inner:gsub("[^\n]+", function(l)
        return "  " .. l
      end)
    end
  end
  return {
    path = p,
    header = {},
    hunks = { { header = "", lines = lines_of({ code = 0, stdout = text }), submodule = true } },
    binary = false,
    submodule = true,
  }
end

---Diffs of the expanded Unstaged or Staged files: one `git diff` for the
---files (renames with their old path), one per submodule.
local function tracked_diffs(run, section, paths_wanted, entries, out)
  local paths, subs = {}, {}
  for _, p in ipairs(paths_wanted) do
    local e = entries[p]
    if e and e.submodule then
      table.insert(subs, p)
    elseif e then
      table.insert(paths, p)
      if e.orig then
        table.insert(paths, e.orig)
      end
    end
  end
  local base = { "diff", "--no-ext-diff", "--no-color", "-M" }
  if section == "Staged" then
    table.insert(base, "--cached")
  end
  if #paths > 0 then
    local args = vim.list_extend(vim.deepcopy(base), { "--" })
    for _, f in ipairs(diff_mod.parse(run(vim.list_extend(args, paths)).stdout)) do
      out[f.path] = f
    end
  end
  for _, p in ipairs(subs) do
    out[p] = submodule_diff(run, base, section, p, entries[p])
  end
end

local function inline_diffs(run, st, expanded, children)
  local diffs = { Unstaged = {}, Staged = {}, Untracked = {}, Unmerged = {} }
  local want = wanted_paths(expanded)
  if not want then
    return diffs
  end
  local entries = entries_by_path(st, children)
  for _, section in ipairs({ "Unstaged", "Staged" }) do
    tracked_diffs(run, section, want[section], entries[section], diffs[section])
  end
  for _, p in ipairs(want.Untracked) do
    if entries.Untracked[p] and not p:match("/$") then
      local res = run({ "diff", "--no-ext-diff", "--no-color", "--no-index", "--", "/dev/null", p })
      local f = diff_mod.parse(res.stdout)[1]
      if f then
        f.path = p
        diffs.Untracked[p] = f
      end
    end
  end
  for _, p in ipairs(want.Unmerged) do
    if entries.Unmerged[p] then
      local f = diff_mod.parse(run({ "diff", "--no-ext-diff", "--no-color", "--", p }).stdout)[1]
      diffs.Unmerged[p] = f
    end
  end
  return diffs
end

---The status of the work tree (a bare repository has none), or the error
---text when `git status` fails.
---@return fugitive.Status?, string? error
local function read_status(repo, run)
  if not repo.worktree then
    -- bare repository: no work tree, no index status (upstream "Bare: yes")
    local st = status_mod.parse("")
    st.head = repo:head()
    st.oid = repo:rev_parse("HEAD")
    return st
  end
  local res = run(status_mod.args)
  if res.code ~= 0 then
    return nil, require("nvim-fugitive.git.exec").error_text(res)
  end
  return status_mod.parse(res.stdout)
end

---The header lines: Head, Merge/Rebase/Pull, Push, Bare, Help.
local function headers(snap, repo, t)
  local function header(key, value)
    if value and value ~= "" then
      table.insert(snap.headers, { key = key, value = value })
    end
  end
  header("Head", snap.head)
  header(t.pull_type, short_ref(t.pull_ref))
  if t.push_ref ~= t.pull_ref then
    header("Push", short_ref(t.push_ref))
  end
  if not repo.worktree then
    header("Bare", "yes")
  end
  local hints = repo:config("advice.statusHints")
  if not (hints and (falsy(hints:lower()) or hints == "no|off")) then
    header("Help", "g?")
  end
end

local function uninitialized(repo, run)
  local out = {}
  if repo.worktree and vim.uv.fs_stat(repo.worktree .. "/.gitmodules") then
    for _, l in ipairs(lines_of(run({ "submodule", "status" }))) do
      -- "-<sha> <path>" for submodules that are not initialized
      local path = l:match("^%-%x+%s+(%S+)")
      if path then
        table.insert(out, vim.trim(path))
      end
    end
  end
  return out
end

---Rebase, cherry-pick/revert, uninitialized submodules and bisect; the
---bisect's "Bisect: 5 left" goes after the Head/Merge/Push lines, before Help.
local function states(snap, repo, run, short_head)
  snap.rebasing = rebase_state(repo, short_head and #short_head or nil)
  snap.sequencing = sequencer_state(repo, run)
  snap.uninitialized = uninitialized(repo, run)
  snap.bisecting = M.bisect_state(repo, run)
  if snap.bisecting then
    local last = snap.headers[#snap.headers]
    local help = last and last.key == "Help" and table.remove(snap.headers) or nil
    table.insert(snap.headers, { key = "Bisect", value = snap.bisecting.left })
    if help then
      table.insert(snap.headers, help)
    end
  end
end

---Unpushed / Unpulled, following upstream's rules: against the push ref and
---the upstream, or any remote when neither exists.
local function unpushed_unpulled(snap, run, st, t)
  local limit = require("nvim-fugitive.config").get().summary.log_limit
  local function range_log(old, new)
    if not old or old == "" or not new or new == "" then
      return { entries = {}, overflow = false, error = 2 }
    end
    return query_log(run, old .. ".." .. new, limit)
  end
  ---`key` is the section's kind (Unpushed, Unpulled), `id` names this one
  ---section: there can be two or three of a kind, against different refs.
  local function add(key, id, label, log)
    if log and #log.entries > 0 then
      table.insert(
        snap.logs,
        { key = key, id = id, label = label, entries = log.entries, overflow = log.overflow }
      )
    end
  end
  local push_short, pull_short = short_ref(t.push_ref), short_ref(t.pull_ref)
  local head_rev = st.oid and snap.head or ""
  local unique_push = t.push_ref == t.pull_ref and "" or t.push_ref
  local unpushed_push = range_log(unique_push, head_rev)
  local unpushed_pull = st.ahead == 0 and { entries = {}, overflow = false, error = false }
    or range_log(t.pull_ref, head_rev)
  -- a push ref that does not exist at the remote: use the pull ref
  if unpushed_push.error == true then
    unpushed_push = unpushed_pull
  end
  add("Unpushed", "Unpushed:push", "Unpushed to " .. push_short, unpushed_push)
  add("Unpushed", "Unpushed:upstream", "Unpushed to " .. pull_short, unpushed_pull)
  local remotes = (t.push_remote .. t.fetch_remote) ~= ""
  if
    unpushed_push.error
    and unpushed_pull.error
    and not snap.rebasing
    and remotes
    and head_rev ~= ""
  then
    local any = query_log(run, { head_rev, "--not", "--remotes" }, limit)
    add("Unpushed", "Unpushed:any", "Unpushed to *", any)
  end
  add("Unpulled", "Unpulled:push", "Unpulled from " .. push_short, range_log(head_rev, unique_push))
  if t.pull_ref ~= "" and st.behind ~= 0 then
    local log = range_log(head_rev, t.pull_ref)
    add("Unpulled", "Unpulled:upstream", "Unpulled from " .. pull_short, log)
  end
end

---Commits expanded with `=`: their own diff.
local function commit_diffs(snap, run, expanded)
  for _, log in ipairs(snap.logs) do
    for _, e in ipairs(log.entries) do
      if expanded[log.id .. "\0" .. e.commit] and not snap.commit_diffs[e.commit] then
        local diff = run({ "show", "--format=", "--no-color", "--no-ext-diff", e.commit })
        snap.commit_diffs[e.commit] = diff_mod.parse(diff.stdout or "")
      end
    end
  end
end

---The stash list, with the diff of each stash expanded with `=`.
local function stashes(snap, run, expanded)
  for _, l in ipairs(lines_of(run({ "stash", "list", "--format=%gd%x09%gs" }))) do
    local ref, subject = l:match("^(%S+)\t(.*)$")
    if ref then
      table.insert(snap.stashes, { ref = ref, subject = subject })
      if expanded["Stash\0" .. ref] then
        local args = { "stash", "show", "-p", "--include-untracked", "--no-color", "--no-ext-diff" }
        local diff = run(vim.list_extend(args, { ref }))
        snap.stash_diffs[ref] = diff_mod.parse(diff.stdout or "")
      end
    end
  end
end

---@param repo fugitive.Repo
---@param run fun(args: string[]): fugitive.ExecResult
---@param expanded table<string, boolean> "Section\0path" keys
---@return fugitive.Snapshot
function M.gather(repo, run, expanded)
  expanded = expanded or {}
  ---@type fugitive.Snapshot
  local snap = {
    headers = {},
    logs = {},
    stashes = {},
    diffs = {},
    stash_diffs = {},
    commit_diffs = {},
    untracked_children = {},
    status = status_mod.parse(""),
    head = "",
  }
  local st, err = read_status(repo, run)
  if not st then
    snap.error, snap.head = err, "?"
    return snap
  end
  snap.status = st
  local short_head = lines_of(run({ "rev-parse", "--short", "HEAD", "--" }))[1]
  snap.head = st.head or short_head or ""
  local t = {}
  t.pull_ref, t.pull_type, t.push_ref, t.fetch_remote, t.push_remote = tracking_refs(repo, st.head)
  headers(snap, repo, t)
  states(snap, repo, run, short_head)
  snap.untracked_children = untracked_children(run, st, expanded)
  snap.diffs = inline_diffs(run, st, expanded, snap.untracked_children)
  unpushed_unpulled(snap, run, st, t)
  commit_diffs(snap, run, expanded)
  if st.stash > 0 then
    stashes(snap, run, expanded)
  end
  snap.discarded = require("nvim-fugitive.discard").session_latest(repo)
  return snap
end

return M
