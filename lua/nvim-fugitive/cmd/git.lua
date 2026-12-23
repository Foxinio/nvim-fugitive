---@mod nvim-fugitive.cmd.git The `:Git` dispatcher.
---
---`:Git` with no arguments opens the summary buffer. Otherwise the argument
---list is classified (fugitive.cmd.routes) and sent down one of the routes:
---notify, float, task (overseer), terminal or editor-first. `:Git!` runs in
---the background, where the editor shim refuses to edit.

local argv = require("nvim-fugitive.cmd.argv")
local routes = require("nvim-fugitive.cmd.routes")
local notify = require("nvim-fugitive.ui.notify")
local output = require("nvim-fugitive.ui.output")

local M = {}

---Split a command line into words (see argv.split_args).
M.split_args = argv.split_args

---The current buffer's path as git sees it: repo-relative work-tree path, or
---the object name for fugitive:// buffers.
---@param repo fugitive.Repo
---@param buf integer
---@return string?
function M.buf_path(repo, buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return nil
  end
  local obj = require("nvim-fugitive.object").parse(name)
  if obj then
    return obj.path and require("nvim-fugitive.object").git_name(obj) or obj.commit
  end
  return repo:rel(name)
end

---Expand `%` and `#` words.
---@param args string[]
---@param repo fugitive.Repo
---@return string[]
function M.expand(args, repo)
  local out = {}
  for _, a in ipairs(args) do
    if a == "%" then
      table.insert(out, M.buf_path(repo, vim.api.nvim_get_current_buf()) or a)
    elseif a == "#" then
      local alt = vim.fn.bufnr("#")
      table.insert(out, alt > 0 and M.buf_path(repo, alt) or a)
    else
      table.insert(out, a)
    end
  end
  return out
end

---`:Git blame -L 1,5` or a blame routed to a pager names no file: blame the
---current buffer's like upstream, instead of letting git print its usage.
---@param repo fugitive.Repo
---@param args string[] full `:Git` arguments
---@param rest string[] the arguments after `blame`
---@return string[]
function M.blame_file_args(repo, args, rest)
  if vim.tbl_contains(rest, "--") then
    return args
  end
  local positionals = argv.positionals(rest, "blame")
  for _, p in ipairs(positionals) do
    local abs = p:match("^/") and p or (repo.worktree and repo.worktree .. "/" .. p)
    if (abs and vim.uv.fs_stat(abs)) or vim.uv.fs_stat(p) then
      return args
    end
  end
  local buf = vim.api.nvim_get_current_buf()
  local object = require("nvim-fugitive.object")
  local obj = object.parse(vim.api.nvim_buf_get_name(buf))
  local out = vim.deepcopy(args)
  if obj then
    if not obj.path or obj.path == "" then
      return args
    end
    -- a blob at a commit: blame at that commit unless a revision was given
    if #positionals == 0 and obj.commit:match("^%x+$") and #obj.commit >= 40 then
      table.insert(out, obj.commit)
    end
    vim.list_extend(out, { "--", obj.path })
    return out
  end
  local path = M.buf_path(repo, buf)
  if not path or path == "" then
    return args
  end
  vim.list_extend(out, { "--", path })
  return out
end

---Expansion of a git alias: its words, or `{}` and the shell command for a
---shell (`!`) alias; nil when `name` is not an alias.
---@param repo fugitive.Repo
---@return fun(name: string): string[]?, string?
function M.alias_resolver(repo)
  return function(name)
    local value = repo:config("alias." .. name)
    -- git ignores aliases that would hide one of its own commands
    if not value or vim.tbl_contains(require("nvim-fugitive.cmd.complete").commands(), name) then
      return nil
    end
    if value:sub(1, 1) == "!" then
      return {}, value:sub(2)
    end
    return M.split_args(value)
  end
end

---Is `name` something git can run: a builtin, a `git-<name>` on PATH or an
---alias? (Unknown when git cannot list its commands.)
---@param repo fugitive.Repo
---@param name string
---@return boolean
function M.is_command(repo, name)
  if routes.subcommands[name] or repo:config("alias." .. name) then
    return true
  end
  local commands = require("nvim-fugitive.cmd.complete").commands()
  return #commands == 0 or vim.tbl_contains(commands, name)
end

---Notify-style completion of a finished command.
---@param repo fugitive.Repo
---@param res fugitive.ExecResult
---@param significant boolean notify a success too (errors always notify)
local function finish_notify(repo, res, entry, significant)
  output.finish(entry, res)
  -- a routine command stays silent, but not when it printed something: the
  -- output of `:Git status`, `:Git rev-parse HEAD`, an alias, … is the point
  local printed = vim.trim((res.stdout or "") .. (res.stderr or "")) ~= ""
  notify.result(res, { significant = significant or printed })
  require("nvim-fugitive").changed(repo)
end

---Run a foreground command and notify its output (notify + editor routes).
---@param repo fugitive.Repo
---@param args string[]
---@param opts {mods?: string, on_done?: fun(res: fugitive.ExecResult), significant?: boolean, shell?: table}
---@return fugitive.Job
function M.run_notify(repo, args, opts)
  local job
  local entry
  -- `--no-pager` explicitly asks for the output as a notification
  local significant = opts.significant or routes.is_significant(args) or argv.parse(args).no_pager
  job = repo:run(args, { editor = true, mods = opts.mods, shell = opts.shell }, function(res)
    finish_notify(repo, res, entry, significant)
    if opts.on_done then
      opts.on_done(res)
    end
  end)
  entry = output.start(job.cmd, repo.worktree)
  return job
end

---Run in the background (`:Git!`): no editor, notify when done.
---@param repo fugitive.Repo
---@param args string[]
---@param opts table
---@return fugitive.Job
function M.run_background(repo, args, opts)
  local entry
  -- a background run was asked for explicitly: always report its result
  local job = repo:run(args, { editor = false, shell = opts.shell }, function(res)
    finish_notify(repo, res, entry, true)
    if opts.on_done then
      opts.on_done(res)
    end
  end)
  entry = output.start(job.cmd, repo.worktree)
  return job
end

local pager_filetypes = {
  log = "git",
  show = "git",
  diff = "git",
  reflog = "git",
  whatchanged = "git",
  ["range-diff"] = "git",
  stash = "git",
  grep = "git",
  blame = "fugitiveblame",
}

-- the colour.<cmd> key git consults for a subcommand's output
local color_keys = {
  log = "color.diff",
  show = "color.diff",
  diff = "color.diff",
  reflog = "color.diff",
  whatchanged = "color.diff",
  ["range-diff"] = "color.diff",
  stash = "color.diff",
  branch = "color.branch",
  grep = "color.grep",
  status = "color.status",
  ["show-branch"] = "color.showBranch",
}

local function color_off(value)
  value = value and value:lower()
  return value == "false" or value == "never" or value == "no" or value == "off" or value == "0"
end

---Colour keys to force on for a pager command: git colours its output in a
---terminal unless color.pager, color.<cmd> or color.ui turns it off.
---@param repo fugitive.Repo
---@param sub? string
---@return string[]?
function M.color_keys(repo, sub)
  if color_off(repo:config("color.pager")) then
    return nil
  end
  local key = color_keys[sub or ""]
  local value = key and repo:config(key)
  if value == nil then
    value = repo:config("color.ui")
  end
  if color_off(value) then
    return nil
  end
  local keys = { "color.ui" }
  if key then
    table.insert(keys, key)
  end
  return keys
end

---The output of a pager command as it streams in: kept raw (for
---:FugitiveOutput) and, once the buffer exists, decoded (git's colours
---become highlights) and appended on the next tick.
local function stream_into()
  local float = require("nvim-fugitive.ui.float")
  local ansi = require("nvim-fugitive.ui.ansi")
  local st = { raw = {}, pending = {}, scheduled = false, decoder = ansi.decoder() }
  function st.flush()
    st.scheduled = false
    if #st.pending > 0 and st.buf then
      local text, spans = st.decoder:feed(table.concat(st.pending))
      st.pending = {}
      if vim.api.nvim_buf_is_valid(st.buf) then
        float.append(st.buf, text)
        ansi.apply(st.buf, spans)
      end
    end
  end
  function st.on_stdout(_, data)
    if data then
      table.insert(st.raw, data)
      table.insert(st.pending, data)
      if not st.scheduled then
        st.scheduled = true
        vim.schedule(st.flush)
      end
    end
  end
  return st
end

local function is_empty(buf)
  return buf
    and vim.api.nvim_buf_is_valid(buf)
    and vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "")) == ""
