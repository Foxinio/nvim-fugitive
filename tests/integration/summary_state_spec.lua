local H = require("helpers")
local summary = require("nvim-fugitive.buffers.summary")
local config = require("nvim-fugitive.config")

---The summary of `repo` as text, opened afresh.
local function summary_lines(repo)
  vim.cmd("cd " .. vim.fn.fnameescape(repo.root))
  vim.cmd("Git")
  local buf = vim.api.nvim_get_current_buf()
  H.wait(function()
    return summary.state(buf) and summary.state(buf).tick > 0
  end, "summary render")
  local lines = H.lines(buf)
  vim.cmd("bwipe!")
  return lines
end

local function short(repo, rev)
  return repo:rev(rev):sub(1, 7)
end

---Commits c1..c6 changing one file, on top of "initial".
local function six_commits()
  local repo = H.repo({ files = { n = "0\n" } })
  for i = 1, 6 do
    repo:commit("c" .. i, { n = i .. "\n" })
  end
  return repo
end

describe("summary of a repository's state", function()
  before_each(function()
    H.reset_ui()
  end)
  after_each(function()
    config.set({})
  end)

  it("follows a bisect from start to reset", function()
    local repo = six_commits()
    local c = {}
    for i = 1, 6 do
      c[i] = short(repo, "HEAD~" .. (6 - i))
    end
    local initial = short(repo, "HEAD~6")

    repo:git("bisect", "start")
    assert.are.same({ "Head: main", "Bisect: needs a bad commit", "Help: g?" }, summary_lines(repo))

    repo:git("bisect", "bad")
    assert.are.same({
      "Head: main",
      "Bisect: needs a good commit",
      "Help: g?",
      "",
      "Bisecting (1)",
      "bad " .. c[6] .. " c6",
    }, summary_lines(repo))

    repo:git("bisect", "good", "HEAD~6")
    local lines = summary_lines(repo)
    assert.equals("Bisect: 6 left to test", lines[2])
    assert.are.same(
      { "Bisecting (2)", "good " .. initial .. " initial", "bad " .. c[6] .. " c6" },
      vim.list_slice(lines, 5)
    )

    -- git tests c3 first; skipping it lists the skip on top
    assert.equals(c[3], short(repo, "HEAD"))
    repo:git("bisect", "skip")
    assert.equals("skip " .. c[3] .. " c3", summary_lines(repo)[6])

    -- c4 good, c5 bad: git names c5
    repo:git("bisect", "reset")
    repo:git("bisect", "start", "main", c[3])
    -- two steps at most for two candidates; git logs "# first bad commit"
    for _ = 1, 2 do
      if repo:git("bisect", "log"):find("# first bad commit", 1, true) then
        break
      end
      repo:git("bisect", short(repo, "HEAD") == c[4] and "good" or "bad")
    end
    assert.truthy(
      repo:git("bisect", "log"):find("# first bad commit: [" .. repo:rev(c[5]), 1, true)
    )
    assert.are.same(
      { "Bisect: 1 left to test", "Help: g?", "", "Bisecting (4)" },
      vim.list_slice(summary_lines(repo), 2, 5)
    )

    -- reset: no bisect left in the summary
    repo:git("bisect", "reset")
    assert.are.same({ "Head: main", "Help: g?" }, summary_lines(repo))
  end)

  it("shows a cherry-pick stopped on a conflict, one commit or several", function()
    local repo = H.repo({ files = { f = "a\n" } })
    repo:git("checkout", "-q", "-b", "side")
    repo:commit("side change", { f = "b\n" })
    repo:commit("side two", { f = "c\n" })
    repo:git("checkout", "-q", "main")
    repo:commit("main change", { f = "z\n" })
    local one, two = short(repo, "side~1"), short(repo, "side")

    pcall(repo.git, repo, "cherry-pick", "side~1")
    assert.are.same({
      "Head: main",
      "Help: g?",
      "",
      "Cherry Picking (1)",
      "pick " .. one .. " side change",
      "",
      "Unmerged (1)",
      "  f",
    }, summary_lines(repo))
    repo:git("cherry-pick", "--abort")

    pcall(repo.git, repo, "cherry-pick", "side~1", "side")
    assert.are.same(
      { "Cherry Picking (2)", "pick " .. two .. " side two", "pick " .. one .. " side change" },
      vim.list_slice(summary_lines(repo), 4, 6)
    )
  end)

  it("shows a revert stopped on a conflict", function()
    local repo = H.repo({ files = { f = "1\n" } })
    repo:commit("two", { f = "2\n" })
    repo:commit("three", { f = "3\n" })
    local two = short(repo, "HEAD~1")
    pcall(repo.git, repo, "revert", "--no-edit", "HEAD~1")
    assert.are.same(
      { "Reverting (1)", "revert " .. two .. ' Revert "two"' },
      vim.list_slice(summary_lines(repo), 4, 5)
    )
  end)

  it("leaves out the Help line when advice.statusHints is off", function()
    local repo = H.repo({ files = { f = "1\n" } })
    repo:git("config", "advice.statusHints", "false")
    assert.are.same({ "Head: main" }, summary_lines(repo))
  end)

  it("names a rebasing pull and marks a log cut at summary.log_limit", function()
    local origin = H.repo({ files = { f = "1\n" } })
    local repo = H.clone(origin)
    repo:git("config", "pull.rebase", "true")
    for i = 1, 3 do
      repo:commit("l" .. i, { f = i .. "\n" })
    end
    config.set({ summary = { log_limit = 2 } })
    assert.are.same({
      "Head: main",
      "Rebase: origin/main",
      "Help: g?",
      "",
      "Unpushed to origin/main (1+)",
      short(repo, "HEAD") .. " l3",
    }, summary_lines(repo))
  end)

  it(
    "counts unpushed commits against the upstream when the push branch is not on the remote",
    function()
      local origin = H.repo({ files = { f = "1\n" } })
      local repo = H.clone(origin)
      repo:git("checkout", "-q", "-b", "topic", "--track", "origin/main")
      repo:commit("t1", { t = "t\n" })
      assert.are.same({
        "Head: topic",
        "Merge: origin/main",
        "Push: origin/topic",
        "Help: g?",
        "",
        "Unpushed to origin/topic (1)",
        short(repo, "HEAD") .. " t1",
        "",
        "Unpushed to origin/main (1)",
        short(repo, "HEAD") .. " t1",
      }, summary_lines(repo))
    end
  )

  it("lists submodules that are not initialized", function()
    local sub = H.repo({ files = { s = "s\n" } })
    local super = H.repo({ files = { f = "1\n" } })
    super:git("-c", "protocol.file.allow=always", "submodule", "add", "-q", sub.root, "lib")
    super:git("commit", "-q", "-m", "add lib")
    local repo = H.clone(super)
    assert.are.same({
      "Head: main",
      "Merge: origin/main",
      "Help: g?",
      "",
      "Uninitialized submodules (1)",
      "- lib",
    }, summary_lines(repo))
  end)
end)
