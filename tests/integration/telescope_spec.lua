local H = require("helpers")

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
local deps = vim.env.FUGITIVE_TEST_DEPS or (root .. "/.deps")
local has_telescope = vim.uv.fs_stat(deps .. "/telescope.nvim") ~= nil
if has_telescope then
  vim.opt.runtimepath:append(deps .. "/telescope.nvim")
  vim.cmd("runtime plugin/telescope.lua")
end

local function picker()
  local bufnr
  H.wait(function()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(b) and vim.bo[b].filetype == "TelescopePrompt" then
        bufnr = b
        return true
      end
    end
  end, "telescope prompt")
  local p = require("telescope.actions.state").get_current_picker(bufnr)
  H.wait(function()
    return p.manager and p.manager:num_results() > 0
  end, "telescope results")
  vim.wait(100)
  return p, bufnr
end

---Select the entry for which `pred(value)` is true and run `action`.
local function select(p, bufnr, pred, action)
  local idx
  for i, e in ipairs(p.finder.results) do
    if pred(e.value or e) then
      idx = i
      break
    end
  end
  assert(idx, "entry not found")
  local entry = p.finder.results[idx]
  p:set_selection(p:get_row(p.manager:find_entry(entry) or idx))
  H.wait(function()
    local sel = require("telescope.actions.state").get_selected_entry()
    return sel and pred(sel.value or sel)
  end, "selection")
  action(bufnr)
end

---Run the prompt's insert-mode mapping for `lhs`.
local function press(lhs)
  return function(bufnr)
    local want = vim.keycode(lhs)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "i")) do
      if vim.keycode(m.lhs) == want then
        if m.callback then
          return m.callback()
        end
        return vim.api.nvim_feedkeys(want, "x", false)
      end
    end
    error("no mapping " .. lhs)
  end
end