end

---The pager after its command ends: no trailing empty line; a failure's
---message in the float when it is long and nothing was paged, else as a
---notification; an empty pager closes.
local function finish_pager(buf, res)
  local float = require("nvim-fugitive.ui.float")
  if buf and vim.api.nvim_buf_is_valid(buf) then
    vim.b[buf].fugitive_running = false
    local last = vim.api.nvim_buf_get_lines(buf, -2, -1, false)[1]
    if last == "" and vim.api.nvim_buf_line_count(buf) > 1 then
      vim.bo[buf].modifiable = true
      vim.api.nvim_buf_set_lines(buf, -2, -1, false, {})
      vim.bo[buf].modifiable = false
      vim.bo[buf].modified = false
    end
  end
  local empty = is_empty(buf)
  if res.code == 0 then
    if empty then
      float.dismiss(buf)
    end
    return
  end
  local lines = vim.split(vim.trim(res.stderr), "\n", { plain = true })
  if empty and #lines > require("nvim-fugitive.config").get().notify.max_lines then
    float.set(buf, vim.list_extend({ "# exit code " .. res.code }, lines))
    return
  end
  if empty then
    float.dismiss(buf)
  end
  notify.result(res)
end

---The pager window of a running job: titled with the command, `<C-c>`
---cancels it, with the maps of pager buffers.
local function open_pager(repo, args, opts, job)
  local title = "git " .. table.concat(args, " ")
  if opts.shell and opts.shell.tail ~= "" then
    title = title .. " " .. opts.shell.tail
  end
  local buf = require("nvim-fugitive.ui.float").show({}, {
    title = title,
    mods = opts.mods,
    window = opts.window,
    filetype = pager_filetypes[opts.sub or ""],
    on_cancel = function()
      if job.editor_id then
        require("nvim-fugitive.buffers.editor").cancel(job.editor_id)
      end
      job:kill("sigterm")
      notify.warn(title .. ": cancelled")
    end,
  })
  vim.b[buf].fugitive_running = true
  vim.b[buf].git_dir = repo.git_dir
  require("nvim-fugitive.buffers.reader").setup_pager(buf, repo)
  require("nvim-fugitive.api").event("FugitivePager", buf)
  return buf
