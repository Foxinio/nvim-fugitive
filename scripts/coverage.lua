-- `make coverage`, after the tests ran with FUGITIVE_COVERAGE=1: write
-- luacov's report (.tests/coverage/luacov.report.out: every line marked hit
-- or missed), print a table of files sorted by coverage, and fail when the
-- total is below the floor in .coverage-min.
--
-- Run with `nvim -l scripts/coverage.lua` from the repository root; with
-- GITHUB_STEP_SUMMARY set, the table also goes to the CI job summary.
--
-- With COVERAGE_BASE set (a git revision, e.g. origin/main) it also writes
-- .tests/coverage/comment.md: total coverage and coverage of the lines changed
-- since COVERAGE_BASE, for all files and per changed file. CI posts it on the
-- PR.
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
-- the default report, also noting each code line's status: true hit, false missed
local reporter = require("luacov.reporter")
local status = {} ---@type table<string, table<integer, boolean>>
local function rel(file)
  return file:sub(1, #root + 1) == root .. "/" and file:sub(#root + 2) or file
end
local function mark(file, lineno, hit)
  local f = rel(file)
  status[f] = status[f] or {}
  status[f][lineno] = hit
end
local Recorder = setmetatable({}, reporter.DefaultReporter)
Recorder.__index = Recorder
function Recorder:on_hit_line(file, lineno, ...)
  mark(file, lineno, true)
  return reporter.DefaultReporter.on_hit_line(self, file, lineno, ...)
end
function Recorder:on_mis_line(file, lineno, ...)
  mark(file, lineno, false)
  return reporter.DefaultReporter.on_mis_line(self, file, lineno, ...)
end
reporter.report(Recorder)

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
      local tested = file ~= rel(file)
      file = rel(file)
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

-- Coverage of the changes: the lines each file has new since COVERAGE_BASE,
-- read from `git diff -U0` hunk headers (@@ -a,b +c,d @@: d lines from c).
local base = vim.env.COVERAGE_BASE
if base and base ~= "" then
  local diff = vim
    .system({
      "git",
      "diff",
      "-U0",
      "--no-renames",
      "--no-color",
      base .. "...HEAD",
      "--",
      "lua",
      "plugin",
      "ftplugin",
    }, { text = true })
    :wait()
  if diff.code ~= 0 then
    io.write("coverage: git diff against " .. base .. " failed: " .. (diff.stderr or "") .. "\n")
    os.exit(1)
  end
  local changed, order, file = {}, {}, nil
  for l in vim.gsplit(diff.stdout, "\n", { plain = true }) do
    local path = l:match("^%+%+%+ b/(.+)$")
    if path then
      file = path:match("%.lua$") and path or nil
      if file and not changed[file] then
        changed[file] = {}
        table.insert(order, file)
      end
    elseif l:match("^%+%+%+ /dev/null") then
      file = nil -- deleted
    elseif file then
      local start, count = l:match("^@@ %-%S+ %+(%d+),?(%d*) @@")
      if start then
        start, count = tonumber(start), count == "" and 1 or tonumber(count)
        for n = start, start + count - 1 do
          changed[file][n] = true
        end
      end
    end
  end
  table.sort(order)

  local function pct(hit, all)
    return all > 0 and string.format("%.1f%%", 100 * hit / all) or "–"
  end
  local function changes(hit, all)
    return all > 0 and string.format("%s (%d/%d)", pct(hit, all), hit, all) or "–"
  end
  local out, all_hit, all_code = {}, 0, 0
  for _, f in ipairs(order) do
    local hit, code = 0, 0
    for n in pairs(changed[f]) do
      local st = (status[f] or {})[n]
      if st ~= nil then
        code = code + 1
        hit = hit + (st and 1 or 0)
      end
    end
    all_hit, all_code = all_hit + hit, all_code + code
    local r = by_file[f]
    table.insert(
      out,
      string.format(
        "| `%s` | %s | %s |",
        f,
        r and pct(r.hits, r.hits + r.missed) or "–",
        changes(hit, code)
      )
    )
  end
  local body = {
    "<!-- nvim-fugitive-coverage -->",
    "## Coverage",
    "",
    "| | Total coverage | Coverage of changes |",
    "|---|---:|---:|",
    string.format(
      "| **All files** | **%s** | **%s** |",
      pct(total.hits, total.hits + total.missed),
      changes(all_hit, all_code)
    ),
  }
  vim.list_extend(body, out)
  table.insert(body, "")
  table.insert(body, (verdict:gsub("^coverage: ", "")))
  if #order == 0 then
    table.insert(body, "")
    table.insert(body, "No changes to `lua/`, `plugin/` or `ftplugin/`.")
  end
  if vim.env.GITHUB_RUN_ID then
    table.insert(body, "")
    table.insert(
      body,
      string.format(
        "Every file and the line-by-line report: [CI run](%s/%s/actions/runs/%s).",
        vim.env.GITHUB_SERVER_URL,
        vim.env.GITHUB_REPOSITORY,
        vim.env.GITHUB_RUN_ID
      )
    )
  end
  local commentfile = vim.fs.dirname(config.reportfile) .. "/comment.md"
  vim.fn.writefile(body, commentfile)
  io.write("PR comment: " .. commentfile .. "\n")
end

os.exit((floor and total.pct >= floor) and 0 or 1)
