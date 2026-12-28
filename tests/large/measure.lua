-- One measured run of the scenario, started by scripts/bench.lua in a Neovim
-- of its own. Writes the step names in order and
-- {step -> {git, lua, ms}} as JSON to $BENCH_OUT:
--   git  processes started
--   lua  thousands of Lua VM instructions run, with $BENCH_COUNT only: the
--        JIT is off then, so that they can all be counted
--   ms   wall-clock time
_G.assert = require("luassert") -- as in a spec
local scenario = require("large.scenario")

-- the filesystem watcher refreshes the summary whenever the machine gets to
-- it, and an animation redraws by the clock: neither is the same twice
require("nvim-fugitive.config").set({
  watch = { enabled = false },
  summary = { animation = "none" },
})

local git, lua = 0, 0

local system = vim.system
vim.system = function(...)
  git = git + 1
  return system(...)
end

if vim.env.BENCH_COUNT == "1" then
  jit.off()
  jit.flush()
  debug.sethook(function()
    lua = lua + 1
  end, "", 1000)
end

local function measure(step, repo)
  collectgarbage()
  local git0, lua0, start = git, lua, vim.uv.hrtime()
  step.run(repo)
  local result = { git = git - git0, lua = lua - lua0, ms = (vim.uv.hrtime() - start) / 1e6 }
  step.check(repo)
  return result
end

local results = {}
local ok, err = xpcall(function()
  local repo = scenario.prepare(assert(vim.env.LARGE_REPO, "LARGE_REPO is not set"))
  for _, step in ipairs(scenario.steps) do
    results[step.name] = measure(step, repo)
  end
end, debug.traceback)
local names = vim.tbl_map(function(step)
  return step.name
end, scenario.steps)
local report = { names = names, steps = results, error = not ok and err or nil }
vim.fn.writefile({ vim.json.encode(report) }, vim.env.BENCH_OUT)
vim.cmd(ok and "qa!" or "cq")
