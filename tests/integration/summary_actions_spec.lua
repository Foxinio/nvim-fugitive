local H = require("helpers")
local summary = require("nvim-fugitive.buffers.summary")

local function open(repo)
  vim.cmd("cd " .. vim.fn.fnameescape(repo.root))
  vim.cmd("Git")
  local buf = vim.api.nvim_get_current_buf()
  H.wait(function()
    return summary.state(buf) and summary.state(buf).tick > 0
  end, "summary render")
  return buf
end

local function goto_line(pattern)
  local l = assert(H.find_line(pattern), "no line matching " .. pattern)
  vim.api.nvim_win_set_cursor(0, { l, 0 })
end

---The command line `keys` leave pending, read before cancelling it.
local function pending_cmdline(keys)
  local seen
  local id = vim.api.nvim_create_autocmd("CmdlineChanged", {
    callback = function()
      seen = vim.fn.getcmdline()
    end,
  })
  H.feed(keys)
  vim.api.nvim_del_autocmd(id)
  H.feed("<C-u><Esc>")
  return seen
end

describe("summary general actions", function()
  local log, restore
  before_each(function()
    H.reset_ui()
    log, restore = H.capture_notify()
  end)
  after_each(function()
    restore()
    require("nvim-fugitive.config").set({})
  end)

  it(". starts a command line with the file, commit or stash under the cursor", function()
    local origin = H.repo({ files = { ["f"] = "1\n" } })
    local repo = H.clone(origin)
    repo:commit("local work", { ["g"] = "g\n" })
    repo:write("x", "x\n")
    repo:git("stash", "-q", "-u")
    repo:write("my file", "m\n")
    open(repo)

    goto_line("my file$")
    assert.equals(" my\\ file", pending_cmdline("."))

    goto_line(" local work$")
    local sha = vim.api.nvim_get_current_line():match("^(%x+)")
    assert.equals(" " .. sha, pending_cmdline("."))

    goto_line("^stash@{0} ")
    assert.equals(" stash@{0}", pending_cmdline("."))

    goto_line("^Head: ")
    assert.equals(" ", pending_cmdline("."))
  end)

  it("gq closes the summary's window when the tab has others", function()
    local repo = H.repo({ files = { ["f"] = "1\n" } })
    vim.cmd("edit " .. vim.fn.fnameescape(repo.root .. "/f"))
    local file_win = vim.api.nvim_get_current_win()
    local buf = open(repo)
    local win = vim.api.nvim_get_current_win()
    assert.is_true(win ~= file_win)
    H.feed("gq")
    assert.is_false(vim.api.nvim_win_is_valid(win))
    assert.is_true(vim.api.nvim_win_is_valid(file_win))
    assert.is_true(vim.api.nvim_buf_is_valid(buf))
  end)

  it("gq in the tab's only window leaves the summary for another buffer", function()
    local repo = H.repo({ files = { ["f"] = "1\n" } })
    vim.cmd("edit " .. vim.fn.fnameescape(repo.root .. "/f"))
    local file_buf = vim.api.nvim_get_current_buf()
    vim.cmd("tabnew")
    open(repo)
    vim.cmd("only")
    assert.equals(1, #vim.api.nvim_tabpage_list_wins(0))
    H.feed("gq")
    assert.equals(file_buf, vim.api.nvim_get_current_buf())
  end)

  it("czv (upstream keys) opens stash@{count} as a commit and reports a missing one", function()
    require("nvim-fugitive.config").set({ maps = { preset = "upstream" } })
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    repo:write("a", "A\n")
    repo:git("stash", "-q")
    local stash = repo:rev("stash@{0}")
    open(repo)
    local function shown()
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w))
        if name:match("//" .. stash .. "$") then
          return w
        end
      end
    end
    H.feed("czv")
    H.wait(shown, "stash commit shown")
    assert.truthy(H.find_line("^tree %x+$", vim.api.nvim_win_get_buf(shown())))

    open(repo)
    H.feed("3czv")
    local msgs = vim.tbl_map(function(m)
      return m.msg
    end, log)
    assert.truthy(vim.tbl_contains(msgs, "no stash stash@{3}"))
  end)
  it("czv on a stash line opens that stash as a commit", function()
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    repo:write("a", "A\n")
    repo:git("stash", "-q")
    local stash = repo:rev("stash@{0}")
    open(repo)
    goto_line("^stash@{0}")
    H.feed("czv")
    H.wait(function()
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):match("//" .. stash .. "$") then
          return true
        end
      end
    end, "stash commit shown")
  end)

  it("cu on a moved submodule's line updates it to the recorded commit", function()
    local sub = H.repo({ files = { ["s.txt"] = "s\n" } })
    local parent = H.repo({ files = { ["p.txt"] = "p\n" } })
    parent:git("-c", "protocol.file.allow=always", "submodule", "add", "-q", sub.root, "sm")
    parent:commit("add submodule")
    local recorded = parent:rev("HEAD:sm")
    local inner = setmetatable({ root = parent:path("sm") }, getmetatable(sub))
    inner:git("config", "user.name", "T")
    inner:git("config", "user.email", "t@e")
    inner:commit("move submodule", { ["s.txt"] = "s2\n" })
    open(parent)
    goto_line("^%s+sm$")
    H.feed("cu")
    H.wait(function()
      return inner:rev("HEAD") == recorded
    end, "submodule back at the recorded commit")
  end)
end)
