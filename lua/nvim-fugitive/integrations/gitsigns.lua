---@mod nvim-fugitive.integrations.gitsigns Optional gitsigns.nvim accelerator (§5.5).
---
---When gitsigns is present we reuse its hunk data for work-tree hunk
---navigation/staging and refresh it after our mutating operations. Without
---it the same actions use our own hunks (nvim-fugitive.hunks).
---
---`integrations.gitsigns = { delegate = { "diff", "blame" } }` also hands
---those `:Git` subcommands to gitsigns (M.try).

local M = {}

---Subcommands that can be delegated.
M.delegatable = { diff = true, blame = true }

---@return boolean
local function enabled()
  return require("nvim-fugitive.config").get().integrations.gitsigns ~= false
end

---@return table?
function M.get()
  if not enabled() then
    return nil
  end
  -- a failed require can leave a non-table sentinel in package.loaded
  local loaded = package.loaded["gitsigns"]
  if type(loaded) == "table" then
    return loaded
  end
  -- only use gitsigns if the user has it; never force-load at startup
  local ok, gs = pcall(require, "gitsigns")
  return ok and type(gs) == "table" and gs or nil
end

---Refresh gitsigns after a mutation (no-op without gitsigns).
function M.refresh()
  local gs = package.loaded["gitsigns"]
  if type(gs) ~= "table" or not enabled() then
    return
  end
  if gs.refresh then
    pcall(gs.refresh)
  end
end

-- Without gitsigns the built-in hunks (lua/nvim-fugitive/hunks.lua) take
-- over: same actions, computed against the index on demand.

---Delegated work-tree hunk actions.
M.actions = {
  next_hunk = function()
    if vim.wo.diff then
      return vim.cmd("normal! " .. vim.v.count1 .. "]c")
    end
    local gs = M.get()
    if gs and gs.nav_hunk then
      return gs.nav_hunk("next")
    end
    require("nvim-fugitive.hunks").jump(1)
  end,
  prev_hunk = function()
    if vim.wo.diff then
      return vim.cmd("normal! " .. vim.v.count1 .. "[c")
    end
    local gs = M.get()
    if gs and gs.nav_hunk then
      return gs.nav_hunk("prev")
    end
    require("nvim-fugitive.hunks").jump(-1)
  end,
  stage_hunk = function()
    local gs = M.get()
    if gs and gs.stage_hunk then
      return gs.stage_hunk()
    end
    require("nvim-fugitive.hunks").stage()
  end,
  reset_hunk = function()
    local gs = M.get()
    if gs and gs.reset_hunk then
      return gs.reset_hunk()
    end
    require("nvim-fugitive.hunks").reset()
  end,
}

---The subcommands `integrations.gitsigns.delegate` lists.
---@return string[]
function M.delegates()
  local gs = require("nvim-fugitive.config").get().integrations.gitsigns
  return type(gs) == "table" and gs.delegate or {}
end

---@param sub string
---@return boolean
function M.delegated(sub)
  return vim.tbl_contains(M.delegates(), sub)
end

---Is `rev` (or both sides of `A..B`) a commit?
local function is_rev(repo, rev)
  if rev:find("...", 1, true) then
    return false
  end
  for _, side in ipairs(vim.split(rev, "..", { plain = true })) do
    local name = side == "" and "HEAD" or side
    if repo:sync({ "rev-parse", "--verify", "-q", name .. "^{commit}" }).code ~= 0 then
      return false
    end
  end
  return true
end

---`git diff` arguments as gitsigns.diff's; nil when they don't translate.
---@return {[1]: string?, [2]: string[], [3]: table}?
local function diff_args(repo, rest)
  local opts, revs, paths = {}, {}, {}
  local i = 1
  while i <= #rest and rest[i] ~= "--" do
    local a = rest[i]
    if a == "--unified" then
      opts.diff = "unified"
    elseif a:match("^%-%-diff=") then
      opts.diff = a:match("^%-%-diff=(.*)$")
    elseif a:sub(1, 1) == "-" then
      return nil -- --stat, --cached, --word-diff, …: git's own output
    else
      table.insert(revs, a)
    end
    i = i + 1
  end
  for j = i + 1, #rest do
    table.insert(paths, rest[j])
  end
  if #revs > 1 or (revs[1] and not is_rev(repo, revs[1])) then
    return nil
  end
  return { revs[1], paths, opts }
end

---The current file, as `git blame` would name it.
local function blame_args(repo, rest)
  if #rest == 0 then
    return true
  end
  local name = vim.api.nvim_buf_get_name(0)
  local only = rest[1] == "--" and rest[3] == nil and rest[2] or (#rest == 1 and rest[1])
  return only and name ~= "" and repo:rel(name) == only or false
end

local warned = {}

local function report(err)
  if err then
    require("nvim-fugitive.ui.notify").error("gitsigns: " .. tostring(err))
  end
end

---Run `:Git {args}` through gitsigns when the subcommand is delegated and
---its arguments translate; false leaves it to fugitive.
---@param repo fugitive.Repo
---@param args string[] expanded words, subcommand first
---@return boolean handled
function M.try(repo, args)
  local sub = args[1]
  if not sub or not M.delegatable[sub] then
    local alias = require("nvim-fugitive.cmd.git").alias_resolver(repo)(sub or "")
    if not alias or not alias[1] or not M.delegatable[alias[1]] then
      return false
    end
    args = vim.list_extend(vim.deepcopy(alias), vim.list_slice(args, 2))
    sub = args[1]
  end
  if not M.delegated(sub) then
    return false
  end
  local gs = M.get()
  if not gs or not gs[sub] then
    if not warned[sub] then
      warned[sub] = true
      require("nvim-fugitive.ui.notify").warn(
        string.format(
          "integrations.gitsigns.delegate lists %s, but gitsigns.nvim is not installed: using fugitive's %s",
          sub,
          sub
        )
      )
    end
    return false
  end
  local rest = vim.list_slice(args, 2)
  if sub == "diff" then
    local d = diff_args(repo, rest)
    if not d then
      return false
    end
    gs.diff(d[1], d[2], d[3], report)
    return true
  end
  if not blame_args(repo, rest) then
    return false
  end
  gs.blame({}, report)
  return true
end

---Forget the one-time warnings (tests).
function M._reset_warnings()
  warned = {}
end

return M
