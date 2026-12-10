---@mod nvim-fugitive.animation Whether git is changing a repository right now.
---
---While a rebase, merge or similar runs, the summary would show each state it
---passes through: an animation. A repository counts as animating while one of
---fugitive's own commands that change it runs (unless git waits in
---fugitive's editor), while filesystem events keep arriving less than
---`watch.settle_quiet` ms apart (a command run outside Neovim), or while
---`index.lock` exists. Going from one state to the other fires
---`User FugitiveAnimationStart` / `User FugitiveAnimationEnd` with
---`{git_dir}`.

local uv = vim.uv
local M = {}

---@class fugitive.AnimationState
---@field commands integer fugitive's running commands that change the repo
---@field own integer all of fugitive's running commands in the repo
---@field own_ended integer? uv.now() when the last of them ended
---@field editing integer editor requests git is waiting on
---@field quiet uv.uv_timer_t? running while fs events keep arriving
---@field lock_check uv.uv_timer_t? polls index.lock once nothing else holds the animation
---@field shown boolean the Start event fired, the End one not yet

---@type table<string, fugitive.AnimationState>
M._repos = {}

-- subcommands that change the repository as they run
local changing = {
  am = true,
  apply = true,
  checkout = true,
  bisect = true,
  ["cherry-pick"] = true,
  commit = true,
  merge = true,
  pull = true,
  rebase = true,
  reset = true,
  restore = true,
  revert = true,
  stash = true,
  switch = true,
}

---@param git_dir string
---@return fugitive.AnimationState
local function state(git_dir)
  local s = M._repos[git_dir]
  if not s then
    s = { commands = 0, own = 0, editing = 0, shown = false }
    M._repos[git_dir] = s
  end
  return s
end

local function quiet_ms()
  return require("nvim-fugitive.config").get().watch.settle_quiet
end

---@param s fugitive.AnimationState
---@return boolean
local function quiet_running(s)
  return s.quiet ~= nil and s.quiet:is_active() == true
end

---Is git changing the repository of `git_dir` right now?
---@param git_dir string?
---@return boolean
function M.active(git_dir)
  local s = git_dir and M._repos[git_dir]
  if not s then
    return false
  end
  if s.commands > 0 and s.editing == 0 then
    return true
  end
  if quiet_running(s) then
    return true
  end
  return s.editing == 0 and uv.fs_stat(git_dir .. "/index.lock") ~= nil
end

local function fire(pattern, git_dir)
  vim.api.nvim_exec_autocmds("User", {
    pattern = pattern,
    modeline = false,
    data = { git_dir = git_dir },
  })
end

---Fire Start/End when the state changed since the last call.
---@param git_dir string
function M.update(git_dir)
  local s = state(git_dir)
  local now = M.active(git_dir)
  if now == s.shown then
    if now and s.commands == 0 and not quiet_running(s) then
      M._poll_lock(git_dir)
    end
    return
  end
  s.shown = now
  if now then
    fire("FugitiveAnimationStart", git_dir)
    if s.commands == 0 and not quiet_running(s) then
      M._poll_lock(git_dir)
    end
  else
    fire("FugitiveAnimationEnd", git_dir)
  end
end

---Held only by index.lock: check again until it goes away.
---@param git_dir string
function M._poll_lock(git_dir)
  local s = state(git_dir)
  if s.lock_check and s.lock_check:is_active() then
    return
  end
  s.lock_check = s.lock_check or uv.new_timer()
  s.lock_check:start(quiet_ms(), 0, function()
    vim.schedule(function()
      M.update(git_dir)
    end)
  end)
end

-- subcommands that only read (fugitive runs git with --no-optional-locks, so
-- not even status writes the index): no echo for the watcher to ignore
local reading = {
  blame = true,
  ["cat-file"] = true,
  ["check-ignore"] = true,
  describe = true,
  diff = true,
  ["diff-files"] = true,
  ["diff-index"] = true,
  ["diff-tree"] = true,
  ["for-each-ref"] = true,
  grep = true,
  log = true,
  ["ls-files"] = true,
  ["ls-remote"] = true,
  ["ls-tree"] = true,
  ["merge-base"] = true,
  ["name-rev"] = true,
  reflog = true,
  ["rev-list"] = true,
  ["rev-parse"] = true,
  show = true,
  ["show-ref"] = true,
  status = true,
  ["symbolic-ref"] = true,
  var = true,
  version = true,
}

