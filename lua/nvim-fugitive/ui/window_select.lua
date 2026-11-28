---@mod nvim-fugitive.ui.window_select Which window an open from the summary replaces.
---
---Kept on its own so the way of choosing can be replaced. `select` gets the
---candidate windows (one per fugitive diff, see diffsplit.lua) and returns
---the chosen one, or nil when the user cancelled. How it asks is
---`config.summary.target`:
---  "window-picker"  s1n7ax/nvim-window-picker; "builtin" when not installed
---  "builtin"        a letter in each candidate's statusline, like nvim-tree
---  "upstream"       no question: vim-fugitive's choice (the caller's own)

local M = {}

M.chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890"

local warned = false

---Ask with a letter in each window's statusline (nvim-tree's picker).
---@param wins integer[]
---@return integer?
function M.builtin(wins)
  local laststatus = vim.o.laststatus
  ---@type table<integer, string>
  local saved = {}
  local labels = {}
  vim.o.laststatus = 2
  for i, win in ipairs(wins) do
    local char = M.chars:sub(i, i)
    if char == "" then
      break
    end
    labels[char] = win
    -- the window's own value ("" when it uses the global one)
    saved[win] = vim.api.nvim_get_option_value("statusline", { win = win, scope = "local" })
    vim.wo[win].statusline = "%#FugitiveWindowPicker#%=" .. char .. "%="
  end
  vim.cmd("redraw")
  local ok, key = pcall(vim.fn.getcharstr)
  for win, value in pairs(saved) do
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_set_option_value("statusline", value, { win = win, scope = "local" })
    end
  end
  vim.o.laststatus = laststatus
  vim.cmd("redraw")
  if not ok or type(key) ~= "string" then
    return nil
  end
  return labels[key:upper()]
end

---Ask with nvim-window-picker, or nil when it is not installed.
---@param wins integer[]
---@return boolean asked, integer? win
function M.window_picker(wins)
  local ok, picker = pcall(require, "window-picker")
  if not ok then
    return false
  end
  local keep = {}
  for _, w in ipairs(wins) do
    keep[w] = true
  end
  local win = picker.pick_window({
    filter_func = function(ids)
      return vim.tbl_filter(function(w)
        return keep[w]
      end, ids)
    end,
    filter_rules = { autoselect_one = true, include_current_win = false },
  })
  return true, win
end

---The window to replace among `wins`, nil when cancelled.
---@param wins integer[] at least two
---@param how "window-picker"|"builtin"|"upstream" (as "builtin" but for the first)
---@return integer?
function M.select(wins, how)
  if how == "window-picker" then
    local asked, win = M.window_picker(wins)
    if asked then
      return win
    end
    if not warned then
      warned = true
      require("nvim-fugitive.ui.notify").info(
        "nvim-window-picker is not installed: using the builtin picker"
      )
    end
  end
  return M.builtin(wins)
end

vim.api.nvim_set_hl(0, "FugitiveWindowPicker", { default = true, link = "IncSearch" })

return M
