local H = require("helpers")
local summary = require("nvim-fugitive.buffers.summary")

---Run `fn` and wait for the refresh it causes.
local function after(buf, fn)
  local st = summary.state(buf)
  H.wait(function()
    return not st.running
  end, "summary idle")
  local tick = st.tick
  fn()
  H.wait(function()
    return st.tick > tick and not st.running and not st.pending_cursor
  end, "refresh")
end

local function feed(buf, keys)
  after(buf, function()
    H.feed(keys)
  end)
end

local function goto_line(pattern)
  local lnum = assert(H.find_line(pattern), "no line matching " .. pattern)
  vim.api.nvim_win_set_cursor(0, { lnum, 0 })
  return lnum
end

---The cursor's section and line, without the context git adds to a hunk
---heading.
local function at(buf)
  local i = summary.state(buf).info[vim.fn.line(".")]
  local line = vim.api.nvim_get_current_line()
  return { i.section, line:match("^@@ .- @@") or line }
end

---A file of 60 numbered lines, those in `changes` replaced.
local function content(changes)
  local lines = {}
  for n = 1, 60 do
    lines[n] = changes[n] or tostring(n)
  end
  return table.concat(lines, "\n") .. "\n"
end

local first, second, third = "@@ -2,7 +2,7 @@", "@@ -27,7 +27,7 @@", "@@ -52,7 +52,7 @@"

---The summary of a repository where `f` has three hunks (first, second and
---third) and `g` one, with the diff of `f` open.
local function open(staged)
  local repo = H.repo({ files = { f = content({}), g = "g\n" } })
  repo:write("f", content({ [5] = "A", [30] = "B", [55] = "C" }))
  repo:write("g", "G\n")
  if staged then
    repo:git("add", "-A")
  end
  vim.cmd("cd " .. vim.fn.fnameescape(repo.root))
  vim.cmd("Git")
  local buf = vim.api.nvim_get_current_buf()
  H.wait(function()
    local st = summary.state(buf)
    return st and st.tick > 0 and not st.running
  end, "summary")
  goto_line("^M f$")
  feed(buf, "=")
  return buf, repo
end

describe("summary cursor after staging a hunk", function()
  before_each(function()
    H.reset_ui()
    H.status_letters()
    require("nvim-fugitive.watch").enable(false)
  end)
  after_each(function()
    require("nvim-fugitive.watch").enable(true)
    require("nvim-fugitive.config").set({})
    vim.cmd("enew")
  end)

  for _, case in ipairs({
    { "from its heading", "^@@ %-27" },
    { "from its first line", "^ 27$" },
    { "from a changed line", "^%+B$" },
    { "from its last line", "^ 33$" },
  }) do
    it("moves to the next hunk, " .. case[1], function()
      local buf = open()
      goto_line(case[2])
      feed(buf, "s")
      assert.same({ "Unstaged", third }, at(buf))
    end)
  end

  it("moves to the hunk above when there is none below", function()
    local buf = open()
    goto_line("^%+C$")
    feed(buf, "s")
    assert.same({ "Unstaged", second }, at(buf))
  end)

  it("moves to the next file after the file's last hunk", function()
    local buf, repo = open()
    goto_line("^%+A$")
    feed(buf, "s")
    assert.same({ "Unstaged", second }, at(buf))
    feed(buf, "s")
    assert.same({ "Unstaged", third }, at(buf))
    feed(buf, "s")
    assert.same({ "Unstaged", "M g" }, at(buf))
    assert.equals("M  f\n M g\n", repo:status())
  end)

  it("moves the same way when - unstages a hunk", function()
    local buf = open(true)
    goto_line("^%+B$")
    feed(buf, "-")
    assert.same({ "Staged", third }, at(buf))
    feed(buf, "u")
    assert.same({ "Staged", first }, at(buf))
  end)

  it("moves below several hunks staged from a selection", function()
    local buf = open()
    local from = goto_line("^@@ %-2,")
    local to = assert(H.find_line("^%+B$"))
    feed(buf, "V" .. (to - from) .. "js")
    assert.same({ "Unstaged", third }, at(buf))
  end)

  it("moves to the hunk above after a selection of the last ones", function()
    local buf = open()
    local from = goto_line("^%-30$")
    local to = assert(H.find_line("^%+C$"))
    feed(buf, "V" .. (to - from) .. "js")
    assert.same({ "Unstaged", first }, at(buf))
  end)

  it("stays in a hunk staged only in part", function()
    local buf = open()
    goto_line("^%+B$")
    feed(buf, "Vs")
    local i = summary.state(buf).info[vim.fn.line(".")]
    assert.equals("Unstaged", i.section)
    assert.equals(2, i.hunk_index)
  end)

  it("stays on the hunk when git refuses the patch", function()
    local buf, repo = open()
    goto_line("^%+B$")
    -- the index no longer has the lines the shown diff applies to
    repo:write("f", content({ [30] = "other" }))
    repo:git("add", "f")
    repo:write("f", content({ [5] = "A", [30] = "B", [55] = "C" }))
    local log, restore = H.capture_notify()
    feed(buf, "s")
    restore()
    assert.equals(1, #log)
    assert.same({ "Unstaged", "+B" }, at(buf))
  end)
end)
