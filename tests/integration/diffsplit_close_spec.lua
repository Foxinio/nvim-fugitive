local H = require("helpers")
local object = require("nvim-fugitive.object")

describe("closing a diff's windows", function()
  before_each(function()
    H.reset_ui()
  end)

  after_each(function()
    vim.o.hidden = true
    H.reset_ui()
  end)

  ---@return string[] names of the buffers shown in the tab
  local function shown()
    return vim.tbl_map(function(w)
      return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w))
    end, vim.api.nvim_tabpage_list_wins(0))
  end

  ---@return integer win the window showing `name`
  local function win_of(name)
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)) == name then
        return w
      end
    end
    error("no window shows " .. name)
  end

  local function quit(name)
    vim.api.nvim_set_current_win(win_of(name))
    vim.cmd("quit")
  end

  local function wait_shown(expected, label)
    pcall(H.wait, function()
      return vim.deep_equal(expected, shown())
    end, label, 1000)
    assert.same(expected, shown())
  end

  ---Run what closing a window scheduled: it was queued before this.
  local function flush()
    local done = false
    vim.schedule(function()
      done = true
    end)
    H.wait(function()
      return done
    end, "scheduled closes")
  end

  ---A modified file `f`, opened below a window with the unrelated file `g`.
  local function modified()
    local repo = H.repo({ files = { ["f"] = "1\n2\n", ["g"] = "g\n" } })
    repo:write("f", "1\nTWO\n")
    vim.cmd("edit " .. repo:path("g"))
    vim.cmd("belowright split " .. repo:path("f"))
    return repo, object.format(repo.root .. "/.git", "0", "f")
  end

  ---A conflicted file `f`, alone in the tab, in its three-way diff.
  local function conflict()
    local repo = H.repo({ files = { ["f"] = "1\n" } })
    repo:git("checkout", "-q", "-b", "other")
    repo:commit("theirs", { ["f"] = "theirs\n" })
    repo:git("checkout", "-q", "main")
    repo:commit("ours", { ["f"] = "ours\n" })
    repo:git("merge", "other", { allow_fail = true })
    vim.cmd("edit " .. repo:path("f"))
    vim.cmd("Gvdiffsplit!")
    assert.equals(3, #shown())
    local dir = repo.root .. "/.git"
    return repo, object.format(dir, "2", "f"), object.format(dir, "3", "f")
  end

  it("closing the index side closes the file's window", function()
    local repo, index = modified()
    vim.cmd("Gvdiffsplit")
    quit(index)
    wait_shown({ repo:path("g") }, "both closed")
  end)

  it("closing the file's window closes the index side", function()
    local repo = modified()
    vim.cmd("Gvdiffsplit")
    quit(repo:path("f"))
    wait_shown({ repo:path("g") }, "both closed")
  end)

  it("closing either side of a staged file's diff from the summary closes both", function()
    local repo, index = modified()
    repo:git("add", "f")
    local head = object.format(repo.root .. "/.git", repo:rev("HEAD"), "f")
    for _, side in ipairs({ index, head }) do
      vim.cmd("only")
      vim.cmd("Git")
      H.wait(function()
        return H.find_line("f$")
      end, "summary")
      local summary = vim.api.nvim_buf_get_name(0)
      vim.api.nvim_win_set_cursor(0, { H.find_line("f$"), 0 })
      H.feed("dv")
      assert.equals(3, #shown())
      quit(side)
      wait_shown({ summary }, "both closed")
      vim.cmd("split " .. repo:path("g"))
    end
  end)

  it("keeps the file when the tab has no other window", function()
    local repo, index = modified()
    vim.cmd("only")
    vim.cmd("Gvdiffsplit")
    quit(index)
    flush()
    assert.same({ repo:path("f") }, shown())
    assert.is_false(vim.wo.diff)
  end)

  it("a three-way diff alone in the tab keeps the file, not the other side", function()
    local repo, ours = conflict()
    quit(ours)
    wait_shown({ repo:path("f") }, "theirs closed")
    local again, _, theirs = conflict()
    quit(theirs)
    wait_shown({ again:path("f") }, "ours closed")
  end)

  it("leaves a window alone that shows another file by then", function()
    local repo, index = modified()
    vim.cmd("Gvdiffsplit")
    vim.api.nvim_set_current_win(win_of(repo:path("f")))
    vim.cmd("edit " .. repo:path("other"))
    quit(index)
    flush()
    assert.same({ repo:path("g"), repo:path("other") }, shown())
  end)

  it("closing a window that shows another file by then closes nothing else", function()
    local repo, index = modified()
    vim.cmd("Gvdiffsplit")
    vim.api.nvim_set_current_win(win_of(index))
    vim.cmd("edit " .. repo:path("other"))
    quit(repo:path("other"))
    flush()
    assert.same({ repo:path("g"), repo:path("f") }, shown())
  end)

  it("never drops unsaved changes: without 'hidden' the file stays", function()
    local repo, index = modified()
    vim.cmd("Gvdiffsplit")
    vim.o.hidden = false
    local file = win_of(repo:path("f"))
    vim.api.nvim_buf_set_lines(vim.api.nvim_win_get_buf(file), 0, 1, false, { "edited" })
    quit(index)
    flush()
    assert.same({ repo:path("g"), repo:path("f") }, shown())
    assert.is_true(vim.bo[vim.api.nvim_win_get_buf(file)].modified)
  end)

  it("dq in a side window ends the diff and keeps the file", function()
    local repo, index = modified()
    vim.cmd("Gvdiffsplit")
    vim.api.nvim_set_current_win(win_of(index))
    H.feed("dq")
    flush()
    assert.same({ repo:path("g"), repo:path("f") }, shown())
  end)

  it("a diff opened from the index blob keeps the file as well", function()
    local repo, index = modified()
    vim.cmd("only")
    vim.cmd("edit " .. index)
    vim.cmd("Gvdiffsplit")
    quit(index)
    flush()
    assert.same({ repo:path("f") }, shown())
  end)
end)
