-- `make coverage`, after the tests ran with FUGITIVE_COVERAGE=1: write
-- luacov's report (.tests/coverage/luacov.report.out: every line marked hit
-- or missed), print a table of files sorted by coverage, and fail when the
-- total is below the floor in .coverage-min.
--
-- Run with `nvim -l scripts/coverage.lua` from the repository root; with
-- GITHUB_STEP_SUMMARY set, the table also goes to the CI job summary.
local root = vim.fn.getcwd()
package.path = root .. "/.deps/luacov/src/?.lua;" .. package.path

-- luacov lists the files no test loaded with luafilesystem's dir and
-- attributes: the two, from vim.uv, instead of another dependency
package.preload["lfs"] = function()
  return {
    dir = function(path)
      local handle = vim.uv.fs_scandir(path)
      return function()
        return handle and vim.uv.fs_scandir_next(handle) or nil
      end
    end,
    attributes = function(path)
      local stat = vim.uv.fs_stat(path)
      return stat and { mode = stat.type } or {}
    end,
  }
end

local runner = require("luacov.runner")
local config = runner.load_config(root .. "/.luacov")
if vim.fn.filereadable(config.statsfile) == 0 then
  io.write(
    "coverage: no stats in " .. config.statsfile .. " (run the tests with FUGITIVE_COVERAGE=1)\n"
  )
  os.exit(1)
end
require("luacov.reporter").report()

-- The report ends with a summary: "file  hits  missed  coverage%" per file,
-- then a "Total" line.
-- luacov names untested files relative to the cwd but tested ones by absolute
-- path, so a tested file can show up twice: keep the entry with hits.
local by_file, total = {}, nil
local in_summary = false
for line in io.lines(config.reportfile) do
  if line:match("^Summary") then
    in_summary = true
  elseif in_summary then
    local file, hits, missed, pct = line:match("^(%S+)%s+(%d+)%s+(%d+)%s+([%d.]+)%%$")
    if file == "Total" then
      total = { hits = tonumber(hits), missed = tonumber(missed), pct = tonumber(pct) }
    elseif file then
      local tested = file:sub(1, #root + 1) == root .. "/"
      file = tested and file:sub(#root + 2) or file
      if tested or not by_file[file] then
        by_file[file] =
          { file = file, hits = tonumber(hits), missed = tonumber(missed), pct = tonumber(pct) }
      end
    end
  end
end
if not total then
  io.write("coverage: no summary in " .. config.reportfile .. "\n")
  os.exit(1)
end
local rows = {}
total = { hits = 0, missed = 0 }
for _, r in pairs(by_file) do
  table.insert(rows, r)
  total.hits, total.missed = total.hits + r.hits, total.missed + r.missed
end
total.pct = total.hits + total.missed > 0 and 100 * total.hits / (total.hits + total.missed) or 0
table.sort(rows, function(a, b)
  if a.pct ~= b.pct then
    return a.pct < b.pct
  end
  return a.file < b.file
end)

local lines = { "| File | Lines | Missed | Coverage |", "|---|---:|---:|---:|" }
for _, r in ipairs(rows) do
  table.insert(
    lines,
    string.format("| %s | %d | %d | %.1f%% |", r.file, r.hits + r.missed, r.missed, r.pct)
  )
end
table.insert(
  lines,
  string.format(
    "| **Total** | %d | %d | **%.2f%%** |",
    total.hits + total.missed,
    total.missed,
    total.pct
  )
)

local floor = tonumber((vim.fn.readfile(root .. "/.coverage-min")[1] or ""):match("[%d.]+") or "")
local verdict
if not floor then
  verdict = "coverage: .coverage-min holds no number"
elseif total.pct < floor then
  verdict =
    string.format("coverage: %.2f%% is below the floor of %s%% (.coverage-min)", total.pct, floor)
else
  verdict = string.format("coverage: %.2f%% (floor %s%%)", total.pct, floor)
end

io.write(table.concat(lines, "\n") .. "\n\n" .. verdict .. "\n")
io.write("line by line: " .. config.reportfile .. "\n")
if vim.env.GITHUB_STEP_SUMMARY and vim.env.GITHUB_STEP_SUMMARY ~= "" then
  local f = io.open(vim.env.GITHUB_STEP_SUMMARY, "a")
  if f then
    f:write("## Coverage\n\n" .. table.concat(lines, "\n") .. "\n\n" .. verdict .. "\n")
    f:close()
  end
end
os.exit((floor and total.pct >= floor) and 0 or 1)
