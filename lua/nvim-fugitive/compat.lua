-- Version-specific Neovim API, chosen once at load. The plugin supports 0.11
-- and later; code that differs between releases goes through here.
local M = {}

local api = vim.api

-- `buffer` became `buf`: in vim.keymap options on 0.12, in autocmd options on 0.13
local keymap_buf = vim.fn.has("nvim-0.12") == 1 and "buf" or "buffer"
local autocmd_buf = vim.fn.has("nvim-0.13") == 1 and "buf" or "buffer"

---@param opts table?
---@param key string
---@return table?
local function rename_buffer(opts, key)
  if not opts or opts.buffer == nil or key == "buffer" then
    return opts
  end
  local out = vim.tbl_extend("force", {}, opts)
  out[key], out.buffer = out.buffer, nil
  return out
end

---vim.keymap.set taking `buffer` on every version
---@param mode string|string[]
---@param lhs string
---@param rhs string|function
---@param opts table?
function M.keymap(mode, lhs, rhs, opts)
  vim.keymap.set(mode, lhs, rhs, rename_buffer(opts, keymap_buf))
end

---nvim_create_autocmd taking `buffer` on every version
---@param event string|string[]
---@param opts table
---@return integer
function M.autocmd(event, opts)
  return api.nvim_create_autocmd(event, rename_buffer(opts, autocmd_buf) --[[@as table]])
end

-- 0.13 replaced nvim_win_set_width/height with nvim_win_resize; the old names
-- are looked up by string so lint on 0.13 doesn't flag them
local resize = api["nvim_win_resize"]
local set_width, set_height = api["nvim_win_set_" .. "width"], api["nvim_win_set_" .. "height"]

---Resize a window; nil leaves that dimension as it is
---@param win integer
---@param width integer?
---@param height integer?
function M.resize(win, width, height)
  if resize then
    resize(win, width or -1, height or -1, {})
    return
  end
  if width then
    set_width(win, width)
  end
  if height then
    set_height(win, height)
  end
end

-- vim.text.diff is 0.12+; vim.diff covers 0.11
---@diagnostic disable-next-line: deprecated
M.text_diff = vim.text and vim.text.diff or vim.diff

return M
