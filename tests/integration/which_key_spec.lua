local H = require("helpers")

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
local deps = vim.env.FUGITIVE_TEST_DEPS or (root .. "/.deps")
local has_which_key = vim.uv.fs_stat(deps .. "/which-key.nvim") ~= nil

---A stand-in which-key that records what fugitive gives it, and whether
---it has an icon plugin.
local calls, icons
local function stub()
  calls, icons = {}, true
  package.loaded["which-key"] = {
    add = function(spec)
      table.insert(calls, spec)
    end,
  }
  package.loaded["which-key.icons"] = {
    have = function()
      return icons
    end,
  }
end
local function unstub()
  package.loaded["which-key"] = nil
  package.loaded["which-key.icons"] = nil
end

---What which-key was told about `buf`: lhs -> entry.
local function told(buf)
  local out = {}
  for _, spec in ipairs(calls) do
    for _, item in ipairs(spec) do
      if item.buffer == buf then
        out[item[1]] = item
      end
    end
  end
  return out
end

local function summary(repo)
  vim.cmd("cd " .. repo.root)
  vim.cmd("Git")
  local buf = vim.api.nvim_get_current_buf()
  H.wait(function()
    return vim.bo[buf].filetype == "fugitive"
  end, "summary")
  return buf
end

local function setup(opts)
  require("nvim-fugitive").setup(opts or {})
end

