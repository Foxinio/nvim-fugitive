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

local function name_of(buf)
  return vim.api.nvim_buf_get_name(buf or 0)
end

describe("object buffers by kind", function()
  local log, restore
  before_each(function()
    H.reset_ui()
    log, restore = H.capture_notify()
  end)
  after_each(function()
    restore()
  end)

  local function messages()
    return vim.tbl_map(function(m)
      return m.msg
    end, log)
  end

  it("shows the index as ls-files --stage", function()
    local repo = H.repo({ files = { a = "a\n", ["d/b"] = "b\n" } })
    edit(object.format(repo.root .. "/.git", "0", ""))
    assert.equals("index", vim.b.fugitive_type)
    local lines = H.lines(0)
    assert.equals(2, #lines)
    assert.truthy(lines[1]:match("^100644 %x+ 0\ta$"), lines[1])
    assert.truthy(lines[2]:match("^100644 %x+ 0\td/b$"), lines[2])
  end)

  it("reads a tree by id; <CR> on an entry opens it by id", function()
    local repo = H.repo({ files = { a = "a\n", ["d/b"] = "b\n" } })
    local gd = repo.root .. "/.git"
    local tree = repo:rev("HEAD^{tree}")
    edit(object.format(gd, tree))
    assert.equals("tree", vim.b.fugitive_type)
    assert.are.same({ "tree " .. tree, "", "a", "d/" }, H.lines(0))
    goto_line("^d/$")
    H.feed("<CR>")
    assert.equals(object.format(gd, repo:rev("HEAD:d")), name_of())
    assert.are.same({ "tree " .. repo:rev("HEAD:d"), "", "b" }, H.lines(0))
  end)

  it("reads an annotated tag and a blob by id, firing their User events", function()
    local repo = H.repo({ files = { a = "a\n" } })
    repo:git("tag", "-a", "v1", "-m", "release one")
    local gd = repo.root .. "/.git"
    local fired = {}
    local id = vim.api.nvim_create_autocmd("User", {
      pattern = { "FugitiveTag", "FugitiveBlob" },
      callback = function(ev)
        table.insert(fired, ev.match)
      end,
    })
    edit(object.format(gd, repo:rev("v1")))
    assert.equals("tag", vim.b.fugitive_type)
    assert.equals("object " .. repo:rev("HEAD"), H.lines(0)[1])
    assert.truthy(H.find_line("^release one$"))
    edit(object.format(gd, repo:rev("HEAD:a")))
    assert.equals("blob", vim.b.fugitive_type)
    assert.are.same({ "a" }, H.lines(0))
    vim.api.nvim_del_autocmd(id)
    assert.are.same({ "FugitiveTag", "FugitiveBlob" }, fired)
  end)

  it("reports an object or path that does not exist and leaves the buffer empty", function()
    local repo = H.repo({ files = { a = "a\n" } })
    local gd = repo.root .. "/.git"
    edit(object.format(gd, string.rep("1", 40)))
    assert.equals("missing", vim.b.fugitive_type)
    edit(object.format(gd, repo:rev("HEAD"), "nope"))
    assert.equals("missing", vim.b.fugitive_type)
    assert.are.same({ "" }, H.lines(0))
    local msgs = messages()
    assert.truthy(
      vim.tbl_contains(msgs, "not a valid object: " .. string.rep("1", 40)),
      vim.inspect(msgs)
    )
    assert.truthy(msgs[#msgs]:match("^path not found: "), msgs[#msgs])
  end)

  it("still reads the object when its filetype's plugin fails", function()
    local repo = H.repo({ files = { a = "a\n" } })
    local id = vim.api.nvim_create_autocmd("FileType", {
      pattern = "git",
      callback = function()
        error("broken ftplugin")
      end,
    })
    -- :edit reports the autocmd's error; the content is read before it
    pcall(edit, object.format(repo.root .. "/.git", repo:rev("HEAD")))
    vim.api.nvim_del_autocmd(id)
    assert.are.same({ "commit", "git" }, { vim.b.fugitive_type, vim.bo.filetype })
    assert.truthy(H.find_line("^initial$"), "no subject line")
  end)

  it("<CR> in a commit opens the file at the line under the cursor, old or new", function()
    local repo = H.repo({ files = { f = "1\n2\n3\n" } })
    local sha = repo:commit("change two", { f = "1\nTWO\n3\n" })
    local gd = repo.root .. "/.git"
    edit(object.format(gd, sha))
    goto_line("^%-2$")
    H.feed("<CR>")
    assert.equals(object.format(gd, repo:rev("HEAD~1"), "f"), name_of())
    assert.equals(2, vim.api.nvim_win_get_cursor(0)[1])
    edit(object.format(gd, sha))
    goto_line("^%+TWO$")
    H.feed("<CR>")
    assert.equals(object.format(gd, sha, "f"), name_of())
    assert.equals(2, vim.api.nvim_win_get_cursor(0)[1])
  end)

  it("<CR> on a mode-only change opens the file named by the diff line", function()
    local repo = H.repo({ files = { s = "x\n" } })
    repo:git("update-index", "--chmod=+x", "s")
    repo:git("commit", "-q", "-m", "exec")
    local sha = repo:rev("HEAD")
    local gd = repo.root .. "/.git"
    edit(object.format(gd, sha))
    goto_line("^new mode ")
    H.feed("<CR>")
    assert.equals(object.format(gd, sha, "s"), name_of())
  end)

  it("<CR> on the old side of a new file warns that nothing is there", function()
    local repo = H.repo({ files = { a = "a\n" } })
    edit(object.format(repo.root .. "/.git", repo:rev("HEAD")))
    goto_line("^%-%-%- /dev/null$")
    H.feed("<CR>")
    assert.equals("nothing to open under the cursor", messages()[#messages()])
  end)

  it("( and ) move between the files and hunks of a commit", function()
    local repo = H.repo({ files = { a = "a\n", b = "b\n" } })
    local sha = repo:commit("both", { a = "A\n", b = "B\n" })
    edit(object.format(repo.root .. "/.git", sha))
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    local seen = {}
    for _ = 1, 4 do
      H.feed(")")
      table.insert(seen, vim.api.nvim_get_current_line())
    end
    assert.are.same(
      { "diff --git a/a b/a", "@@ -1 +1 @@", "diff --git a/b b/b", "@@ -1 +1 @@" },
      seen
    )
    H.feed("(")
    assert.equals("diff --git a/b b/b", vim.api.nvim_get_current_line())
  end)
  it("reports a fugitive URL it cannot read", function()
    vim.cmd("edit fugitive://nowhere")
    assert.equals("invalid fugitive URL: fugitive://nowhere", messages()[#messages()])
  end)
end)
