local H = require("helpers")
local summary = require("nvim-fugitive.buffers.summary")
local animation = require("nvim-fugitive.animation")
local config = require("nvim-fugitive.config")

---A repo with `n` commits on top of the initial one, and an untracked file.
local function history(n)
  local repo = H.repo({ files = { ["f"] = "0\n" } })
  for i = 1, n do
    repo:commit("c" .. i, { ["f"] = i .. "\n" })
  end
  repo:write("u.txt", "u\n")
  return repo
end

local function open(repo)
  vim.cmd("cd " .. vim.fn.fnameescape(repo.root))
  vim.cmd("Git")
  local buf = vim.api.nvim_get_current_buf()
  H.wait(function()
    local st = summary.state(buf)
    return st and st.tick > 0 and not st.running
  end, "summary")
  return buf, summary.state(buf).repo.git_dir
end

---`git rebase` run outside Neovim, slowed down by an exec step per commit.
local function rebase_outside(repo, n, sleep)
  local cmd = {
    "git",
    "-c",
    "core.editor=true",
    "rebase",
    "-f",
    "-x",
    "sleep " .. sleep,
    "HEAD~" .. n,
  }
  return vim.system(cmd, { cwd = repo.root, text = true })
end

local function staged(repo)
  return repo:git("--no-optional-locks", "status", "--porcelain"):match("A  u.txt") ~= nil
end

local function goto_line(pattern)
  vim.api.nvim_win_set_cursor(0, { assert(H.find_line(pattern), pattern), 0 })
end

