local H = require("helpers")
local output = require("nvim-fugitive.ui.output")
local config = require("nvim-fugitive.config")

local function wait_done(before)
  H.wait(function()
    local e = output.get(1)
    return e and e ~= before and not e.running
  end, "command completion", 10000)
  return output.get(1)
end

local function float_wins()
  return vim.tbl_filter(function(w)
    return vim.api.nvim_win_get_config(w).relative ~= ""
  end, vim.api.nvim_list_wins())
end

describe("pager commands that fail, and commands with no subcommand", function()
  local log, restore
  before_each(function()
    H.reset_ui()
    log, restore = H.capture_notify()
  end)
  after_each(function()
    restore()
    config.set({})
  end)

  local function settle()
    vim.wait(100)
  end

  it("a short failure closes the empty pager and notifies", function()
    local repo = H.repo({ files = { a = "a\n" } })
    vim.cmd("cd " .. repo.root)
    local before = output.get(1)
    vim.cmd("Git log nosuchref")
    assert.are_not.equal(0, wait_done(before).code)
    settle()
    assert.equals(0, #float_wins())
    assert.truthy(log[#log] and log[#log].msg:match("nosuchref"), vim.inspect(log))
  end)

  it("a long failure stays in the pager under its exit code", function()
    config.set({ notify = { max_lines = 0 } })
    local repo = H.repo({ files = { a = "a\n" } })
    vim.cmd("cd " .. repo.root)
    local before = output.get(1)
    vim.cmd("Git log nosuchref")
    wait_done(before)
    H.wait(function()
      return H.find_line("^# exit code %d+$") ~= nil
    end, "exit code in the pager")
    assert.equals(1, #float_wins())
  end)

  it("options without a subcommand run as a notification", function()
    local repo = H.repo({ files = { a = "a\n" } })
    vim.cmd("cd " .. repo.root)
    local before = output.get(1)
    vim.cmd("Git --version")
    assert.equals(0, wait_done(before).code)
    settle()
    assert.equals(0, #float_wins())
  end)
end)

describe(":Gclog edge cases", function()
  local log, restore
  before_each(function()
    H.reset_ui()
    log, restore = H.capture_notify()
  end)
  after_each(function()
    restore()
  end)

  it(":{range}Gclog without a file reports it", function()
    local repo = H.repo({ files = { a = "a\n" } })
    vim.cmd("cd " .. repo.root)
    vim.cmd("enew")
    vim.cmd("1,1Gclog")
    assert.equals(":{range}Gclog needs a file", log[#log].msg)
  end)

  it(":{range}Gclog on a blob at a commit logs from that commit", function()
    local repo = H.repo({ files = { a = "a\nb\n" } })
    local first = repo:rev("HEAD")
    repo:commit("later", { a = "A\nb\n" })
    vim.cmd("cd " .. repo.root)
    vim.cmd(
      "edit "
        .. vim.fn.fnameescape(
          require("nvim-fugitive.object").format(repo.root .. "/.git", first, "a")
        )
    )
    vim.cmd("1,1Gclog")
    H.wait(function()
      return #vim.fn.getqflist() > 0
    end, "quickfix")
    local titles = vim.tbl_map(function(i)
      return i.text
    end, vim.fn.getqflist())
    assert.falsy(table.concat(titles, "\n"):match("later"), vim.inspect(titles))
  end)

  it("reports a log with no commits", function()
    local repo = H.repo({ files = { a = "a\n" } })
    vim.cmd("cd " .. repo.root)
    vim.cmd("Gclog --author=nobody-at-all")
    H.wait(function()
      return log[#log] and log[#log].msg == "no commits"
    end, "no commits warning")
  end)
end)