end

---Run a pager-type command; stream its output into the float (or a split
---with window modifiers). `<C-c>` in the pager cancels it.
---@param repo fugitive.Repo
---@param args string[]
---@param opts {mods?: string, sub?: string, window?: string, shell?: table}
---@return fugitive.Job
function M.run_float(repo, args, opts)
  local ansi = require("nvim-fugitive.ui.ansi")
  local stream = stream_into()
  local entry
  local job = repo:run(args, {
    editor = true,
    mods = opts.mods,
    env = { MANPAGER = vim.fn.executable("col") == 1 and "col -b" or "cat" },
    shell = opts.shell,
    -- colours only when term-color-parser.nvim can show them
    color = ansi.available() and M.color_keys(repo, opts.sub) or nil,
    on_stdout = stream.on_stdout,
  }, function(res)
    stream.flush()
    -- the streamed text is authoritative (with its colours, for
    -- :FugitiveOutput); vim.system returns nil stdout when a callback
    -- consumed it
    if res.stdout == "" then
      res.stdout = table.concat(stream.raw)
    end
    output.finish(entry, res)
    finish_pager(stream.buf, res)
  end)
  entry = output.start(job.cmd, repo.worktree)
  stream.buf = open_pager(repo, args, opts, job)
  return job
end

---Add the configured default arguments (`args`) to a command: those of its
---subcommand right after the subcommand word, those of a "sub word" key
---right after that word. An alias gets those of the command it runs; shell
---aliases get none. Arguments already present are not added again, and the
---user's own come after, so a later `--no-…` still wins.
---@param repo fugitive.Repo
---@param args string[]
---@param cls? fugitive.Classification `args` already classified
---@return string[] args the same table when nothing is added
function M.default_args(repo, args, cls)
  local defaults = require("nvim-fugitive.config").get().args
  if next(defaults) == nil then
    return args
  end
  cls = cls or routes.classify(args, { aliases = M.alias_resolver(repo) })
  if not cls.sub or cls.shell then
    return args
  end
  -- the subcommand (or alias) word, and its first positional
  local at = #cls.parsed.globals + 1
  local first = argv.scan(cls.sub, cls.parsed.rest).at[1]
  local word_at = first and at + first
  local present = {}
  for i = 1, #args do
    if args[i] == "--" then
      break
    end
    present[args[i]] = true
  end
  local function missing(list)
    return vim.tbl_filter(function(a)
      return not present[a]
    end, list or {})
  end
  local word = word_at and missing(defaults[cls.sub .. " " .. args[word_at]]) or {}
  local own = missing(defaults[cls.sub])
  if #word == 0 and #own == 0 then
    return args
  end
  local out = vim.deepcopy(args)
  -- the later position first, so the earlier index stays valid
  for i, a in ipairs(word) do
    table.insert(out, word_at + i, a)
  end
  for i, a in ipairs(own) do
    table.insert(out, at + i, a)
  end
  return out
