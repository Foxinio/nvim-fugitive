local H = require("helpers")
local object = require("nvim-fugitive.object")

local function edit(url)
  vim.cmd("edit " .. vim.fn.fnameescape(url))
  return vim.api.nvim_get_current_buf()
end

local function goto_line(pattern)
  local l = assert(H.find_line(pattern), "no line matching " .. pattern)
  vim.api.nvim_win_set_cursor(0, { l, 0 })
end

local function cursor_line()
  return vim.api.nvim_get_current_line()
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

---A repository with a commit changing two hunks of one file.
local function two_hunks()
  local lines = {}
  for i = 1, 20 do
    lines[i] = tostring(i)
  end
  local repo = H.repo({ files = { f = table.concat(lines, "\n") .. "\n" } })
  lines[2], lines[18] = "TWO", "EIGHTEEN"
  local sha = repo:commit("two hunks", { f = table.concat(lines, "\n") .. "\n" })
  return repo, sha
end

describe("navigation in object buffers", function()
  local log, restore
  before_each(function()
    H.reset_ui()
    log, restore = H.capture_notify()
  end)
  after_each(function()
    restore()
    require("nvim-fugitive").setup({})
  end)

  local function last_message()
    return log[#log] and log[#log].msg
  end

  it("[c and ]c move between hunks of a commit", function()
    local repo, sha = two_hunks()
    edit(object.format(repo.root .. "/.git", sha))
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    H.feed("]c")
    assert.equals("@@ -1,5 +1,5 @@", cursor_line())
    H.feed("]c")
    assert.truthy(cursor_line():match("^@@ %-15,6 %+15,6 @@"), cursor_line())
    H.feed("[c")
    assert.equals("@@ -1,5 +1,5 @@", cursor_line())
  end)

  it("<CR> on a header line opens the commit; on a deleted file's +++ warns", function()
    local repo = H.repo({ files = { a = "a\n", b = "b\n" } })
    repo:git("rm", "-q", "b")
    repo:git("commit", "-q", "-m", "drop b")
    local gd, sha = repo.root .. "/.git", repo:rev("HEAD")
    edit(object.format(gd, sha))
    goto_line("^author ")
    H.feed("<CR>")
    assert.equals(object.format(gd, sha), vim.api.nvim_buf_get_name(0))
    goto_line("^%+%+%+ /dev/null$")
    H.feed("<CR>")
    assert.equals("nothing to open under the cursor", last_message())
  end)

  it("<CR> in a pager's diff opens the file at the commit above it", function()
    require("nvim-fugitive").setup({ routes = { log = "inplace" } })
    local repo, sha = two_hunks()
    vim.cmd("cd " .. vim.fn.fnameescape(repo.root))
    vim.cmd("Git log -p -1")
    H.wait(function()
      return H.find_line("^%+EIGHTEEN$") ~= nil
    end, "log in the pager")
    goto_line("^%+EIGHTEEN$")
    H.feed("<CR>")
    assert.equals(object.format(repo.root .. "/.git", sha, "f"), vim.api.nvim_buf_get_name(0))
    assert.equals(18, vim.api.nvim_win_get_cursor(0)[1])
  end)

  it(". starts a command line with the object's name", function()
    local repo = H.repo({ files = { a = "a\n" } })
    local sha = repo:rev("HEAD")
    edit(object.format(repo.root .. "/.git", sha, "a"))
    assert.equals(" " .. sha .. ":a", pending_cmdline("."))
  end)

  it("P needs a count; ~ past the root commit reports it", function()
    local repo = H.repo({ files = { a = "a\n" } })
    local gd = repo.root .. "/.git"
    edit(object.format(gd, repo:rev("HEAD")))
    H.feed("P")
    assert.equals("Use ~ (or provide a count)", last_message())
    H.feed("~")
    assert.truthy(last_message():match(repo:rev("HEAD") .. "~1"), last_message())
  end)

  it("gq closes the object's window in a split, or the buffer when alone", function()
    local repo = H.repo({ files = { a = "a\n" } })
    local url = object.format(repo.root .. "/.git", repo:rev("HEAD"))
    vim.cmd("split")
    local buf = edit(url)
    local win = vim.api.nvim_get_current_win()
    H.feed("gq")
    assert.is_false(vim.api.nvim_win_is_valid(win))
    vim.cmd("only")
    buf = edit(url)
    H.feed("gq")
    assert.is_false(vim.bo[buf].buflisted)
  end)

  it("g? shows the object buffer's keys", function()
    local repo = H.repo({ files = { a = "a\n" } })
    edit(object.format(repo.root .. "/.git", repo:rev("HEAD")))
    H.feed("g?")
    assert.truthy(H.find_line("ancestor") or H.find_line("~"), "no help listing")
  end)
end)
