local H = require("helpers")
local summary = require("nvim-fugitive.buffers.summary")

describe("summary window", function()
  local sb, sr
  before_each(function()
    H.reset_ui()
    sb, sr = vim.o.splitbelow, vim.o.splitright
  end)
  after_each(function()
    vim.o.splitbelow, vim.o.splitright = sb, sr
    require("nvim-fugitive.config").set({})
  end)

  local function open()
    local repo = H.repo({ files = { ["a"] = "a\n" } })
    vim.cmd("cd " .. vim.fn.fnameescape(repo.root))
    vim.cmd("edit a")
    vim.cmd("vsplit")
    vim.cmd("Git")
    return vim.api.nvim_get_current_win()
  end

  it("spans the tab across the top, like upstream, from a vertical split", function()
    vim.o.splitbelow = false
    local win = open()
    assert.equals(vim.o.columns, vim.api.nvim_win_get_width(win))
    assert.same({ 0, 0 }, vim.api.nvim_win_get_position(win))
    assert.equals(3, #vim.api.nvim_tabpage_list_wins(0))
  end)

  it("goes across the bottom with 'splitbelow'", function()
    vim.o.splitbelow = true
    local win = open()
    assert.equals(vim.o.columns, vim.api.nvim_win_get_width(win))
    assert.is_true(vim.api.nvim_win_get_position(win)[1] > 0)
  end)

  it("spans the height to the left with window = vsplit, and keeps given positions", function()
    vim.o.splitright = false
    require("nvim-fugitive.config").set({ summary = { window = "vsplit" } })
    local win = open()
    assert.same({ 0, 0 }, vim.api.nvim_win_get_position(win))
    assert.equals("botright vertical", summary.edge("botright vertical"))
    assert.equals("topleft vertical", summary.edge("vertical"))
    assert.equals("tab", summary.edge("tab"))
  end)

  describe("size", function()
    local lines, columns
    before_each(function()
      lines, columns = vim.o.lines, vim.o.columns
      vim.o.lines, vim.o.columns = 81, 200
    end)
    after_each(function()
      vim.o.lines, vim.o.columns = lines, columns
    end)
    local function usable_height()
      return vim.o.lines - vim.o.cmdheight
    end

    it("is 20% of the height by default, and stays when windows open", function()
      local win = open()
      assert.equals(math.floor(usable_height() * 0.2 + 0.5), vim.api.nvim_win_get_height(win))
      assert.is_true(vim.wo[win].winfixheight)
      local h = vim.api.nvim_win_get_height(win)
      vim.cmd("wincmd j | split | wincmd =")
      assert.equals(h, vim.api.nvim_win_get_height(win))
    end)

    it("is 20% of the width with window = vsplit", function()
      require("nvim-fugitive.config").set({ summary = { window = "vsplit" } })
      local win = open()
      assert.equals(40, vim.api.nvim_win_get_width(win))
      assert.is_true(vim.wo[win].winfixwidth)
    end)

    it("takes lines, and false gives half", function()
      require("nvim-fugitive.config").set({ summary = { size = 15 } })
      assert.equals(15, vim.api.nvim_win_get_height(open()))
      vim.cmd("only")
      require("nvim-fugitive.config").set({ summary = { size = false } })
      local win = open()
      assert.is_false(vim.wo[win].winfixheight)
      assert.is_true(math.abs(vim.api.nvim_win_get_height(win) - usable_height() / 2) <= 2)
    end)

    it("is never smaller than 10 lines", function()
      require("nvim-fugitive.config").set({ summary = { size = 0.05 } })
      assert.equals(10, vim.api.nvim_win_get_height(open()))
    end)

    it("rejects nonsense", function()
      assert.has_error(function()
        require("nvim-fugitive.config").set({ summary = { size = "big" } })
      end)
    end)
  end)
end)
