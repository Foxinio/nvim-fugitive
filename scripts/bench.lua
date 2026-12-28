-- `make bench`: is the plugin more expensive in a big repository than at
-- BENCH_BASE? Runs tests/large/scenario.lua on both, on this machine, and
-- compares each step (tests/large/measure.lua says how it is measured).
--
-- Run with `nvim -l scripts/bench.lua` from the repository root; with
-- GITHUB_STEP_SUMMARY set, the table also goes to the CI job summary. A step fails
-- when, compared with the base, it
--   - starts more git processes;
--   - runs over 15% more Lua instructions (and over 100,000 more);
--   - takes over 1.5 times as long (and over 100 ms longer), with every one of
--     its runs slower than every run of the base.
-- The first two are counts, so a slow or busy machine doesn't change them.
-- Time does vary there, by 20% and more between two runs of the same code:
-- the runs of the two alternate, and only a slowdown far outside that counts.
local root = vim.fn.getcwd()
local out = root .. "/.tests/bench"

local COUNT_RUNS = 2
local TIME_RUNS = 5
local LUA_RATIO, LUA_MIN = 1.15, 100 -- thousands of instructions
local MS_RATIO, MS_MIN = 1.5, 100

---The scenario's steps in order, from a run's report.
local names = {}

local function die(msg)
  print("bench: " .. msg)
  os.exit(1)
end

local function git(...)
  local res = vim.system({ "git", ... }, { text = true }):wait()
  if res.code ~= 0 then
    die("git " .. table.concat({ ... }, " ") .. ": " .. res.stderr)
  end
  return vim.trim(res.stdout)
end

---Check the base out next to the reports.
local function checkout(ref)
  local dir = out .. "/base"
  vim.fn.delete(out, "rf")
  vim.fn.mkdir(out, "p")
  git("worktree", "prune")
  git("worktree", "add", "--detach", dir, ref)
  return dir
end

---Start one run of the scenario with the plugin at `plugin`.
---@return fun(): table steps waits for it
local function start(plugin, name, count)
  local file = string.format("%s/%s.json", out, name)
  local cmd = { vim.v.progpath, "--headless", "--noplugin", "-u", "tests/minimal_init.lua" }
  vim.list_extend(cmd, { "-c", "luafile tests/large/measure.lua" })
  local env =
    { FUGITIVE_TEST_PLUGIN = plugin, BENCH_OUT = file, BENCH_COUNT = count and "1" or "0" }
  local job = vim.system(cmd, { cwd = root, env = env, text = true, timeout = 300000 })
  return function()
    local res = job:wait()
    if not vim.uv.fs_stat(file) then
      die(string.format("%s: exit %d\n%s", name, res.code, res.stderr))
    end
    local report = vim.json.decode(table.concat(vim.fn.readfile(file), "\n"))
    -- the base may lack what a changed scenario needs: compare up to there
    if report.error and plugin == root then
      die(name .. ": " .. report.error)
    elseif report.error then
      print("bench: the base stops early: " .. report.error)
    end
    names = report.names
    return report.steps
  end
end

---All runs: { base = {counted = {steps…}, timed = {steps…}}, head = … }
local function measure(plugins)
  local runs = { base = { counted = {}, timed = {} }, head = { counted = {}, timed = {} } }
  for i = 1, COUNT_RUNS do
    -- counts don't mind company: both at once
    local base = start(plugins.base, "count-base-" .. i, true)
    local head = start(plugins.head, "count-head-" .. i, true)
    table.insert(runs.base.counted, base())
    table.insert(runs.head.counted, head())
  end
  for i = 1, TIME_RUNS do
    -- who goes first alternates too
    for _, side in ipairs(i % 2 == 1 and { "base", "head" } or { "head", "base" }) do
      table.insert(runs[side].timed, start(plugins[side], "time-" .. side .. "-" .. i)())
    end
  end
  return runs
end

---One step's `key` in each run, sorted; nil when a run did not get to it.
local function values(steps, name, key)
  local list = {}
  for _, s in ipairs(steps) do
    if not s[name] then
      return nil
    end
    table.insert(list, s[name][key])
  end
  table.sort(list)
  return list
end

---The least counted (waiting adds a little) and the middle of the times.
local function summarize(run, name)
  local lua = values(run.counted, name, "lua")
  local ms = values(run.timed, name, "ms")
  if not lua or not ms then
    return nil
  end
  return {
    git = values(run.counted, name, "git")[1],
    lua = lua[1],
    ms = ms[math.ceil(#ms / 2)],
    fastest = ms[1],
    slowest = ms[#ms],
  }
end

---What got worse in a step, in words.
local function regressions(base, head)
  local worse = {}
  if head.git > base.git then
    table.insert(worse, "more git processes")
  end
  if head.lua > base.lua * LUA_RATIO and head.lua - base.lua > LUA_MIN then
    table.insert(worse, "more Lua work")
  end
  local slower = head.ms > base.ms * MS_RATIO and head.ms - base.ms > MS_MIN
  if slower and head.fastest > base.slowest then
    table.insert(worse, "slower")
  end
  return worse
end

local function row(name, base, head)
  if not base then
    return string.format("| %s | | | | not in the base |", name), false
  end
  local worse = regressions(base, head)
  local function change(b, h)
    return string.format("%+.0f%%", (h / b - 1) * 100)
  end
  local cells = {
    name,
    string.format("%d → %d", base.git, head.git),
    string.format("%d → %d (%s)", base.lua, head.lua, change(base.lua, head.lua)),
    string.format("%.0f → %.0f (%s)", base.ms, head.ms, change(base.ms, head.ms)),
    #worse > 0 and "**" .. table.concat(worse, ", ") .. "**" or "ok",
  }
  return "| " .. table.concat(cells, " | ") .. " |", #worse > 0
end

local function table_of(runs, base_name)
  local lines = {
    "## Large repository: cost against " .. base_name,
    "",
    "| step | git processes | Lua instructions (thousands) | time (ms, median) | |",
    "| --- | --- | --- | --- | --- |",
  }
  local failed = false
  for _, step in ipairs(names) do
    local head = summarize(runs.head, step)
    local line, bad = row(step, summarize(runs.base, step), head)
    table.insert(lines, line)
    failed = failed or bad
  end
  return lines, failed
end

local ref = vim.env.BENCH_BASE or "origin/main"
local runs = measure({ base = checkout(ref), head = root })
local lines, failed = table_of(runs, git("log", "-1", "--format=`%h` (%s)", ref))
vim.fn.writefile(lines, out .. "/report.md")
print(table.concat(lines, "\n"))
if vim.env.GITHUB_STEP_SUMMARY then
  vim.fn.writefile(lines, vim.env.GITHUB_STEP_SUMMARY, "a")
end
git("worktree", "remove", "--force", out .. "/base")
os.exit(failed and 1 or 0)