---Does `args` only read the repo?
---@param args string[]
---@return boolean
function M.reads(args)
  local sub = require("nvim-fugitive.cmd.argv").parse(args).sub
  return sub ~= nil and reading[sub] == true
end

---@param args string[]
---@return boolean
function M.changes_repo(args)
  local p = require("nvim-fugitive.cmd.argv").parse(args)
  if p.sub == "stash" and (p.rest[1] == "list" or p.rest[1] == "show") then
    return false
  end
  return p.sub ~= nil and changing[p.sub] == true
end

-- plumbing that writes the index or refs, besides the commands above
local writing = {
  add = true,
  mv = true,
  ["read-tree"] = true,
  rm = true,
  ["update-index"] = true,
  ["update-ref"] = true,
}

---Does `args` write to the repo (its echo is fugitive's own)?
---@param args string[]
---@return boolean
function M.writes(args)
  local sub = require("nvim-fugitive.cmd.argv").parse(args).sub
  return M.changes_repo(args) or (sub ~= nil and writing[sub] == true)
end

---One of fugitive's commands starts; `changes` (see changes_repo): one
---that animates the repo while it runs. What the watcher sees meanwhile is
---its own doing either way.
---@param git_dir string
---@param changes boolean
function M.begin(git_dir, changes)
  local s = state(git_dir)
  s.own = s.own + 1
  if changes then
    s.commands = s.commands + 1
  end
  M.update(git_dir)
end

---... and has finished.
---@param git_dir string
---@param changes boolean as given to begin
function M.finish(git_dir, changes)
  local s = state(git_dir)
  s.own = math.max(0, s.own - 1)
  s.own_ended = uv.now()
  if changes then
    s.commands = math.max(0, s.commands - 1)
  end
  -- what the watcher saw meanwhile was this command's own doing (a read,
  -- like the summary's own status, leaves someone else's animation running)
  if changes and s.commands == 0 and s.quiet then
    s.quiet:stop()
  end
  M.update(git_dir)
end

---A synchronous command of fugitive's just ran: what the watcher sees next
---is its echo.
---@param git_dir string
function M.ran(git_dir)
  -- the loop's clock stood still while the command blocked
  uv.update_time()
  state(git_dir).own_ended = uv.now()
end

---One of fugitive's commands starts in `repo` (begin), unless it only
---reads. Returns what to call when it has ended (finish), once.
---@param repo fugitive.Repo?
---@param args string[]
---@return fun()
function M.track(repo, args)
  if not repo or M.reads(args) then
    return function() end
  end
  local git_dir, changes = repo.git_dir, M.changes_repo(args)
  M.begin(git_dir, changes)
  local done = false
  return function()
    if not done then
      done = true
      M.finish(git_dir, changes)
    end
  end
end

---The watcher saw a change: the animation lasts until it has been quiet for
---`watch.settle_quiet` ms.
---@param git_dir string
function M.activity(git_dir)
  local s = state(git_dir)
  -- fugitive's own command, or the echo of one that just ended (its
  -- refresh rewriting the index): its own writes, not someone else's
  uv.update_time()
  if s.own > 0 or (s.own_ended and uv.now() - s.own_ended < quiet_ms()) then
    return
  end
  s.quiet = s.quiet or uv.new_timer()
  s.quiet:stop()
  s.quiet:start(quiet_ms(), 0, function()
    vim.schedule(function()
      M.update(git_dir)
    end)
  end)
  M.update(git_dir)
end

---git waits for the user in fugitive's editor: not an animation meanwhile.
---@param git_dir string
function M.pause(git_dir)
  local s = state(git_dir)
  s.editing = s.editing + 1
  M.update(git_dir)
end

---... and goes on.
---@param git_dir string
function M.resume(git_dir)
  local s = state(git_dir)
  s.editing = math.max(0, s.editing - 1)
  M.update(git_dir)
end

---Stop the timers (VimLeavePre, tests).
function M.reset()
  for _, s in pairs(M._repos) do
    for _, t in ipairs({ s.quiet, s.lock_check }) do
      if t and not t:is_closing() then
        t:stop()
        t:close()
      end
    end
  end
  M._repos = {}
end

return M
