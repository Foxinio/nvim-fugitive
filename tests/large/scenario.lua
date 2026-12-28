-- An everyday session in a big repository, as a list of steps run in order in
-- one Neovim. large_spec.lua runs it as a test, scripts/bench.lua measures it.
local H = require("helpers")
local summary = require("nvim-fugitive.buffers.summary")

local M = {}

-- git on a big repository, on a busy CI machine
local TIMEOUT = 60000

---The commit the numbers below belong to: git's own repository at v2.50.0.
M.commit = "16bd9f20a403117f2e0d9bcda6c6e621d3763e77"

---A clone of `source` with work in progress: 38 commits to push (merges and
---what they bring), every test script changed, three changes far apart in
---diff.c, and 300 untracked files.
---@param source string a checkout of git.git with its history
---@return FixtureRepo
function M.prepare(source)
  local repo = H.clone({ root = source })
  repo:git("checkout", "-q", "-B", "work", M.commit)
  repo:git("update-ref", "refs/remotes/origin/work", "HEAD~20")
  repo:git("config", "branch.work.remote", "origin")
  repo:git("config", "branch.work.merge", "refs/heads/work")
  for path in repo:git("ls-files", "t/t*.sh"):gmatch("[^\n]+") do
    repo:write(path, repo:read(path) .. "# changed\n")
  end
  local lines = vim.split(repo:read("diff.c"), "\n", { plain = true })
  for _, lnum in ipairs({ 6000, 3000, 100 }) do
    table.insert(lines, lnum, "/* changed */")
  end
  repo:write("diff.c", table.concat(lines, "\n"))
  for i = 1, 300 do
    repo:write(string.format("new/dir%02d/file%03d.txt", i % 20, i), "new\n")
  end
  return repo
end

---Paths `git diff --name-only` lists, staged or not.
local function changed(repo, ...)
  local out = repo:git("--no-optional-locks", "diff", "--name-only", ...)
  return vim.split(out, "\n", { trimempty = true })
end

local function wait(cond, label)
  H.wait(cond, label, TIMEOUT)
end

local function goto_line(pattern)
  local l = assert(H.find_line(pattern), "no line matching " .. pattern)
  vim.api.nvim_win_set_cursor(0, { l, 0 })
end

---Feed `keys` in the summary and wait until it shows `pattern`.
local function press(keys, pattern)
  local buf = vim.api.nvim_get_current_buf()
  local st = assert(summary.state(buf), "not in a summary")
  local tick = st.tick
  H.feed(keys)
  wait(function()
    return st.tick > tick and not st.running and H.find_line(pattern, buf) ~= nil
  end, pattern)
end

---@class LargeStep
---@field name string
---@field run fun(repo: FixtureRepo) the step, until its result is on screen
---@field check? fun(repo: FixtureRepo) assertions, not measured

---@type LargeStep[]
M.steps = {
  {
    name = "opens the summary",
    run = function(repo)
      vim.cmd("cd " .. vim.fn.fnameescape(repo.root))
      vim.cmd("Git")
    end,
    check = function()
      assert(H.find_line("^Unstaged %(1053%)$"), "1053 changed files")
      assert(H.find_line("^Unpushed to origin/work %(52%)$"), "52 commits to push")
    end,
  },
  {
    name = "shows a file's diff inline",
    run = function()
      goto_line("diff%.c$")
      press("=", "^@@ ")
    end,
    check = function()
      local hunks = vim.tbl_filter(function(l)
        return l:find("^@@ ") ~= nil
      end, H.lines())
      assert.equals(3, #hunks)
    end,
  },
  {
    name = "stages one hunk",
    run = function()
      goto_line("^@@ ")
      press("s", "^Staged %(1%)$")
    end,
    check = function(repo)
      assert.same({ "diff.c" }, changed(repo, "--cached"))
      assert.equals(1053, #changed(repo))
    end,
  },
  {
    name = "shows the diffs of 100 files at once",
    run = function()
      goto_line("t0000%-basic%.sh$")
      press("V99j=", "^%+# changed$")
    end,
    check = function()
      local added = vim.tbl_filter(function(l)
        return l == "+# changed"
      end, H.lines())
      assert.equals(100, #added)
    end,
  },
  {
    name = "stages a whole section",
    run = function()
      goto_line("^Unstaged ")
      press("s", "^Staged %(1053%)$")
    end,
    check = function(repo)
      assert.equals(0, #changed(repo))
      assert.equals(1053, #changed(repo, "--cached"))
    end,
  },
  {
    name = "unstages everything",
    run = function()
      press("U", "^Unstaged %(1053%)$")
    end,
    check = function(repo)
      assert.equals(0, #changed(repo, "--cached"))
    end,
  },
  {
    name = "commits a file",
    run = function()
      goto_line("diff%.c$")
      press("s", "^Staged %(1%)$")
      local buf = vim.api.nvim_get_current_buf()
      vim.cmd("Git commit -m large")
      wait(function()
        return H.find_line("^Unpushed to origin/work %(53%)$", buf) ~= nil
          and not summary.state(buf).running
      end, "the commit in the summary")
    end,
    check = function(repo)
      assert.equals("large\n", repo:git("log", "-1", "--format=%s"))
      assert.equals(1052, #changed(repo))
    end,
  },
  {
    name = "opens a file of an old commit",
    run = function()
      vim.cmd("Gedit v2.0.0:diff.c")
    end,
    check = function(repo)
      local old = vim.split(repo:git("show", "v2.0.0:diff.c"), "\n", { plain = true })
      table.remove(old) -- after the last newline
      assert.same(old, H.lines())
    end,
  },
  {
    name = "blames a file with a long history",
    run = function()
      vim.cmd("Gedit HEAD:diff.c")
      vim.cmd("Git blame")
    end,
    check = function()
      assert.equals("fugitiveblame", vim.bo.filetype)
      assert.equals(7435, #H.lines())
    end,
  },
  {
    name = "lists a file's commits in the quickfix list",
    run = function()
      vim.fn.setqflist({}, "r")
      vim.cmd("Gclog! -- diff.c")
      wait(function()
        return vim.fn.getqflist({ size = 0 }).size > 0
      end, "quickfix list")
    end,
    check = function(repo)
      local count = tonumber(repo:git("rev-list", "--count", "HEAD", "--", "diff.c"))
      assert.equals(count, #vim.fn.getqflist())
    end,
  },
  {
    name = "completes a revision among 1000 tags",
    run = function()
      M.completed = vim.fn.getcompletion("Git checkout v2.4", "cmdline")
    end,
    check = function(repo)
      local tags = vim.split(repo:git("tag", "--list", "v2.4*"), "\n", { trimempty = true })
      table.sort(tags)
      table.sort(M.completed)
      assert.same(tags, M.completed)
    end,
  },
}

return M
