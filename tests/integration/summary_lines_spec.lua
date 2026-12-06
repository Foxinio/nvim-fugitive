local H = require("helpers")
local summary = require("nvim-fugitive.buffers.summary")
local object = require("nvim-fugitive.object")

local function open(repo)
  vim.cmd("cd " .. vim.fn.fnameescape(repo.root))
  vim.cmd("Git")
  local buf = vim.api.nvim_get_current_buf()
  H.wait(function()
    return summary.state(buf) ~= nil and summary.state(buf).tick > 0
  end, "summary render")
  return buf
end

---Wait for the next render after `fn` changes something.
local function after(buf, fn)
  local st = summary.state(buf)
  H.wait(function()
    return not st.running
  end, "summary idle")
  local tick = st.tick
  fn()
  H.wait(function()
    return st.tick > tick and not st.running
  end, "summary refresh")
end

local function goto_line(pattern)
  local l = assert(H.find_line(pattern), "no line matching " .. pattern)
  vim.api.nvim_win_set_cursor(0, { l, 0 })
  return l
end

---The plugin's repository object for a test repository.
local function plugin_repo(repo)
  return require("nvim-fugitive.git.repo").new(repo.root .. "/.git")
end

---The section the cursor's summary line is in.
local function cursor_section(buf)
  return summary.state(buf).info[vim.fn.line(".")].section
end

---<CR> on the line matching `pattern`: the buffer it opens and its line.
local function open_at(buf, pattern)
  vim.api.nvim_set_current_buf(buf)
  goto_line(pattern)
  H.feed("<CR>")
  return vim.api.nvim_buf_get_name(0), vim.api.nvim_win_get_cursor(0)[1]
end

describe("summary lines: jumps, targets and partial staging", function()
  local log, restore
  before_each(function()
    H.reset_ui()
    log, restore = H.capture_notify()
    require("nvim-fugitive").setup({
      summary = { tree = false, status = { letters = true, color = { enabled = false } } },
    })
  end)
  after_each(function()
    restore()
    require("nvim-fugitive").setup({})
  end)

  it("gu and gs go to a section's first item; a count picks the nth or the last", function()
    local repo = H.repo({ files = { a = "a\n", s = "s\n" } })
    repo:write("a", "A\n")
    repo:write("s", "S\n")
    repo:git("add", "s")
    repo:write("u1", "1\n")
    repo:write("u2", "2\n")
    local buf = open(repo)
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    H.feed("gu")
    assert.equals("? u1", vim.api.nvim_get_current_line())
    H.feed("2gu")
    assert.equals("? u2", vim.api.nvim_get_current_line())
    H.feed("9gu")
    assert.equals("? u2", vim.api.nvim_get_current_line())
    H.feed("gs")
    assert.equals("M s", vim.api.nvim_get_current_line())
    assert.equals("Staged", cursor_section(buf))
  end)

  it("<CR> on a deleted file opens the side that still has it", function()
    local repo = H.repo({ files = { d = "d\n", e = "e\n" } })
    repo:git("rm", "-q", "d")
    os.remove(repo:path("e"))
    local gd = repo.root .. "/.git"
    local buf = open(repo)
    assert.equals(object.resolve(plugin_repo(repo), "HEAD:d"), (open_at(buf, "^D d$")))
    assert.equals(object.format(gd, "0", "e"), (open_at(buf, "^D e$")))
  end)

  it("<CR> on a diff line opens the file at that line, on the line's side", function()
    local repo = H.repo({ files = { s = "1\n2\n3\n", w = "x\ny\n" } })
    repo:write("s", "1\nTWO\n3\n")
    repo:git("add", "s")
    repo:write("w", "x\nY\n")
    local gd = repo.root .. "/.git"
    local buf = open(repo)
    goto_line("^M s$")
    after(buf, function()
      H.feed("=")
    end)
    local name, l = open_at(buf, "^%+TWO$")
    assert.are.same({ object.format(gd, "0", "s"), 2 }, { name, l })
    name, l = open_at(buf, "^%-2$")
    assert.are.same({ object.resolve(plugin_repo(repo), "HEAD:s"), 2 }, { name, l })
    vim.api.nvim_set_current_buf(buf)
    goto_line("^M w$")
    after(buf, function()
      H.feed("=")
    end)
    name, l = open_at(buf, "^%-y$")
    assert.are.same({ object.format(gd, "0", "w"), 2 }, { name, l })
  end)

  it(
    "- on a range from a hunk header stages the whole hunk; on a blank line or context, nothing",
    function()
      local repo = H.repo({ files = { f = "1\n2\n3\n4\n" } })
      repo:write("f", "1\n2\n3\nFOUR\n")
      local buf = open(repo)
      goto_line("^M f$")
      after(buf, function()
        H.feed("=")
      end)
      goto_line("^Unstaged")
      H.feed("k-")
      assert.equals(" M f\n", repo:status())
      -- context lines only: nothing to stage
      goto_line("^ 1$")
      H.feed("Vj-")
      assert.equals("no changes selected", log[#log] and log[#log].msg)
      goto_line("^@@")
      after(buf, function()
        H.feed("Vj-")
      end)
      assert.equals("M  f\n", repo:status())
    end
  )

  it("- on removed lines before a missing final newline stages only those", function()
    local repo = H.repo({ files = { f = "a\nb" } })
    repo:write("f", "a\nB")
    local buf = open(repo)
    goto_line("^M f$")
    after(buf, function()
      H.feed("=")
    end)
    goto_line("^%-b$")
    after(buf, function()
      H.feed("Vj-")
    end)
    assert.equals("a\n", repo:git("show", ":f"))
  end)
end)