describe("which-key", function()
  before_each(function()
    H.reset_ui()
    stub()
  end)
  after_each(function()
    unstub()
    setup({})
  end)

  it("labels the summary's keys with git's icon and names its groups", function()
    local buf = summary(H.repo({ files = { a = "a\n" } }))
    local wk = told(buf)
    assert.equals("Stage", wk.s.desc)
    assert.same({ cat = "filetype", name = "git" }, wk.s.icon)
    assert.is_true(wk.s.real)
    assert.same(
      { "n", "x" },
      (function()
        local m = vim.deepcopy(wk.s.mode)
        table.sort(m)
        return m
      end)()
    )
    assert.equals("git stash", wk.cz.group)
    assert.same({ cat = "filetype", name = "git" }, wk.cz.icon)
    assert.is_nil(wk.g)
  end)

  it("follows the config: unbound keys are left out, custom ones labelled", function()
    setup({
      maps = {
        summary = {
          s = false,
          ["<leader>x"] = "stage",
          ["<leader>y"] = function() end,
          ["<leader>z"] = "no_such_action",
          b = false,
          bg = false,
          bb = false,
          bs = false,
          br = false,
        },
      },
    })
    local buf = summary(H.repo({ files = { a = "a\n" } }))
    local wk = told(buf)
    assert.is_nil(wk.s)
    assert.equals("Stage", wk["<leader>x"].desc)
    assert.equals("Custom", wk["<leader>y"].desc)
    assert.is_nil(wk["<leader>z"])
    -- no key under b is left: no "git bisect" group
    assert.is_nil(wk.b)
  end)

  it("starts labels with git: without an icon plugin", function()
    icons = false
    local buf = summary(H.repo({ files = { a = "a\n" } }))
    assert.equals("git: Stage", told(buf).s.desc)
  end)

  it("labels object, blame and pager buffers", function()
    local repo = H.repo({ files = { f = "1\n" } })
    repo:commit("second", { f = "2\n" })
    vim.cmd("cd " .. repo.root)
    vim.cmd("Gedit HEAD")
    local obj = told(vim.api.nvim_get_current_buf())
    assert.equals("Parent", obj.P.desc)
    assert.equals("Go to object", obj.gf.desc)
    vim.cmd("edit f")
    vim.cmd("Git blame")
    local blame = told(vim.api.nvim_get_current_buf())
    assert.equals("Reblame at parent", blame.P.desc)
    assert.equals("Resize to author", blame.A.desc)
    vim.cmd("Git log")
    local pager_buf
    H.wait(function()
      for b, _ in
        pairs((function()
          local s = {}
          for _, spec in ipairs(calls) do
            for _, item in ipairs(spec) do
              if item[1] == "<C-c>" then
                s[item.buffer] = true
              end
            end
          end
          return s
        end)())
      do
        pager_buf = b
      end
      return pager_buf ~= nil
    end, "pager keys")
    local pager = told(pager_buf)
    assert.equals("Cancel", pager["<C-c>"].desc)
    assert.equals("Close", pager.q.desc)
  end)

  it("labels conflict keys of an unmerged file, and drops them once resolved", function()
    local repo = H.repo({ files = { c = "base\n" } })
    repo:git("checkout", "-q", "-b", "topic")
    repo:commit("topic", { c = "theirs\n" })
    repo:git("checkout", "-q", "main")
    repo:commit("main", { c = "ours\n" })
    repo:git("merge", "topic", { allow_fail = true })
    -- which-key's own list, which fugitive prunes (it has no API to)
    local mappings = {}
    package.loaded["which-key.config"] = { mappings = mappings }
    package.loaded["which-key"].add = function(spec)
      table.insert(calls, spec)
      for _, item in ipairs(spec) do
        table.insert(mappings, { lhs = item[1], buffer = item.buffer, group = item.group })
      end
    end
    vim.cmd("edit " .. repo:path("c"))
    local buf = vim.api.nvim_get_current_buf()
    local wk = told(buf)
    assert.equals("Take ours", wk.co.desc)
    assert.equals("Next conflict", wk["]x"].desc)
    assert.equals("conflict: take a side", wk.c.group)
    assert.is_true(#mappings > 0)
    H.feed("co")
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    assert.same({ "ours" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    assert.same({}, mappings)
    assert.equals("", vim.fn.maparg("co", "n"))
    package.loaded["which-key.config"] = nil
  end)

  it("hides conflict keys when set to false; they still work", function()
    setup({ integrations = { which_key = { conflict = false } } })
    local repo = H.repo({ files = { c = "base\n" } })
    repo:git("checkout", "-q", "-b", "topic")
    repo:commit("topic", { c = "theirs\n" })
    repo:git("checkout", "-q", "main")
    repo:commit("main", { c = "ours\n" })
    repo:git("merge", "topic", { allow_fail = true })
    vim.cmd("edit " .. repo:path("c"))
    local buf = vim.api.nvim_get_current_buf()
    local wk = told(buf)
    assert.is_true(wk.co.hidden)
    assert.is_nil(wk.co.desc)
    H.feed("ct")
    assert.same({ "theirs" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  end)

  it("false leaves which-key alone; a buffer type set to false is hidden", function()
    setup({ integrations = { which_key = false } })
    local repo = H.repo({ files = { a = "a\n" } })
    local buf = summary(repo)
    assert.same({}, told(buf))
    assert.equals("fugitive: stage", vim.fn.maparg("s", "n", false, true).desc)
    H.reset_ui()
    setup({ integrations = { which_key = { summary = false } } })
    buf = summary(repo)
    assert.is_true(told(buf).s.hidden)
  end)

  it("work-tree hunk keys are left to the user", function()
    package.loaded.gitsigns = { nav_hunk = function() end }
    setup({ maps = { worktree = { ["]h"] = "next_hunk" } } })
    local repo = H.repo({ files = { a = "a\n" } })
    vim.cmd("edit " .. repo:path("a"))
    package.loaded.gitsigns = nil
    assert.truthy(vim.fn.maparg("]h", "n") ~= "")
    assert.same({}, told(vim.api.nvim_get_current_buf()))
  end)

  it("works without which-key", function()
    unstub()
    package.preload["which-key"] = function()
      error("not installed")
    end
    local repo = H.repo({ files = { a = "a\n" } })
    repo:write("a", "b\n")
    local buf = summary(repo)
    H.wait(function()
      return H.find_line("^Unstaged", buf) ~= nil
    end, "unstaged")
    vim.api.nvim_win_set_cursor(0, { H.find_line("a$", buf), 0 })
    H.feed("s")
    H.wait(function()
      return repo:git("diff", "--cached", "--name-only"):match("a") ~= nil
    end, "staged")
    package.preload["which-key"] = nil
  end)

  it("forgets a wiped buffer's entries", function()
    local buf = summary(H.repo({ files = { a = "a\n" } }))
    local cfg = { mappings = { { buffer = buf, lhs = "s" }, { buffer = buf + 1000, lhs = "s" } } }
    package.loaded["which-key.config"] = cfg
    local wk = package.loaded["which-key"]
    wk._queue = { { spec = calls[#calls] }, { spec = {} } }
    vim.api.nvim_buf_delete(buf, { force = true })
    package.loaded["which-key.config"] = nil
    assert.equals(1, #cfg.mappings)
    assert.equals(buf + 1000, cfg.mappings[1].buffer)
    assert.equals(1, #wk._queue)
  end)

  it("every action of every preset has a label of its own", function()
    local labels = require("nvim-fugitive.integrations.which_key.labels")
    local presets = require("nvim-fugitive.config").presets
    local missing = {}
    for _, preset in pairs(presets) do
      for buftype, maps in pairs(preset) do
        for _, name in pairs(maps) do
          local own = (labels.by_type[buftype] or {})[name] or labels.common[name]
          if type(name) == "string" and buftype ~= "worktree" and not own then
            missing[buftype .. "." .. name] = true
          end
        end
      end
    end
    assert.same({}, missing)
  end)
end)

describe("which-key (installed)", function()
  before_each(function()
    H.reset_ui()
    if not has_which_key then
      pending("which-key.nvim not in " .. deps)
    end
  end)

  it("takes the labels and groups as which-key mappings of the buffer", function()
    if not has_which_key then
      return
    end
    vim.opt.runtimepath:append(deps .. "/which-key.nvim")
    require("which-key").setup({})
    vim.api.nvim_exec_autocmds("VimEnter", {})
    H.wait(function()
      return require("which-key.config").loaded
    end, "which-key loaded")
    local buf = summary(H.repo({ files = { a = "a\n" } }))
    local mine = {}
    for _, m in ipairs(require("which-key.config").mappings) do
      if m.buffer == buf and m.mode == "n" then
        mine[m.lhs] = m
      end
    end
    assert.equals("git: Stage", mine.s.desc) -- no icon plugin here
    assert.equals("git stash", mine.cz.desc)
    assert.is_true(mine.cz.group)
    vim.api.nvim_buf_delete(buf, { force = true })
    for _, m in ipairs(require("which-key.config").mappings) do
      assert.are_not.equal(buf, m.buffer)
    end
  end)
end)
