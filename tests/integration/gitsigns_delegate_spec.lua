-- integrations.gitsigns.delegate: `:Git diff`/`:Git blame` through gitsigns.
-- A fake gitsigns module records the calls; gitsigns_spec runs the real one.
local H = require("helpers")
local gitsigns = require("nvim-fugitive.integrations.gitsigns")

local calls
local fake = {
  diff = function(rev, paths, opts, cb)
    table.insert(calls, { "diff", rev, paths, opts })
    cb()
  end,
  blame = function(opts, cb)
    table.insert(calls, { "blame", opts })
    cb("boom")
  end,
}

local function setup(delegate)
  require("nvim-fugitive").setup({ integrations = { gitsigns = { delegate = delegate } } })
end

local function messages()
  local seen = {}
  local orig = vim.notify
  vim.notify = function(msg, level)
    table.insert(seen, { msg = msg, level = level })
  end
  return seen, function()
    vim.notify = orig
  end
end

describe("integrations.gitsigns.delegate", function()
  local repo
  before_each(function()
    H.reset_ui()
    calls = {}
    gitsigns._reset_warnings()
    package.loaded["gitsigns"] = fake
    repo = H.repo({ files = { f = "a\n", g = "b\n" } })
    repo:commit("two", { f = "A\n" })
    repo:write("f", "AA\n")
    vim.cmd("cd " .. repo.root)
    vim.cmd("edit f")
  end)
  after_each(function()
    package.loaded["gitsigns"] = nil
    require("nvim-fugitive").setup({})
  end)

  it("runs :Git diff through gitsigns when its arguments translate", function()
    setup({ "diff" })
    vim.cmd("Git diff")
    vim.cmd("Git diff HEAD~1 -- f")
    vim.cmd("Git diff --unified HEAD~1..HEAD")
    vim.cmd("Git diff --diff=split")
    assert.same({
      { "diff", nil, {}, {} },
      { "diff", "HEAD~1", { "f" }, {} },
      { "diff", "HEAD~1..HEAD", {}, { diff = "unified" } },
      { "diff", nil, {}, { diff = "split" } },
    }, calls)
  end)

  it("leaves to fugitive what gitsigns can't show, :Git! and undelegated commands", function()
    setup({ "diff" })
    for _, cmd in ipairs({
      "Git diff --stat",
      "Git diff --cached",
      "Git diff HEAD~1 HEAD",
      "Git diff f",
      "Git diff HEAD...HEAD~1",
      "Git! diff",
      "Git blame",
    }) do
      vim.cmd(cmd)
      H.reset_ui()
      vim.cmd("edit " .. repo.root .. "/f")
    end
    assert.same({}, calls)
  end)

  it("delegates an alias of diff, and blame of the current file", function()
    repo:git("config", "alias.d", "diff")
    setup({ "diff", "blame" })
    local seen, restore = messages()
    vim.cmd("Git d HEAD~1")
    vim.cmd("Git blame")
    vim.cmd("Git blame f")
    vim.cmd("Git blame -- f")
    vim.cmd("Git blame g")
    vim.cmd("Git blame -L 1,1")
    restore()
    assert.same({ "diff", "HEAD~1", {}, {} }, calls[1])
    assert.equals(4, #calls)
    -- gitsigns' error is reported
    assert.truthy(vim.tbl_contains(
      vim.tbl_map(function(m)
        return m.msg
      end, seen),
      "gitsigns: boom"
    ))
  end)

  it("warns once and uses fugitive when gitsigns is not installed", function()
    package.loaded["gitsigns"] = nil
    package.preload["gitsigns"] = function()
      error("not installed")
    end
    setup({ "diff" })
    local seen, restore = messages()
    vim.cmd("Git diff")
    vim.cmd("Git diff")
    restore()
    package.preload["gitsigns"] = nil
    local warnings = vim.tbl_filter(function(m)
      return m.level == vim.log.levels.WARN
    end, seen)
    assert.equals(1, #warnings)
    assert.truthy(warnings[1].msg:find("gitsigns.nvim is not installed", 1, true))
    assert.same({}, calls)
  end)

  it("is reported by :checkhealth when gitsigns is missing", function()
    setup({ "diff", "blame" })
    vim.cmd("checkhealth nvim-fugitive")
    local buf = vim.api.nvim_get_current_buf()
    local function text()
      return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    end
    H.wait(function()
      return text():find("Integrations (all optional)", 1, true) ~= nil
    end, "the health report")
    local out = text()
    vim.cmd("bwipeout!")
    assert.truthy(
      out:find("delegate lists diff, blame, but gitsigns.nvim is not installed", 1, true)
    )
  end)

  it("validates the option", function()
    local setup_with = function(gs)
      return pcall(require("nvim-fugitive").setup, { integrations = { gitsigns = gs } })
    end
    assert.is_true((setup_with(true)))
    assert.is_true((setup_with(false)))
    assert.is_true((setup_with({})))
    assert.is_false((setup_with({ delegate = { "log" } })))
    assert.is_false((setup_with({ delegate = "diff" })))
    assert.is_false((setup_with({ other = true })))
    assert.is_false((setup_with(1)))
    setup({})
    assert.same({}, gitsigns.delegates())
    assert.truthy(gitsigns.get())
    require("nvim-fugitive").setup({ integrations = { gitsigns = false } })
    assert.is_nil(gitsigns.get())
    assert.same({}, gitsigns.delegates())
  end)
end)
