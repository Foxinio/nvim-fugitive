---@mod nvim-fugitive.git.status `git status --porcelain=v2 -z --branch --show-stash` parser.

local M = {}

---Arguments for the status call this parser understands.
M.args = { "status", "--porcelain=v2", "-z", "--branch", "--show-stash" }

---@class fugitive.StatusEntry
---@field status string one-letter status shown in its section
---@field xy string the raw XY field ("." = unmodified)
---@field path string repo-relative path
---@field orig? string original path for renames/copies
---@field sub string submodule field ("N..." or "S<c><m><u>")
---@field submodule boolean
---@field mode_head? string
---@field mode_index? string
---@field mode_worktree? string
---@field kind "ordinary"|"rename"|"unmerged"|"untracked"|"ignored"
---@field parent? string the untracked directory listing this file (summary)

---@class fugitive.Status
---@field oid string? commit id, nil for an unborn branch
---@field head string? branch name, nil when detached
---@field upstream string?
---@field ahead integer?
---@field behind integer?
---@field stash integer
---@field untracked fugitive.StatusEntry[]
---@field unstaged fugitive.StatusEntry[]
---@field staged fugitive.StatusEntry[]
---@field unmerged fugitive.StatusEntry[]
---@field ignored fugitive.StatusEntry[]

---The space-separated fields of a record after its type, and the rest
---(the path).
local function fields_of(rec, n)
  local fields, pos = {}, 3
  for _ = 1, n do
    local s, e = rec:find(" ", pos, true)
    table.insert(fields, rec:sub(pos, s - 1))
    pos = e + 1
  end
  return fields, rec:sub(pos)
end

---A `# key value` header record.
local function parse_header(st, rec)
  local key, value = rec:match("^# (%S+) (.*)$")
  if key == "branch.oid" then
    st.oid = value ~= "(initial)" and value or nil
  elseif key == "branch.head" then
    st.head = value ~= "(detached)" and value or nil
  elseif key == "branch.upstream" then
    st.upstream = value
  elseif key == "branch.ab" then
    local a, b = value:match("^%+(%d+) %-(%d+)$")
    st.ahead, st.behind = tonumber(a), tonumber(b)
  elseif key == "stash" then
    st.stash = tonumber(value) or 0
  end
end

---An ordinary (1) or renamed (2) entry, into the staged and unstaged sides
---it changes:
---1 XY sub mH mI mW hH hI path
---2 XY sub mH mI mW hH hI Xscore path NUL origPath
local function parse_changed(st, t, rec, orig)
  local fields, path = fields_of(rec, t == "1" and 7 or 8)
  local xy, sub = fields[1], fields[2]
  local entry = {
    xy = xy,
    path = path,
    orig = orig,
    sub = sub,
    submodule = sub:sub(1, 1) == "S",
    mode_head = fields[3],
    mode_index = fields[4],
    mode_worktree = fields[5],
    kind = t == "1" and "ordinary" or "rename",
  }
  local x, y = xy:sub(1, 1), xy:sub(2, 2)
  if x ~= "." then
    table.insert(st.staged, vim.tbl_extend("force", entry, { status = x }))
  end
  if y ~= "." then
    -- the work tree side of a rename has no "orig"; submodules show
    -- M for a moved commit and ? for dirty content, like upstream
    local status = y
    local flag = sub:match("^S%.*([CMU])")
    if flag then
      status = ({ C = "M", M = "?", U = "?" })[flag]
    end
    table.insert(st.unstaged, vim.tbl_extend("force", entry, { status = status, orig = nil }))
  end
end

---An unmerged entry: u XY sub m1 m2 m3 mW h1 h2 h3 path
local function parse_unmerged(st, rec)
  local fields, path = fields_of(rec, 9)
  table.insert(st.unmerged, {
    status = "U",
    xy = fields[1],
    path = path,
    sub = fields[2],
    submodule = fields[2]:sub(1, 1) == "S",
    mode_worktree = fields[6],
    kind = "unmerged",
  })
end

---An untracked (?) or ignored (!) path.
local function parse_other(st, t, rec)
  local untracked = t == "?"
  table.insert(untracked and st.untracked or st.ignored, {
    status = t,
    xy = t .. t,
    path = rec:sub(3),
    sub = "N...",
    submodule = false,
    kind = untracked and "untracked" or "ignored",
  })
end

---@param out string raw NUL separated output
---@return fugitive.Status
function M.parse(out)
  ---@type fugitive.Status
  local st = { stash = 0, untracked = {}, unstaged = {}, staged = {}, unmerged = {}, ignored = {} }
  local records = vim.split(out, "\0", { plain = true })
  local i = 1
  while i <= #records do
    local rec = records[i]
    local t = rec:sub(1, 1)
    if t == "#" then
      parse_header(st, rec)
    elseif t == "1" or t == "2" then
      local orig
      if t == "2" then
        i = i + 1
        orig = records[i]
      end
      parse_changed(st, t, rec, orig)
    elseif t == "u" then
      parse_unmerged(st, rec)
    elseif t == "?" or t == "!" then
      parse_other(st, t, rec)
    end
    i = i + 1
  end
  return st
end

---How an unmerged XY code reads (for messages).
M.unmerged_names = {
  DD = "both deleted",
  AU = "added by us",
  UD = "deleted by them",
  UA = "added by them",
  DU = "deleted by us",
  AA = "both added",
  UU = "both modified",
}

---Display text of an entry: "<status> <path>" (renames as "old -> new").
---@param e fugitive.StatusEntry
---@return string
function M.format(e)
  if e.orig then
    return e.status .. " " .. e.orig .. " -> " .. e.path
  end
  return e.status .. " " .. e.path
end

return M