end

---Run a classified command where its route sends it.
local function run_route(repo, args, cls, opts)
  if cls.route == "blame" then
    return require("nvim-fugitive.buffers.blame").open({
      flags = cls.parsed.rest,
      mods = opts.mods,
      repo = repo,
    })
  elseif routes.is_pager(cls.route) then
    if cls.sub == "blame" and not cls.shell then
      args = M.blame_file_args(repo, args, cls.parsed.rest)
    end
    return M.run_float(repo, args, { mods = opts.mods, sub = cls.sub, window = cls.route })
  elseif cls.route == "overseer" then
    return require("nvim-fugitive.integrations.overseer").run(
      repo,
      args,
      { mods = opts.mods, on_done = opts.on_done }
    )
  elseif cls.route == "term" then
    return require("nvim-fugitive.ui.terminal").run(repo, args, {
      mods = opts.mods,
      on_exit = function()
        require("nvim-fugitive").changed(repo)
      end,
    })
  else
    -- "notification" and "editor": both run in the foreground with the
    -- editor service; editor-first commands report once the editor closed.
    -- A command the user routed here explicitly always shows its output.
    return M.run_notify(
      repo,
      args,
      { mods = opts.mods, on_done = opts.on_done, significant = cls.explicit }
    )
  end
end

---Dispatch `:Git {args}`.
---@param args string[]
---@param opts? {bang?: boolean, mods?: string, buf?: integer, repo?: fugitive.Repo, skip_picker?: boolean, on_done?: fun(res: fugitive.ExecResult), shell?: {tail: string, raw: table<string, string>}}
---@return fugitive.Job|integer|nil
function M.run(args, opts)
  opts = opts or {}
  local repo = opts.repo or require("nvim-fugitive.git.repo").require(opts.buf)
  if not repo then
    return nil
  end
  if #args == 0 then
    return require("nvim-fugitive.buffers.summary").open(repo, { mods = opts.mods })
  end
  args = M.expand(args, repo)
  if opts.shell then
    return M.run_shell(repo, args, opts)
  end

  -- subcommands fugitive implements itself (! = do not jump, like upstream)
  if args[1] == "difftool" or args[1] == "mergetool" then
    local dt = require("nvim-fugitive.cmd.difftool")
    return dt[args[1]](repo, vim.list_slice(args, 2), { bang = opts.bang })
  end
  -- fugitive's own pseudo subcommands
  if args[1] == "restore-discard" then
    return require("nvim-fugitive.discard").restore_latest(repo, args[2])
  end

  if not opts.bang and not opts.skip_picker then
    local trigger = routes.picker_trigger(args)
    if trigger then
      return require("nvim-fugitive.integrations.telescope").input(repo, trigger, function(ref)
        local full = vim.list_extend(vim.deepcopy(args), type(ref) == "table" and ref or { ref })
        M.run(full, vim.tbl_extend("force", opts, { repo = repo, skip_picker = true }))
      end)
    end
  end

  local sub = argv.parse(args).sub
  if sub and not M.is_command(repo, sub) then
    notify.error(string.format("'%s' is not a git command or a defined alias (alias.%s)", sub, sub))
    return nil
  end

  -- subcommands the user hands to gitsigns (:Git! still runs git)
  if not opts.bang and require("nvim-fugitive.integrations.gitsigns").try(repo, args) then
    return nil
  end

  if opts.bang then
    return M.run_background(repo, args, { on_done = opts.on_done })
  end

  -- :Git! runs exactly what was typed; everything else gets the defaults
  local aliases = M.alias_resolver(repo)
  local cls = routes.classify(args, { aliases = aliases })
  local with_defaults = M.default_args(repo, args, cls)
  if with_defaults ~= args then
    args = with_defaults
    cls = routes.classify(args, { aliases = aliases })
  end
  return run_route(repo, args, cls, opts)
