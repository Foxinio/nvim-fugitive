-- `make coverage`, after the tests ran with FUGITIVE_COVERAGE=1: write
-- luacov's report (.tests/coverage/luacov.report.out: every line marked hit
-- or missed), print a table of files sorted by coverage, and fail when the
-- total, a file or the changed lines are below their floor in .coverage-min.lua.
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

-- Floors (.coverage-min.lua): the total, each file (whole percent), and the
-- code lines a PR changes (in all and in each file). COVERAGE_RAISE=1 raises them once all pass.
local floors_file = root .. "/.coverage-min.lua"
local ok_floors, floors = pcall(dofile, floors_file)
if not ok_floors or type(floors) ~= "table" then
  io.write("coverage: cannot read " .. floors_file .. ": " .. tostring(floors) .. "\n")
  os.exit(1)
end
floors.files = floors.files or {}
local failures, below = {}, {}
if floors.total and total.pct < floors.total then
  table.insert(failures, string.format("total %.2f%% < %s%%", total.pct, floors.total))
end
for _, r in ipairs(rows) do
  local floor = floors.files[r.file]
  -- coverage of the same code moves by a few tenths between runs (timing
  -- dependent paths): a whole-percent floor allows half a point under it
  if floor and r.pct < floor - 0.5 then
    below[r.file] = floor
    table.insert(failures, string.format("%s %.1f%% < %s%%", r.file, r.pct, floor))
  end
end
local change_hit, change_code -- with COVERAGE_BASE: the changed code lines
local file_changes = {} -- with COVERAGE_BASE: {file, hit, code} per changed file
local comment, verdict_at -- with COVERAGE_BASE: the PR comment, its verdict line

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
    table.insert(file_changes, { file = f, hit = hit, code = code })
    local short = floors.changes and code > 0 and 100 * hit / code < floors.changes
    local r = by_file[f]
    table.insert(
      out,
      string.format(
        "| `%s` | %s | %s |",
        f,
        r and (pct(r.hits, r.hits + r.missed) .. (below[f] and " ✗" or "")) or "–",
        changes(hit, code) .. (short and " ✗" or "")
      )
    )
  end
  change_hit, change_code = all_hit, all_code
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
  table.insert(body, "") -- the verdict, once every floor is checked
  verdict_at = #body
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
  comment = body
end

if change_code and change_code > 0 and floors.changes then
  local p = 100 * change_hit / change_code
  if p < floors.changes then
    table.insert(failures, string.format("changes %.1f%% < %s%%", p, floors.changes))
  end
  for _, c in ipairs(file_changes) do
    if c.code > 0 and 100 * c.hit / c.code < floors.changes then
      table.insert(
        failures,
        string.format("changes in %s %.1f%% < %s%%", c.file, 100 * c.hit / c.code, floors.changes)
      )
    end
  end
end
local pass = #failures == 0
local verdict = pass
    and string.format(
      "coverage: %.2f%% (floors: total %s%%, each file, changed lines %s%% in all and in each file)",
      total.pct,
      floors.total or "–",
      floors.changes or "–"
    )
  or "coverage: below the floor (.coverage-min.lua):\n- " .. table.concat(failures, "\n- ")

io.write(table.concat(lines, "\n") .. "\n\n" .. verdict .. "\n")
io.write("line by line: " .. config.reportfile .. "\n")
if vim.env.GITHUB_STEP_SUMMARY and vim.env.GITHUB_STEP_SUMMARY ~= "" then
  local f = io.open(vim.env.GITHUB_STEP_SUMMARY, "a")
  if f then
    f:write("## Coverage\n\n" .. table.concat(lines, "\n") .. "\n\n" .. verdict .. "\n")
    f:close()
  end
end
if comment then
  comment[verdict_at] = (verdict:gsub("^coverage: ", ""))
  local commentfile = vim.fs.dirname(config.reportfile) .. "/comment.md"
  vim.fn.writefile(vim.split(table.concat(comment, "\n"), "\n"), commentfile)
  io.write("PR comment: " .. commentfile .. "\n")
end

-- Raise the floors to what is reached now (never lower them), add files that
-- have none, drop files that are gone; CI commits the result to the PR.
if pass and vim.env.COVERAGE_RAISE == "1" then
  local function whole(p)
    return math.floor(p + 1e-9)
  end
  local out = {
    "-- Coverage floors, checked by `make coverage` (scripts/coverage.lua). CI",
    "-- raises them when coverage rises; lower one only by hand, with the reason",
    "-- in the PR.",
    "return {",
    string.format("  total = %d,", math.max(floors.total or 0, whole(total.pct))),
    string.format("  changes = %d, -- %% of the code lines a PR changes", floors.changes or 95),
    "  files = {",
  }
  local names = {}
  for _, r in ipairs(rows) do
    table.insert(names, r.file)
  end
  table.sort(names)
  for _, name in ipairs(names) do
    -- a point under what this run reached: timing-dependent paths (the
    -- watcher) cover a point or more differently from run to run
    local floor = math.max(floors.files[name] or 0, whole(by_file[name].pct - 1))
    table.insert(out, string.format('    ["%s"] = %d,', name, floor))
  end
  vim.list_extend(out, { "  },", "}" })
  local old = vim.fn.readfile(floors_file)
  if table.concat(old, "\n") ~= table.concat(out, "\n") then
    vim.fn.writefile(out, floors_file)
    io.write("coverage: raised the floors in .coverage-min.lua\n")
  end
end

os.exit(pass and 0 or 1)
