local H = require("helpers")
local object = require("nvim-fugitive.object")

describe("Vimscript API", function()
  local repo
  before_each(function()
    H.reset_ui()
    repo = H.repo({ files = { ["dir/f"] = "x\n" } })
    repo:git("remote", "add", "origin", "https://example.com/r.git")
    vim.cmd("cd " .. repo.root)
  end)

  it("answers the common questions", function()
    vim.cmd("edit dir/f")
    assert.equals(repo.root .. "/.git", vim.fn.FugitiveGitDir())
    assert.equals(repo.root, vim.fn.FugitiveWorkTree())
    assert.equals("main", vim.fn.FugitiveHead())
    assert.equals("refs/heads/main", vim.fn.FugitiveHead(-1))
    assert.equals("[Git(main)]", vim.fn.FugitiveStatusline())
    assert.equals("main", vim.fn["fugitive#Head"]())
    assert.equals("Test", vim.fn.FugitiveConfigGet("user.name"))
    assert.equals("https://example.com/r.git", vim.fn.FugitiveRemoteUrl("origin"))
    assert.equals(
      object.format(repo.root .. "/.git", "0", "dir/f"),
      vim.fn.FugitiveFind(":0:dir/f")
    )
    assert.equals(repo.root .. "/.git", vim.fn.FugitiveExtractGitDir(repo:path("dir/f")))
    assert.equals(1, vim.fn.FugitiveGitVersion(2, 30))
    local r = vim.fn.FugitiveExecute({ "rev-parse", "HEAD" })
    assert.equals(0, r.exit_status)
    assert.equals(repo:rev("HEAD"), r.stdout[1])
  end)

  it("takes the dir argument as a buffer, a dict or a path", function()
    local gd = repo.root .. "/.git"
    vim.cmd("edit dir/f")
    local buf = vim.api.nvim_get_current_buf()
    vim.cmd("cd /")
    assert.equals(gd, vim.fn.FugitiveGitDir(buf))
    assert.equals("", vim.fn.FugitiveGitDir(99999))
    assert.equals(gd, vim.fn.FugitiveGitDir({ git_dir = gd }))
    assert.equals(gd, vim.fn.FugitiveGitDir({ fugitive_dir = gd .. "/" }))
    assert.equals(gd, vim.fn.FugitiveGitDir(repo:path("dir")))
    assert.equals(gd, vim.fn.FugitiveCommonDir(gd))
    assert.equals(gd, vim.fn.FugitiveDetect(gd))
    assert.equals(1, vim.fn.FugitiveIsGitDir(gd))
    assert.equals(0, vim.fn.FugitiveIsGitDir(repo.root .. "/dir"))
    assert.equals("x", vim.fn.FugitiveGitPath("x"))
    -- outside any repository
    local tmp = H.tmpdir()
    assert.equals("", vim.fn.FugitiveGitDir(tmp))
    assert.equals("", vim.fn.FugitiveCommonDir(tmp))
    assert.equals("", vim.fn.FugitiveHead(0, tmp))
    assert.equals("", vim.fn.FugitiveFind("HEAD", tmp))
    assert.equals("", vim.fn.FugitiveRemoteUrl("", tmp))
    assert.same({}, vim.fn.FugitiveConfigGetAll("user.name", tmp))
    assert.equals("", vim.fn.FugitiveExtractGitDir(tmp))
    assert.equals("git 'status'", vim.fn.FugitiveShellCommand({ "status" }, tmp))
  end)

  it("reads HEAD in its forms", function()
    local gd = repo.root .. "/.git"
    assert.equals("main", vim.fn.FugitiveHead({ git_dir = gd }))
    assert.equals("refs/heads/main", vim.fn.FugitiveHead(gd, -1))
    local sha = repo:rev("HEAD")
    repo:git("checkout", "-q", "--detach")
    assert.equals(sha, vim.fn.FugitiveHead(-1, gd))
    local f = assert(io.open(gd .. "/HEAD", "w"))
    f:write("garbage\n")
    f:close()
    assert.equals("", vim.fn.FugitiveHead(7, gd))
  end)

  it("parses, finds and makes paths", function()
    local gd = repo.root .. "/.git"
    vim.cmd("edit dir/f")
    local buf = vim.api.nvim_get_current_buf()
    assert.same({ ":(top)dir/f", gd }, vim.fn.FugitiveParse())
    assert.same({ "", "" }, vim.fn.FugitiveParse(""))
    assert.equals(object.format(gd, "0", "dir/f"), vim.fn.FugitiveFind(":0:dir/f", buf))
    assert.equals(repo:path("dir/f"), vim.fn.FugitiveFind(buf))
    assert.equals("", vim.fn.FugitiveReal(""))
    assert.equals(repo:path("dir/f"), vim.fn.FugitivePath(repo:path("dir/f")))
    assert.equals("/x/dir/f", vim.fn.FugitivePath(repo:path("dir/f"), "/x/"))
    assert.equals("./dir/f", vim.fn.FugitivePath(repo:path("dir/f"), "."))
    vim.cmd("cd dir")
    assert.equals("./f", vim.fn.FugitivePath(repo:path("dir/f"), "."))
    repo:write("other/g", "g\n")
    assert.equals(":../other/g", vim.fn.FugitivePath(repo:path("other/g"), ":."))
    local tmp = H.tmpdir() .. "/t"
    assert.equals(tmp, vim.fn.FugitivePath(tmp, "/x/", H.tmpdir()))
    -- the summary, and a commit without a path
    assert.same({ ":", gd }, vim.fn.FugitiveParse("fugitive://" .. gd .. "//"))
    local sha = repo:rev("HEAD")
    assert.equals(repo.root, vim.fn.FugitiveReal(object.format(gd, sha, "")))
  end)

  it("knows remotes, config, results, the git version and changes", function()
    assert.same({ "Test" }, vim.fn.FugitiveConfigGetAll("user.name"))
    repo:git("config", "branch.main.remote", "origin")
    assert.equals("https://example.com/r.git", vim.fn.FugitiveRemoteUrl())
    repo:git("config", "branch.main.remote", ".")
    assert.equals("https://example.com/r.git", vim.fn.FugitiveRemoteUrl(""))
    assert.equals("", vim.fn.FugitiveRemoteUrl("nowhere"))
    local r = vim.fn.FugitiveExecute("status")
    assert.equals(0, r.exit_status)
    assert.truthy(vim.fn.FugitiveGitVersion():match("^%d+%.%d+"))
    assert.equals(0, vim.fn.FugitiveGitVersion(999))
    assert.equals(1, vim.fn.FugitiveGitVersion(1))
    vim.cmd("edit dir/f")
    local cmd = vim.fn.FugitiveShellCommand({ "log", vim.api.nvim_get_current_buf() })
    assert.truthy(cmd:find("'log' 'dir/f'", 1, true))
    local fired = false
    vim.api.nvim_create_autocmd("User", {
      pattern = "FugitiveChanged",
      once = true,
      callback = function()
        fired = true
      end,
    })
    assert.equals("", vim.fn.FugitiveDidChange())
    assert.is_true(fired)
    local before = require("nvim-fugitive.ui.output").get(1)
    vim.cmd("Git rev-parse HEAD")
    H.wait(function()
      local e = require("nvim-fugitive.ui.output").get(1)
      return e ~= before and not e.running
    end)
    local res = vim.fn.FugitiveResult()
    assert.same({ "rev-parse", "HEAD" }, vim.list_slice(res.args, #res.args - 1))
    assert.equals(0, res.exit_status)
    assert.equals(repo:rev("HEAD"), vim.fn.readfile(res.file)[1])
  end)

  it("knows fugitive:// buffers", function()
    local sha = repo:rev("HEAD")
    vim.cmd("edit " .. vim.fn.fnameescape(object.format(repo.root .. "/.git", sha, "dir/f")))
    assert.same({ sha .. ":dir/f", repo.root .. "/.git" }, vim.fn.FugitiveParse())
    assert.equals(repo:path("dir/f"), vim.fn.FugitiveReal())
    assert.equals("[Git:" .. sha:sub(1, 7) .. "(main)]", vim.fn.FugitiveStatusline())
    repo:git("checkout", "-q", "--detach")
    assert.equals("", vim.fn.FugitiveHead())
    assert.equals(sha:sub(1, 7), vim.fn.FugitiveHead(7))
  end)

  it("runs FugitiveExecute callbacks asynchronously", function()
    vim.cmd(
      [[call FugitiveExecute(['rev-parse', 'HEAD'], {r -> execute('let g:fugitive_test_rev = r.stdout[0]')})]]
    )
    H.wait(function()
      return vim.g.fugitive_test_rev ~= nil
    end)
    assert.equals(repo:rev("HEAD"), vim.g.fugitive_test_rev)
  end)

  it("fires upstream's User events", function()
    local seen = {}
    for _, ev in ipairs({
      "FugitiveIndex",
      "FugitiveObject",
      "FugitiveCommit",
      "FugitiveBlob",
      "FugitivePager",
    }) do
      vim.api.nvim_create_autocmd("User", {
        pattern = ev,
        callback = function()
          seen[ev] = true
        end,
      })
    end
    vim.cmd("Git")
    vim.cmd("Gedit @")
    vim.cmd("Gedit @:dir/f")
    local before = require("nvim-fugitive.ui.output").get(1)
    vim.cmd("Git log")
    H.wait(function()
      local e = require("nvim-fugitive.ui.output").get(1)
      return e ~= before and not e.running
    end)
    assert.same({
      FugitiveIndex = true,
      FugitiveObject = true,
      FugitiveCommit = true,
      FugitiveBlob = true,
      FugitivePager = true,
    }, seen)
  end)

  it("gf opens the object under the cursor; <C-W>gf in a tab", function()
    repo:commit("second", { ["dir/f"] = "y\n" })
    vim.cmd("Gedit @")
    local plus = assert(H.find_line("^%+y"))
    vim.api.nvim_win_set_cursor(0, { plus, 0 })
    H.feed("gf")
    assert.equals(
      object.format(repo.root .. "/.git", repo:rev("HEAD"), "dir/f"),
      vim.api.nvim_buf_get_name(0)
    )
    vim.cmd("Gedit @")
    vim.api.nvim_win_set_cursor(0, { 2, 0 }) -- parent line
    H.feed("<C-W>gf")
    assert.equals(2, #vim.api.nvim_list_tabpages())
  end)
end)
