local fugitive = require("nvim-fugitive")
local config = require("nvim-fugitive.config")

---The error setup() raises for `opts`, or nil when it accepts them.
local function setup_error(opts)
  local ok, err = pcall(fugitive.setup, opts)
  return not ok and tostring(err) or nil
end

describe("setup{} refuses bad options", function()
  after_each(function()
    fugitive.setup({})
  end)

  -- one bad value per group of options, with the message the user sees
  local cases = {
    { "not a table", "nope", "opts: expected table" },
    { "a group that is not a table", { summary = 1 }, "opts.summary: expected table" },
    { "a routes key with three words", { routes = { ["a b c"] = "float" } }, "invalid routes key" },
    { "an unknown route", { routes = { push = "window" } }, 'invalid output target "window"' },
    { "an unknown preset", { maps = { preset = "emacs" } }, "maps.preset must be" },
    { "an unknown map table", { maps = { nowhere = {} } }, 'unknown map table "nowhere"' },
    { "a map to a number", { maps = { summary = { x = 1 } } }, 'maps.summary["x"] must be' },
    { "an args key ending in a flag", { args = { ["log --oneline"] = {} } }, "invalid args key" },
    { "args that are not a list", { args = { log = { a = "b" } } }, 'args["log"] must be a list' },
    { "args with a number", { args = { log = { 1 } } }, 'args["log"] must be a list' },
    { "summary.tree not a boolean", { summary = { tree = "yes" } }, "opts.summary.tree" },
    {
      "an unknown summary.paths",
      { summary = { paths = "short" } },
      'summary.paths must be "name"',
    },
    { "a negative summary.size", { summary = { size = -1 } }, "summary.size must be a number" },
    { "summary.status as a string", { summary = { status = "letters" } }, "now a table" },
    {
      "an unknown status colour source",
      { summary = { status = { color = { from = "x" } } } },
      "summary.status.color.from",
    },
    { "summary.hints not a boolean", { summary = { hints = 1 } }, "opts.summary.hints" },
    {
      "integrations.which_key as a string",
      { integrations = { which_key = "yes" } },
      "integrations.which_key must be a boolean or a table",
    },
    {
      "an unknown which_key buffer type",
      { integrations = { which_key = { worktree = true } } },
      "integrations.which_key.worktree",
    },
    {
      "a which_key buffer type set to a string",
      { integrations = { which_key = { summary = "on" } } },
      "integrations.which_key.summary",
    },
    { "an unknown summary.target", { summary = { target = "x" } }, "summary.target must be" },
    { "a fractional output.errors", { output = { errors = 1.5 } }, "output.errors must be" },
    { "log.size below 1", { log = { size = 0 } }, "log.size must be" },
    { "an unknown log.level", { log = { level = "x" } }, "log.level must be" },
    { "a negative watch.recheck", { watch = { recheck = -1 } }, "watch.recheck must be" },
    {
      "an unknown summary.animation",
      { summary = { animation = "fancy" } },
      "summary.animation must be",
    },
    { "summary.block_input not a boolean", { summary = { block_input = 1 } }, "block_input" },
    {
      "watch.settle_quiet below 1",
      { watch = { settle_quiet = 0 } },
      "watch.settle_quiet must be",
    },
    { "notify.max_lines not a number", { notify = { max_lines = "x" } }, "notify.max_lines" },
  }
  for _, c in ipairs(cases) do
    it("refuses " .. c[1], function()
      local err = setup_error(c[2])
      assert(err, "setup accepted " .. vim.inspect(c[2]))
      assert.truthy(err:find(c[3], 1, true), err)
      assert.equals(err, config.error)
    end)
  end

  it("accepts a valid value in every group and applies it", function()
    assert.is_nil(setup_error({
      routes = { ["reset --hard"] = "notify" },
      maps = { preset = "upstream", summary = { zz = "reload", s = false } },
      args = { ["log oneline"] = { "--graph" } },
      summary = { size = 0.5, paths = "full", status = { color = { from = "line" } } },
      output = { errors = 0 },
      log = { size = 10, level = "all" },
      watch = { recheck = 0 },
      notify = { max_lines = 3 },
    }))
    local v = config.get()
    assert.are.same({ "notify", "reload", false, "full", "line", "upstream" }, {
      v.routes["reset --hard"],
      v.maps.summary.zz,
      v.maps.summary.s,
      v.summary.paths,
      v.summary.status.color.from,
      v.summary.target,
    })
  end)
end)
