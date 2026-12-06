-- `make style`: check the plugin code against CONTRIBUTING.md "Code style".
--
-- Run with `nvim -l scripts/style.lua [files…]` from the repository root
-- (default: every Lua file of lua/, plugin/ and ftplugin/). Reports:
--   - files over 700 lines (over 500 as a note);
--   - top-level functions over 70 counted lines (over 50 as a note), where a
--     table constructor counts as one line plus the functions inside it;
--   - module returns other than a name, a call on names, or a small table or
--     function (at most 10 lines);
--   - multi-line functions inside tables, as a hint (a data entry should only
--     wire to its behaviour).
-- Entries in .style-allow (a path, or path:function) are kept on purpose: the
-- reason is in the PR that added them. With STYLE_STRICT=1, anything over a
-- limit that is not allowed makes the run fail.
local root = vim.fn.getcwd()

local M = {}

---Lines a node spans; a node ending at column 0 stops on the line before.
local function span(node)
  local sr, _, er, ec = node:range()
  if ec == 0 and er > sr then
    er = er - 1
  end
  return er - sr + 1
end

local count

---Counted lines of the functions defined (outermost) inside a table.
local function functions_in(tbl)
  local sum = 0
  for child in tbl:iter_children() do
    if child:type() == "function_definition" then
      sum = sum + count(child)
    elseif child:named() then
      sum = sum + functions_in(child)
    end
  end
  return sum
end

---How much the table constructors under `node` change its raw length.
local function table_adjustment(node)
  local delta = 0
  for child in node:iter_children() do
    if child:type() == "table_constructor" then
      delta = delta - (span(child) - 1) + functions_in(child)
    else
      delta = delta + table_adjustment(child)
    end
  end
  return delta
end

---The counted length of a function (or the statement defining it).
function count(node)
  return span(node) + table_adjustment(node)
end

---The function a top-level statement defines, if any (not inside a table).
local function defined_function(stmt)
  local kind = stmt:type()
  if kind == "function_declaration" then
    return stmt
  end
  if kind ~= "variable_declaration" and kind ~= "assignment_statement" then
    return nil
  end
  local found
  local function find(node)
    for child in node:iter_children() do
      if child:type() == "function_definition" then
        found = found or child
      elseif child:type() ~= "table_constructor" then
        find(child)
      end
    end
  end
  find(stmt)
  return found and stmt or nil
end

local function name_of(stmt, src)
  if stmt:type() == "function_declaration" then
    local name = stmt:field("name")[1]
    return name and vim.treesitter.get_node_text(name, src) or "?"
  end
  local text = vim.treesitter.get_node_text(stmt, src)
  return (text:match("^local%s+([%w_.:]+)") or text:match("^([%w_.:]+)") or "?")
end

---Why a `return` statement breaks the rule, or nil.
local function bad_return(stmt)
  local list = stmt:named_child(0)
  local expr = list and (list:type() == "expression_list" and list:named_child(0) or list)
  if not expr or expr:type() == "identifier" then
    return nil
  end
  local kind = expr:type()
  if kind == "function_call" then
    local args = expr:field("arguments")[1]
    for arg in (args and args:iter_children() or function() end) do
      if arg:named() and arg:type() ~= "identifier" and arg:type() ~= "string" then
        return "returns a call with an inline argument"
      end
    end
    return nil
  end
  if (kind == "table_constructor" or kind == "function_definition") and span(stmt) <= 10 then
    return nil
  end
  return string.format("returns an inline %s of %d lines", kind, span(stmt))
end

---Multi-line functions inside table constructors at any depth.
local function table_handlers(node, in_table, out)
  for child in node:iter_children() do
    if in_table and child:type() == "function_definition" and span(child) > 4 then
      table.insert(out, { line = child:range() + 1, lines = span(child) })
    else
      table_handlers(child, in_table or child:type() == "table_constructor", out)
    end
  end
  return out
end

---Check one file.
---@return {kind: string, level: "limit"|"note"|"hint", key: string, text: string}[]
function M.check_file(path)
  local lines = vim.fn.readfile(path)
  local src = table.concat(lines, "\n")
  local tree = vim.treesitter.get_string_parser(src, "lua"):parse()[1]
  local out = {}
  local function add(level, key, text)
    table.insert(out, { level = level, key = key, text = text })
  end
  if #lines > 700 then
    add("limit", path, string.format("%s: %d lines (over 700)", path, #lines))
  elseif #lines > 500 then
    add("note", path, string.format("%s: %d lines (over 500)", path, #lines))
  end
  for stmt in tree:root():iter_children() do
    local fn = defined_function(stmt)
    if fn then
      local name, n = name_of(fn, src), count(fn)
      local where = string.format("%s:%d %s", path, fn:range() + 1, name)
      if n > 70 then
        add("limit", path .. ":" .. name, string.format("%s: %d lines (over 70)", where, n))
      elseif n > 50 then
        add("note", path .. ":" .. name, string.format("%s: %d lines (over 50)", where, n))
      end
    elseif stmt:type() == "return_statement" then
      local why = bad_return(stmt)
      if why then
        add("limit", path .. ":return", string.format("%s:%d %s", path, stmt:range() + 1, why))
      end
    end
  end
  for _, h in ipairs(table_handlers(tree:root(), false, {})) do
    add(
      "hint",
      path,
      string.format("%s:%d handler of %d lines inside a table", path, h.line, h.lines)
    )
  end
  return out
end

local function read_allowed()
  local allowed = {}
  if vim.fn.filereadable(root .. "/.style-allow") == 1 then
    for _, l in ipairs(vim.fn.readfile(root .. "/.style-allow")) do
      local key = vim.trim((l:gsub("#.*$", "")))
      if key ~= "" then
        allowed[key] = true
      end
    end
  end
  return allowed
end

local function default_files()
  local res = vim
    .system({ "git", "ls-files", "lua/*.lua", "plugin/*.lua", "ftplugin/*.lua" }, { text = true })
    :wait()
  return vim.split(vim.trim(res.stdout or ""), "\n", { trimempty = true })
end

function M.main(files)
  local allowed = read_allowed()
  local by_level = { limit = {}, allowed = {}, note = {}, hint = {} }
  for _, f in ipairs(#files > 0 and files or default_files()) do
    for _, finding in ipairs(M.check_file(f)) do
      local level = finding.level
      if level == "limit" and allowed[finding.key] then
        level = "allowed"
      end
      table.insert(by_level[level], finding.text)
    end
  end
  local sections = {
    { "limit", "Over a limit" },
    { "allowed", "Over a limit, kept on purpose (.style-allow)" },
    { "note", "Accepted, though shorter is preferred" },
    { "hint", "Hints" },
  }
  for _, s in ipairs(sections) do
    local list = by_level[s[1]]
    if #list > 0 then
      io.write(string.format("%s (%d):\n  %s\n", s[2], #list, table.concat(list, "\n  ")))
    end
  end
  local over = #by_level.limit
  io.write(string.format("style: %d over a limit\n", over))
  return (over > 0 and vim.env.STYLE_STRICT == "1") and 1 or 0
end

local code = M.main(arg or {})
os.exit(code)