describe("summary animation", function()
  before_each(function()
    H.reset_ui()
    H.status_letters()
    animation.reset()
  end)
  after_each(function()
    config.set({})
  end)

  it("simple: changing keys are ignored while git rebases, moving and viewing work", function()
    local repo = history(4)
    local custom = 0
    config.set({
      summary = { status = { letters = true, color = { enabled = false } } },
      maps = {
        summary = {
          ["gX"] = function()
            custom = custom + 1
          end,
        },
      },
    })
    local buf, git_dir = open(repo)
    local proc = rebase_outside(repo, 4, 0.15)
    H.wait(function()
      return animation.active(git_dir)
    end, "animation")
    goto_line("^%? u.txt")
    H.feed("s")
    H.feed("gX")
    assert.is_true(animation.active(git_dir))
    assert.is_false(staged(repo))
    assert.equals(0, custom)
    -- moving works: ) goes to the next item
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    H.feed(")")
    assert.is_true(vim.api.nvim_win_get_cursor(0)[1] > 1)
    -- and opening: gf on the file opens it
    goto_line("^%? u.txt")
    H.feed("gf")
    assert.equals(repo.root .. "/u.txt", vim.api.nvim_buf_get_name(0))
    vim.api.nvim_set_current_buf(buf)
    local res = proc:wait()
    assert.equals(0, res.code, res.stderr)
    H.wait(function()
      return not animation.active(git_dir)
    end, "animation end")
    goto_line("^%? u.txt")
    H.feed("s")
    H.wait(function()
      return staged(repo)
    end, "staged after the rebase")
    H.feed("gX")
    assert.equals(1, custom)
  end)

  it("a change made while index.lock exists animates until the lock goes", function()
    local repo = history(1)
    local _, git_dir = open(repo)
    local lock = git_dir .. "/index.lock"
    vim.fn.writefile({}, lock)
    -- a git process outside Neovim holds the index and moves a ref
    repo:git("update-ref", "refs/heads/other", "HEAD")
    H.wait(function()
      return animation.active(git_dir)
    end, "animation")
    -- past the quiet gap, the lock still holds it
    vim.wait(config.get().watch.settle_quiet + 200)
    assert.is_true(animation.active(git_dir))
    goto_line("^%? u.txt")
    H.feed("s")
    assert.is_false(staged(repo))
    os.remove(lock)
    H.wait(function()
      return not animation.active(git_dir)
    end, "animation end once the lock is gone")
  end)

  it("a command that can't start leaves the keys working", function()
    local repo = history(1)
    local _, git_dir = open(repo)
    local exec = require("nvim-fugitive.git.exec")
    exec.set_runner(function()
      error("no git here")
    end)
    local ok = pcall(vim.cmd, "Git commit --allow-empty -m x")
    exec.set_runner(nil)
    vim.wait(50)
    assert.is_false(animation.active(git_dir), tostring(ok))
  end)

  it("block_input = false: keys work while git rebases", function()
    local repo = history(4)
    local pressed = 0
    config.set({
      summary = { block_input = false, status = { letters = true, color = { enabled = false } } },
      maps = {
        summary = {
          ["gX"] = function()
            pressed = pressed + 1
          end,
        },
      },
    })
    local _, git_dir = open(repo)
    local proc = rebase_outside(repo, 4, 0.15)
    H.wait(function()
      return animation.active(git_dir)
    end, "animation")
    H.feed("gX")
    assert.is_true(animation.active(git_dir))
    assert.equals(1, pressed)
    proc:wait()
  end)

  it("none: the summary renders once, when the rebase is done", function()
    local repo = history(4)
    config.set({
      summary = { animation = "none", status = { letters = true, color = { enabled = false } } },
    })
    local buf, git_dir = open(repo)
    local st = summary.state(buf)
    local proc = rebase_outside(repo, 4, 0.15)
    H.wait(function()
      return animation.active(git_dir)
    end, "animation")
    H.wait(function()
      return not st.running
    end, "idle")
    local tick = st.tick
    assert.equals(0, proc:wait().code)
    vim.wait(100)
    if animation.active(git_dir) then
      assert.equals(tick, st.tick)
    end
    H.wait(function()
      return not animation.active(git_dir) and st.tick > tick and not st.running
    end, "render after the animation")
    local after = st.tick
    vim.wait(400)
    assert.equals(after, st.tick)
  end)

  it("complex: a coloured spinner turns by the title while git rebases", function()
    local repo = history(4)
    config.set({
      summary = { animation = "complex", status = { letters = true, color = { enabled = false } } },
    })
    local buf, git_dir = open(repo)
    local ns = vim.api.nvim_get_namespaces().fugitive_summary_title
    local function title()
      local m = vim.api.nvim_buf_get_extmarks(buf, ns, 0, 0, { details = true })[1]
      return m and m[4].virt_lines[1]
    end
    local proc = rebase_outside(repo, 4, 0.15)
    local frames = {}
    H.wait(function()
      local t = title()
      if t and #t == 3 then
        frames[t[3][1]] = t[3][2]
      end
      return vim.tbl_count(frames) >= 2
    end, "spinner frames")
    for frame, group in pairs(frames) do
      assert.truthy(vim.tbl_contains({ "◐", "◓", "◑", "◒" }, frame))
      assert.truthy(group:match("^FugitiveSpinner%d$"))
    end
    assert.equals("(nvim-fugitive)", title()[1][1])
    proc:wait()
    H.wait(function()
      return not animation.active(git_dir) and #title() == 1
    end, "spinner gone")
  end)

  it("a fugitive :Git rebase animates until it ends", function()
    local repo = history(3)
    local _, git_dir = open(repo)
    local events = {}
    local au = vim.api.nvim_create_autocmd("User", {
      pattern = { "FugitiveAnimationStart", "FugitiveAnimationEnd" },
      callback = function(ev)
        table.insert(events, ev.match)
      end,
    })
    vim.cmd([[Git rebase -f -x "sleep 0.2" HEAD~3]])
    assert.is_true(animation.active(git_dir))
    goto_line("^%? u.txt")
    H.feed("s")
    assert.is_false(staged(repo))
    H.wait(function()
      return not animation.active(git_dir)
    end, "rebase done", 10000)
    vim.api.nvim_del_autocmd(au)
    assert.equals("FugitiveAnimationStart", events[1])
    assert.equals("FugitiveAnimationEnd", events[#events])
  end)

  it("a rebase stopped on a conflict gives the keys back", function()
    local repo = H.repo({ files = { ["f"] = "0\n" } })
    repo:git("checkout", "-q", "-b", "topic")
    repo:commit("topic", { ["f"] = "topic\n" })
    repo:git("checkout", "-q", "main")
    repo:commit("main", { ["f"] = "main\n" })
    repo:git("checkout", "-q", "topic")
    repo:write("u.txt", "u\n")
    local _, git_dir = open(repo)
    vim.cmd("Git rebase main")
    H.wait(function()
      return vim.uv.fs_stat(git_dir .. "/rebase-merge") ~= nil and not animation.active(git_dir)
    end, "stopped on the conflict", 10000)
    H.wait(function()
      return H.find_line("^%? u.txt") ~= nil
    end, "summary shows the stop")
    goto_line("^%? u.txt")
    H.feed("s")
    H.wait(function()
      return staged(repo)
    end, "staged on the stop")
  end)

  it("git waiting in fugitive's editor is not an animation", function()
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    repo:write("a", "A\n")
    repo:git("add", "a")
    repo:write("u.txt", "u\n")
    local sbuf, git_dir = open(repo)
    vim.cmd("Git commit")
    local ebuf
    H.wait(function()
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.b[b].fugitive_editor then
          ebuf = b
          return true
        end
      end
    end, "editor", 10000)
    assert.is_false(animation.active(git_dir))
    vim.api.nvim_set_current_win(vim.fn.win_findbuf(sbuf)[1])
    goto_line("^%? u.txt")
    H.feed("s")
    H.wait(function()
      return repo:git("--no-optional-locks", "status", "--porcelain"):match("A  u.txt") ~= nil
    end, "staged while the editor waits")
    vim.api.nvim_set_current_win(vim.fn.win_findbuf(ebuf)[1])
    vim.cmd("q!")
    H.wait(function()
      return not animation.active(git_dir)
        and require("nvim-fugitive.buffers.editor").pending() == 0
    end, "commit aborted")
  end)
end)