end

---`:Git` with shell syntax (`argv.shell_split`): run through 'shell', routed
---like the same command without it, except that output sent elsewhere
---(`> file`) notifies instead of paging, and fugitive's own buffers
---(blame, difftool) are not used.
---@param repo fugitive.Repo
---@param args string[] expanded words of the git part
---@param opts table M.run's, with `shell`
---@return fugitive.Job|integer|nil
function M.run_shell(repo, args, opts)
  local shell = opts.shell
  if args[1] == "difftool" or args[1] == "mergetool" or args[1] == "restore-discard" then
    notify.error(
      string.format("git %s: shell syntax (%s) is not supported here", args[1], shell.tail)
    )
    return nil
  end
  if opts.bang then
    return M.run_background(repo, args, { on_done = opts.on_done, shell = shell })
  end
  local aliases = M.alias_resolver(repo)
  local cls = routes.classify(args, { aliases = aliases })
  local with_defaults = M.default_args(repo, args, cls)
  if with_defaults ~= args then
    args = with_defaults
    cls = routes.classify(args, { aliases = aliases })
  end
  if cls.route == "term" then
    return require("nvim-fugitive.ui.terminal").run(repo, args, {
      mods = opts.mods,
      shell = shell,
      on_exit = function()
        require("nvim-fugitive").changed(repo)
      end,
    })
  end
  local pager = cls.route == "blame" or routes.is_pager(cls.route)
  if pager and not argv.redirects_stdout(shell.tail) then
    local window = cls.route ~= "blame" and cls.route or nil
    return M.run_float(
      repo,
      args,
      { mods = opts.mods, sub = cls.sub, window = window, shell = shell }
    )
  end
  return M.run_notify(repo, args, {
    mods = opts.mods,
    on_done = opts.on_done,
    significant = cls.explicit,
    shell = shell,
  })
end

---Split a command line at the first unquoted, unescaped `|` (upstream
---lets `:Git` chain commands that way; `\|` is a literal bar).
---@param str string
---@return string first, string? rest
function M.split_bar(str)
  local quote
  local i = 1
  while i <= #str do
    local c = str:sub(i, i)
    if c == "\\" then
      i = i + 1
    elseif quote then
      if c == quote then
        quote = nil
      end
    elseif c == "'" or c == '"' then
      quote = c
    elseif c == "|" then
      return str:sub(1, i - 1), vim.trim(str:sub(i + 1))
    end
    i = i + 1
  end
  return str, nil
end

---Entry point of the :Git user command.
---@param cmd table nvim_create_user_command callback argument
function M.command(cmd)
  local first, rest = M.split_bar(cmd.args or "")
  local args = M.split_args(first)
  local shell = argv.shell_split(first)
  if shell then
    args = shell.words
  end
  local on_done
  if rest and rest ~= "" then
    on_done = function(res)
      if res.code == 0 then
        vim.cmd(rest)
      end
    end
  end
  local ok, job = pcall(M.run, args, {
    bang = cmd.bang,
    mods = cmd.mods,
    on_done = on_done,
    shell = shell and { tail = shell.tail, raw = shell.raw },
  })
  if not ok then
    notify.error(tostring(job))
    return
  end
  -- routes without completion callbacks: run the rest right away
  if rest and rest ~= "" and (type(job) ~= "table" or not job.cmd) then
    vim.cmd(rest)
  end
end

return M