describe("telescope integration", function()
  before_each(function()
    H.reset_ui()
    if not has_telescope then
      pending("telescope.nvim not in " .. deps)
    end
  end)

  it("refs picker: sorted by recency, <CR> checks out", function()
    if not has_telescope then
      return
    end
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    repo:git("branch", "older")
    repo:git("checkout", "-q", "-b", "newer")
    repo:write("b", "b\n")
    repo:git("add", "b")
    repo:git(
      "commit",
      "-q",
      "-m",
      "newer commit",
      { env = { GIT_COMMITTER_DATE = "2030-01-01T00:00:00Z" } }
    )
    repo:git("checkout", "-q", "main")
    vim.cmd("cd " .. repo.root)
    require("nvim-fugitive.integrations.telescope.pickers").refs()
    local p, bufnr = picker()
    assert.equals("newer", p.finder.results[1].value.name)
    select(p, bufnr, function(v)
      return v.name == "older"
    end, require("telescope.actions").select_default)
    H.wait(function()
      return vim.trim(repo:git("rev-parse", "--abbrev-ref", "HEAD")) == "older"
    end, "checkout")
  end)

  it("log picker: <CR> opens the commit as a fugitive:// buffer", function()
    if not has_telescope then
      return
    end
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    local sha = repo:commit("second", { ["b"] = "b\n" })
    vim.cmd("cd " .. repo.root)
    vim.cmd("Telescope fugitive log")
    local p, bufnr = picker()
    assert.equals(2, #p.finder.results)
    select(p, bufnr, function(v)
      return v.sha == sha
    end, require("telescope.actions").select_default)
    H.wait(function()
      return vim.api.nvim_buf_get_name(0):match(sha .. "$") ~= nil
    end, "commit buffer")
    assert.equals("commit", vim.b.fugitive_type)
  end)

  it("stash picker: <CR> applies", function()
    if not has_telescope then
      return
    end
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    repo:write("a", "stashed\n")
    repo:git("stash", "-q")
    vim.cmd("cd " .. repo.root)
    vim.cmd("Telescope fugitive stash")
    local p, bufnr = picker()
    select(p, bufnr, function(v)
      return v.ref == "stash@{0}"
    end, require("telescope.actions").select_default)
    H.wait(function()
      return repo:read("a") == "stashed\n"
    end, "stash applied")
  end)

  it(":Git checkout with no ref asks the refs picker", function()
    if not has_telescope then
      return
    end
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    repo:git("branch", "topic")
    vim.cmd("cd " .. repo.root)
    vim.cmd("Git checkout")
    local p, bufnr = picker()
    select(p, bufnr, function(v)
      return v.name == "topic"
    end, require("telescope.actions").select_default)
    H.wait(function()
      return vim.trim(repo:git("rev-parse", "--abbrev-ref", "HEAD")) == "topic"
    end, "checkout topic")
  end)

  it(":Git push picks the remote, then the branch (the current one first)", function()
    if not has_telescope then
      return
    end
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    local origin = H.repo({ bare = true })
    local fork = H.repo({ bare = true })
    repo:git("remote", "add", "fork", fork.root)
    repo:git("remote", "add", "origin", origin.root)
    repo:git("push", "-q", "origin", "main")
    repo:git("push", "-q", "origin", "main:release")
    repo:git("fetch", "-q", "origin")
    repo:git("checkout", "-q", "-b", "topic")
    repo:commit("topic", { ["b"] = "b\n" })
    vim.cmd("cd " .. repo.root)
    local actions = require("telescope.actions")
    local state = require("telescope.actions.state")
    local function selected_after(p)
      H.wait(function()
        return state.get_selected_entry() ~= nil
      end, "a selection")
      return p, state.get_selected_entry().value
    end

    vim.cmd("Git push")
    -- remotes: origin (the default) is selected at the start
    local p, value = selected_after(picker())
    assert.equals("origin", value)
    assert.same(
      { "fork", "origin" },
      vim.tbl_map(function(e)
        return e.value
      end, p.finder.results)
    )
    actions.select_default(p.prompt_bufnr)
    -- branches of origin: topic is not there yet, offered (new) and selected
    p, value = selected_after(picker())
    assert.equals("topic", value)
    local names = vim.tbl_map(function(e)
      return e.value
    end, p.finder.results)
    table.sort(names)
    assert.same({ "main", "release", "topic" }, names)
    actions.select_default(p.prompt_bufnr)
    H.wait(function()
      return vim.trim(origin:git("rev-parse", "--verify", "-q", "topic", { allow_fail = true }))
        == repo:rev("HEAD")
    end, "pushed topic", 10000)

    -- a name typed in the prompt that matches nothing is pushed to as is
    vim.cmd("Git push")
    p = picker()
    actions.select_default(p.prompt_bufnr)
    p = picker()
    p:set_prompt("brand-new")
    H.wait(function()
      return state.get_selected_entry() == nil
    end, "no match")
    actions.select_default(p.prompt_bufnr)
    H.wait(function()
      return vim.trim(origin:git("rev-parse", "--verify", "-q", "brand-new", { allow_fail = true }))
        == repo:rev("HEAD")
    end, "pushed HEAD:brand-new", 10000)
  end)

  it(":Ggrep opens a picker; <C-q> sends to quickfix", function()
    if not has_telescope then
      return
    end
    local repo = H.repo({ files = { ["a"] = "needle\n", ["b"] = "x needle\n" } })
    vim.cmd("cd " .. repo.root)
    vim.fn.setqflist({}, "r")
    vim.cmd("Ggrep needle")
    local p, bufnr = picker()
    assert.equals(2, #p.finder.results)
    require("telescope.actions").send_to_qflist(bufnr)
    assert.equals(2, #vim.fn.getqflist())
  end)
end)

describe("telescope picker keys", function()
  local log, restore
  before_each(function()
    H.reset_ui()
    log, restore = H.capture_notify()
  end)
  after_each(function()
    restore()
  end)

  local function log_repo()
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    local sha = repo:commit("second", { ["b"] = "b\n" })
    vim.cmd("cd " .. repo.root)
    return repo, sha
  end

  local function on_log(sha, key)
    require("nvim-fugitive.integrations.telescope.pickers").log()
    local p, bufnr = picker()
    select(p, bufnr, function(v)
      return v.sha == sha
    end, press(key))
  end

  it("log: <C-y> and <M-y> yank the short and full hash", function()
    if not has_telescope then
      return
    end
    local _, sha = log_repo()
    on_log(sha, "<M-y>")
    assert.equals(sha, vim.fn.getreg('"'))
    H.reset_ui()
    on_log(sha, "<C-y>")
    assert.truthy(sha:find(vim.fn.getreg('"'), 1, true) == 1)
    assert.truthy(log[#log].msg:match("^yanked "))
  end)

  it("log: <M-c> detaches at the commit, <M-r> reverts it", function()
    if not has_telescope then
      return
    end
    local repo, sha = log_repo()
    local first = repo:rev("HEAD~1")
    on_log(first, "<M-c>")
    H.wait(function()
      return repo:rev("HEAD") == first
    end, "detached")
    repo:git("checkout", "-q", "main")
    require("nvim-fugitive").setup({})
    vim.env.GIT_EDITOR = "true"
    on_log(sha, "<M-r>")
    H.wait(function()
      return vim.uv.fs_stat(repo:path("b")) == nil
    end, "reverted", 10000)
  end)

  it("log: <M-p> cherry-picks, <M-d> diffs the file against it", function()
    if not has_telescope then
      return
    end
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    repo:git("checkout", "-q", "-b", "topic")
    local pick = repo:commit("on topic", { ["t"] = "t\n" })
    repo:git("checkout", "-q", "main")
    repo:commit("changes a", { ["a"] = "A\n" })
    vim.cmd("cd " .. repo.root)
    vim.cmd("edit a")
    require("nvim-fugitive.integrations.telescope.pickers").log({ args = { "--all" } })
    local p, bufnr = picker()
    select(p, bufnr, function(v)
      return v.sha == pick
    end, press("<M-p>"))
    -- the work tree has t before the commit is made: wait for the commit
    H.wait(function()
      return vim.trim(repo:git("log", "-1", "--format=%s")) == "on topic"
        and vim.uv.fs_stat(repo:path("t")) ~= nil
    end, "cherry-picked", 10000)
    vim.cmd("only")
    vim.cmd("edit a")
    local first = repo:rev("HEAD~2")
    on_log(first, "<M-d>")
    H.wait(function()
      return #vim.api.nvim_tabpage_list_wins(0) == 2
    end, "diff split")
    assert.truthy(vim.iter(vim.api.nvim_tabpage_list_wins(0)):any(function(w)
      return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):match(first) ~= nil
    end))
  end)

  it("log: <CR> calls the caller's on_select", function()
    if not has_telescope then
      return
    end
    local _, sha = log_repo()
    local got
    require("nvim-fugitive.integrations.telescope.pickers").log({
      on_select = function(c)
        got = c.sha
      end,
    })
    local p, bufnr = picker()
    select(p, bufnr, function(v)
      return v.sha == sha
    end, require("telescope.actions").select_default)
    assert.equals(sha, got)
  end)

  local function refs_repo()
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    local origin = H.repo({ bare = true })
    repo:git("remote", "add", "origin", origin.root)
    repo:git("checkout", "-q", "-b", "feature")
    repo:commit("feature", { ["f"] = "f\n" })
    repo:git("push", "-q", "origin", "main", "feature", "feature:remote-only")
    repo:git("fetch", "-q", "origin")
    repo:git("checkout", "-q", "main")
    vim.cmd("cd " .. repo.root)
    return repo
  end

  local function on_ref(name, key)
    require("nvim-fugitive.integrations.telescope.pickers").refs()
    local p, bufnr = picker()
    select(p, bufnr, function(v)
      return v.name == name
    end, key)
  end

  local function head(repo)
    return vim.trim(repo:git("rev-parse", "--abbrev-ref", "HEAD"))
  end

  it("refs: a remote branch checks out its local branch, made to track when missing", function()
    if not has_telescope then
      return
    end
    local repo = refs_repo()
    local default = require("telescope.actions").select_default
    on_ref("origin/feature", default)
    H.wait(function()
      return head(repo) == "feature"
    end, "existing local branch")
    on_ref("origin/remote-only", default)
    H.wait(function()
      return head(repo) == "remote-only"
    end, "tracking branch")
    assert.equals("origin/remote-only", vim.trim(repo:git("rev-parse", "--abbrev-ref", "@{u}")))
  end)

  it("refs: <M-d> lists the changed files, <M-m> merges, <M-r> rebases", function()
    if not has_telescope then
      return
    end
    local repo = refs_repo()
    on_ref("feature", press("<M-d>"))
    H.wait(function()
      return #vim.fn.getqflist() == 1
    end, "quickfix")
    assert.equals("changed vs feature", vim.fn.getqflist()[1].text)
    vim.cmd("cclose")
    local feature = repo:rev("feature")
    on_ref("feature", press("<M-m>"))
    -- the work tree has f before the merge moves HEAD: wait for HEAD
    H.wait(function()
      return repo:rev("HEAD") == feature
    end, "merged", 10000)
    repo:git("checkout", "-q", "-b", "side", "HEAD~1")
    repo:commit("side", { ["s"] = "s\n" })
    on_ref("main", press("<M-r>"))
    H.wait(function()
      return vim.uv.fs_stat(repo:path("f")) ~= nil and head(repo) == "side"
    end, "rebased", 10000)
  end)
end)

describe("picker fallbacks without telescope", function()
  before_each(function()
    H.reset_ui()
    require("nvim-fugitive").setup({ integrations = { telescope = false } })
  end)
  after_each(function()
    require("nvim-fugitive").setup({})
  end)

  it(":Git switch uses vim.ui.select and appends the choice", function()
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    repo:git("branch", "topic")
    vim.cmd("cd " .. repo.root)
    local orig = vim.ui.select
    local offered
    vim.ui.select = function(items, opts, cb)
      offered = vim.tbl_map(opts.format_item, items)
      for _, i in ipairs(items) do
        if i.name == "topic" then
          return cb(i)
        end
      end
    end
    local log, restore = H.capture_notify()
    vim.cmd("Git switch")
    vim.ui.select = orig
    H.wait(function()
      return vim.trim(repo:git("rev-parse", "--abbrev-ref", "HEAD")) == "topic"
    end)
    restore()
    assert.truthy(offered[1]:match("topic") or offered[2]:match("topic"))
    local _ = log
  end)

  it(":Git push offers the current branch first; one remote needs no pick", function()
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    local origin = H.repo({ bare = true })
    repo:git("remote", "add", "origin", origin.root)
    repo:git("push", "-q", "origin", "main", "main:aaa")
    repo:git("fetch", "-q", "origin")
    vim.cmd("cd " .. repo.root)
    local orig = vim.ui.select
    local prompts, offered = {}, nil
    vim.ui.select = function(items, opts, cb)
      table.insert(prompts, opts.prompt)
      offered = vim.tbl_map(opts.format_item, items)
      cb(items[1])
    end
    local log, restore = H.capture_notify()
    repo:commit("more", { ["b"] = "b\n" })
    vim.cmd("Git push")
    vim.ui.select = orig
    H.wait(function()
      return vim.trim(origin:git("rev-parse", "main")) == repo:rev("HEAD")
    end, "pushed main", 10000)
    restore()
    local _ = log
    assert.same({ "git push origin" }, prompts)
    assert.same({ "main", "aaa", "other…" }, offered)
  end)

  it(":Git push asks only without an upstream; -u chooses it for good", function()
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    local origin = H.repo({ bare = true })
    repo:git("remote", "add", "origin", origin.root)
    repo:git("push", "-q", "origin", "main", "main:aaa")
    repo:git("fetch", "-q", "origin")
    vim.cmd("cd " .. repo.root)
    local orig = vim.ui.select
    local asked, pick = 0, nil
    vim.ui.select = function(items, opts, cb)
      asked = asked + 1
      local labels = vim.tbl_map(opts.format_item, items)
      for i, label in ipairs(labels) do
        if label == pick then
          return cb(items[i])
        end
      end
      cb(items[1])
    end
    local log, restore = H.capture_notify()
    local function upstream()
      return vim.trim(
        repo:git("rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}", { allow_fail = true })
      )
    end
    -- git push -u updates the remote ref first and writes the upstream to
    -- the config after that: wait for both
    local function push(cmd, ref)
      repo:commit("c" .. vim.uv.hrtime(), { ["b"] = tostring(vim.uv.hrtime()) })
      vim.cmd(cmd)
      H.wait(function()
        return vim.trim(origin:git("rev-parse", "--verify", "-q", ref, { allow_fail = true }))
            == repo:rev("HEAD")
          and (
            not cmd:find(" %-u") and not cmd:find("%-%-set%-upstream")
            or upstream() == "origin/" .. ref
          )
      end, cmd .. " -> " .. ref, 10000)
    end

    -- -u: the picker, then the choice is the upstream from now on
    pick = "aaa"
    push("Git push -u", "aaa")
    assert.equals(1, asked)
    assert.equals("origin/aaa", upstream())
    -- a bare push now goes there without asking, though the name differs
    push("Git push", "aaa")
    assert.equals(1, asked)
    -- -u asks again, starting at the upstream
    pick = "main"
    push("Git push --set-upstream", "main")
    assert.equals(2, asked)
    assert.equals("origin/main", upstream())
    push("Git push", "main")
    assert.equals(2, asked)
    -- other flags keep the picker: -f -u asks, -f alone uses the upstream
    pick = "aaa"
    push("Git push -f -u", "aaa")
    assert.equals(3, asked)
    assert.equals("origin/aaa", upstream())
    push("Git push -f", "aaa")
    assert.equals(3, asked)
    vim.ui.select = orig
    restore()
    local _ = log
  end)

  it("other invocations pass through without a picker", function()
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    repo:git("branch", "topic")
    vim.cmd("cd " .. repo.root)
    local orig = vim.ui.select
    local called = false
    vim.ui.select = function()
      called = true
    end
    local log, restore = H.capture_notify()
    vim.cmd("Git switch topic")
    H.wait(function()
      return vim.trim(repo:git("rev-parse", "--abbrev-ref", "HEAD")) == "topic"
    end)
    vim.cmd("Git rebase --abort")
    vim.wait(200)
    restore()
    vim.ui.select = orig
    assert.is_false(called)
    local _ = log
  end)
end)

describe("history pickers", function()
  before_each(function()
    H.reset_ui()
  end)

  local function history_repo()
    local repo = H.repo({ files = { ["f"] = "1\n2\n3\n" } })
    repo:commit("change line 2", { ["f"] = "1\nTWO\n3\n" })
    repo:commit("other file", { ["g"] = "g\n" })
    vim.cmd("cd " .. repo.root)
    return repo
  end

  it("file_history and line_history list the right commits", function()
    if not has_telescope then
      return
    end
    local repo = history_repo()
    vim.cmd("edit f")
    vim.cmd("Telescope fugitive file_history")
    local p, bufnr = picker()
    assert.equals(2, #p.finder.results)
    require("telescope.actions").close(bufnr)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.cmd("Telescope fugitive blame_line")
    p, bufnr = picker()
    assert.equals("change line 2", p.finder.results[1].value.subject)
    select(p, bufnr, function(v)
      return v.subject == "change line 2"
    end, require("telescope.actions").select_default)
    H.wait(function()
      return vim.api.nvim_buf_get_name(0):match("//%x+/f$") ~= nil
    end, "blob at commit")
    assert.equals(2, vim.fn.line("."))
    local _ = repo
  end)

  it(":FugitivePick falls back to vim.ui.select", function()
    require("nvim-fugitive").setup({ integrations = { telescope = false } })
    local repo = history_repo()
    vim.cmd("edit f")
    local orig = vim.ui.select
    local offered
    vim.ui.select = function(items, opts, cb)
      offered = vim.tbl_map(opts.format_item, items)
      cb(items[#items])
    end
    vim.cmd("FugitivePick file_history")
    vim.ui.select = orig
    require("nvim-fugitive").setup({})
    assert.equals(2, #offered)
    assert.truthy(vim.api.nvim_buf_get_name(0):match("//" .. repo:rev("HEAD~2") .. "/f$"))
  end)
end)

describe("work-tree hunks without gitsigns", function()
  before_each(function()
    H.reset_ui()
    package.preload.gitsigns = function()
      error("not installed")
    end
  end)
  after_each(function()
    package.preload.gitsigns = nil
  end)

  it("jumps, stages and resets hunks of the buffer against the index", function()
    local lines = {}
    for i = 1, 20 do
      lines[i] = "l" .. i
    end
    local repo = H.repo({ files = { ["f"] = table.concat(lines, "\n") .. "\n" } })
    vim.cmd("cd " .. repo.root)
    vim.cmd("edit f")
    vim.api.nvim_buf_set_lines(0, 2, 3, false, { "THREE" })
    vim.api.nvim_buf_set_lines(0, 15, 16, false, { "SIXTEEN", "extra" })
    local actions = require("nvim-fugitive.integrations.gitsigns").actions
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    actions.next_hunk()
    assert.equals(3, vim.fn.line("."))
    actions.next_hunk()
    assert.equals(16, vim.fn.line("."))
    actions.prev_hunk()
    assert.equals(3, vim.fn.line("."))
    -- stage the first hunk: the unsaved buffer's version goes to the index
    actions.stage_hunk()
    local staged = repo:git("diff", "--cached")
    assert.truthy(staged:match("%+THREE"))
    assert.falsy(staged:match("SIXTEEN"))
    -- reset the second hunk in the buffer
    vim.api.nvim_win_set_cursor(0, { 16, 0 })
    actions.reset_hunk()
    assert.equals("l16", vim.api.nvim_buf_get_lines(0, 15, 16, false)[1])
    assert.equals(20, vim.api.nvim_buf_line_count(0))
  end)
end)

describe("gitsigns integration", function()
  before_each(function()
    H.reset_ui()
  end)
  after_each(function()
    package.loaded.gitsigns = nil
    package.preload.gitsigns = nil
  end)

  it("refreshes gitsigns after mutating operations", function()
    local refreshed = 0
    package.loaded.gitsigns = {
      refresh = function()
        refreshed = refreshed + 1
      end,
    }
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    repo:write("a", "A\n")
    vim.cmd("cd " .. repo.root)
    local log, restore = H.capture_notify()
    vim.cmd("Git add a")
    H.wait(function()
      return refreshed > 0
    end, "gitsigns refresh")
    restore()
    local _ = log
  end)

  it("delegates work-tree hunk actions to gitsigns when present", function()
    local staged = false
    package.loaded.gitsigns = {
      stage_hunk = function()
        staged = true
      end,
    }
    local gs = require("nvim-fugitive.integrations.gitsigns")
    gs.actions.stage_hunk()
    assert.is_true(staged)
  end)

  it("work-tree maps are opt-in and honour g:fugitive_no_maps", function()
    package.loaded.gitsigns = { nav_hunk = function() end }
    require("nvim-fugitive").setup({ maps = { worktree = { ["]h"] = "next_hunk" } } })
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    vim.cmd("edit " .. repo:path("a"))
    assert.truthy(vim.fn.maparg("]h", "n") ~= "")
    vim.g.fugitive_no_maps = 1
    vim.cmd("edit " .. repo:path("b"))
    vim.g.fugitive_no_maps = nil
    assert.equals("", vim.fn.maparg("]h", "n"))
    require("nvim-fugitive").setup({})
  end)
end)
