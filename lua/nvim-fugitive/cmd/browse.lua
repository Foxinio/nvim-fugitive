---@mod nvim-fugitive.cmd.browse :GBrowse and the URL provider API (F21, §5.4).
---
---The options dict passed to providers is built exactly like upstream's
---`fugitive#BrowseCommand`, so existing Vimscript handlers in
---`g:fugitive_browse_handlers` (vim-rhubarb, fugitive-gitlab, …) keep
---working. They run first; built-in Lua providers are the fallback.

local object = require("nvim-fugitive.object")
local notify = require("nvim-fugitive.ui.notify")

local M = {}

local url_encode = object.url_encode

---@class fugitive.BrowseOpts
---@field git_dir string
---@field repo {git_dir: string}
---@field remote string
---@field remote_name string
---@field commit string
---@field path string
---@field type string
---@field line1 integer
---@field line2 integer

local function chomp(repo, args)
  local res = repo:sync(args)
  if res.code ~= 0 then
    return nil
  end
  return (res.stdout:gsub("\n.*$", ""))
end

---Upstream's s:RemoteDefault.
local function remote_default(repo)
  local head = repo:head() or ""
  local remote = head ~= "" and (repo:config("branch." .. head .. ".remote") or "") or ""
  local i = 10
  while remote == "." and i > 0 do
    head = (repo:config("branch." .. head .. ".merge") or ""):match("refs/heads/(.*)") or ""
    remote = head ~= "" and (repo:config("branch." .. head .. ".remote") or "") or ""
    i = i - 1
  end
  if remote == "" or remote == "." then
    return "origin"
  end
  return remote
end

---URL of a remote with insteadOf rewriting applied (or "").
local function remote_url(repo, remote)
  if remote == "" then
    return ""
  end
  if not repo:config("remote." .. remote .. ".url") then
    return ""
  end
  return chomp(repo, { "ls-remote", "--get-url", remote }) or ""
end

---Upstream's s:Owner for fugitive:// buffers of this repo.
local function owner(repo, bufname)
  local obj = object.parse(bufname)
  if not obj or obj.git_dir ~= repo.git_dir then
    return ""
  end
  if obj.commit:match("^%x+$") and #obj.commit >= 40 then
    return obj.commit
  elseif obj.commit == "2" then
    return "@"
  elseif obj.commit == "0" then
    return ""
  end
  return ""
end

---Map lines of the local file to the merge-base commit with `git blame`
---(upstream behaviour for line ranges).
local function blame_lines(repo, commit, path, line1, line2, buf)
  local list = vim.fn.tempname()
  local fd = assert(io.open(list, "wb"))
  fd:write(commit .. "\n\n")
  fd:close()
  local args = {
    "-c",
    "blame.coloring=none",
    "blame",
    "-L",
    line1 .. "," .. line2,
    "-S",
    list,
    "-s",
    "--show-number",
  }
  local contents
  if buf and vim.bo[buf].modified then
    contents = vim.fn.tempname()
    vim.fn.writefile(vim.api.nvim_buf_get_lines(buf, 0, -1, false), contents)
    vim.list_extend(args, { "--contents", contents })
  end
  vim.list_extend(args, { "./" .. path })
  local res = repo:sync(args)
  os.remove(list)
  if contents then
    os.remove(contents)
  end
  if res.code ~= 0 then
    return line1, line2
  end
  local lines = vim.split((res.stdout:gsub("\n$", "")), "\n", { plain = true })
  local first = lines[1] and lines[1]:match("^%^%x+%s+(%d+)%s")
  local last = lines[#lines] and lines[#lines]:match("^%^%x+%s+(%d+)%s")
  if first and last then
    return tonumber(first), tonumber(last)
  end
  error("fugitive: can't browse to unpushed change", 0)
end

---@class fugitive.BrowseRequest
---@field arg string
---@field count integer -1 without range, else the last line (0 for :0GBrowse)
---@field line1 integer
---@field range integer number of range items given (0, 1, 2)
---@field buf integer

---The remote (from `++remote=`, a trailing `@remote`/`!remote`, or a bare
---remote name) and the revision or path left of the argument; a URL
---argument is returned as it is.
---@return string? remote, string? expanded, string? url
local function parse_arg(repo, arg)
  local remote = arg:match("^%+%+[Gg]?i?t?[Rr]emote=(%S+)")
  local rev = arg
  if remote then
    rev = arg:match("%s(%S.*)$") or ""
  else
    local r = arg:match("[!@](%a[%w_-]*)$")
      or arg:match("[!@](%.git)$")
      or arg:match("[!@](%.)$")
      or arg:match("[!@](%.?/.*)$")
      or arg:match("[!@](%a[%w_-]*://.-)$")
    if r and not arg:match("@{") then
      remote, rev = r, arg:sub(1, #arg - #r - 1)
    else
      remote = ""
    end
  end
  local expanded = rev == "%" and "" or rev
  if expanded:match("^%a%a+:[/\\][/\\]") and not expanded:match("^fugitive:") then
    return nil, nil, expanded
  end
  local bare_remote = remote == ""
    and expanded:match("^[^-./:^~][^:^~]*$")
    and repo:config("remote." .. expanded .. ".url")
  if bare_remote then
    return expanded, ""
  end
  return remote, expanded
end

---What the current buffer is: an object of this repository, a work tree
---path, a file in the git dir, or (anything else) the work tree's root.
local function buffer_target(repo, bufname)
  local obj = object.parse(bufname)
  if obj and obj.git_dir == repo.git_dir then
    if obj.commit == "" then
      return { kind = "gitdir", rel = "index" }, ""
    end
    local expanded = obj.commit:match("^[0-3]$") and (":" .. (obj.path or ""))
      or object.git_name(obj)
    return { kind = "object", obj = obj }, expanded
  elseif bufname ~= "" then
    local rel = repo:rel(bufname)
    if rel then
      return { kind = "worktree", rel = rel, abs = bufname }, ""
    end
    local gd = repo.git_dir .. "/"
    if bufname:sub(1, #gd) == gd then
      return { kind = "gitdir", rel = bufname:sub(#gd + 1) }, ""
    end
  end
  return { kind = "worktree", rel = "", abs = repo.worktree }, ""
end

---What a revision or path argument names: an object, else a work tree path.
local function arg_target(repo, expanded)
  local r = object.parse_rev(expanded)
  if r and (r.kind == "rev" or r.kind == "commit" or r.kind == "stage") then
    local url
    if r.kind == "commit" then
      local sha = repo:rev_parse(expanded)
      url = sha and object.format(repo.git_dir, sha)
    else
      url = object.resolve(repo, expanded)
    end
    if url then
      return { kind = "object", obj = object.parse(url) }
    end
  end
  local abs = expanded:sub(1, 1) == "/" and expanded or repo:abs(expanded)
  return { kind = "worktree", rel = repo:rel(abs) or expanded, abs = abs }
end

---The ref an argument starts with and whether it may stand for the commit
---(upstream: matchlist(expanded, '^\(@{\@!\|[^:~^@]\+\)\(:\%(//\)\@!\|[~^@]\|$\)')).
---@return string ref, boolean forbid_ref_as_commit
local function leading_ref(expanded)
  local m_ref, m_sep
  local a, b = expanded:match("^([^:~^@]+)([:~^@]?)")
  if a then
    m_ref, m_sep = a, b
    if expanded:sub(#a + 1, #a + 3) == "://" then
      m_ref = nil
    end
  elseif expanded:match("^@") and not expanded:match("^@{") then
    m_ref, m_sep = "@", expanded:sub(2, 2)
  end
  local ref = m_ref or ""
  local forbid = ref == "" or ref == "@" or not (m_sep == ":" or m_sep == "" or m_sep == nil)
  return ref, forbid
end

---Commit, ref, path and type of the target, as upstream works them out.
---@return {commit: string, ref: string, path: string, typ: string, forbid: boolean}
local function describe(repo, full, expanded)
  local d = { commit = "", ref = "", path = "", typ = "", forbid = false }
  if full.kind == "worktree" then
    d.path = full.rel
    d.typ = (d.path == "" or vim.fn.isdirectory(full.abs) == 1) and "tree" or "blob"
    return d
  elseif full.kind == "gitdir" then
    d.path = ".git/" .. full.rel
    return d
  end
  local obj = full.obj --[[@as fugitive.Object]]
  local no_path = obj.path == nil or obj.path == ""
  d.commit, d.path = obj.commit, obj.path or ""
  if d.commit:match("^%d?$") then
    d.commit, d.typ = "", no_path and "tree" or "blob"
    return d
  end
  d.ref, d.forbid = leading_ref(expanded)
  if no_path and not d.forbid then
    d.typ = "ref"
  else
    local name = obj.commit .. (no_path and "" or (":" .. obj.path))
    d.typ = chomp(repo, { "cat-file", "-t", name }) or (no_path and "commit" or "blob")
  end
  return d
end

---A path in the git dir names a ref (refs/…, *HEAD) or the repository's
---root; the ref is then made full (refs/…), or empty for a commit id.
local function full_ref(repo, d)
  if d.path:match("^%.git/") then
    d.ref = d.path:match("^%.git/(refs/[^/]+/[^/].*)$") or d.path:match("^%.git/(%w*HEAD)$") or ""
    d.typ = d.ref == "" and "root" or "ref"
    d.path = ""
  end
  if d.ref == "" or d.ref == "HEAD" or d.ref == "@" then
    local content = io.open(repo.git_dir .. "/HEAD", "rb")
    local head = content and content:read("*l") or ""
    if content then
      content:close()
    end
    d.ref = head:match("^ref: (.*)$") or head
  end
  if d.ref:match("^%x+$") and #d.ref >= 40 then
    d.ref = ""
  elseif d.ref ~= "" and not d.ref:match("^refs/") then
    local ref = chomp(repo, { "rev-parse", "--symbolic-full-name", d.ref }) or ""
    d.ref = ref:match("^refs/") and ref or ""
  end
end

---A local branch's remote and merge branch, following a branch that tracks
---another local branch (remote "."). When the branch itself is not on the
---remote (or push.default is upstream), its upstream's branch, and true.
---@return string remote, string merge, boolean moved
local function branch_upstream(repo, remote, merge)
  local r = repo:config("branch." .. merge .. ".remote") or ""
  local m = (repo:config("branch." .. merge .. ".merge") or ""):sub(12)
  if r == "." and m ~= "" then
    local r2 = repo:config("branch." .. m .. ".remote") or ""
    if not (r2 == "" or r2 == ".") then
      r = r2
      m = (repo:config("branch." .. m .. ".merge") or ""):sub(12)
    end
  end
  if not (r == "" or r == ".") then
    remote = r
  end
  if remote ~= "" then
    local remote_ref = "refs/remotes/" .. remote .. "/" .. merge
    local missing = not vim.uv.fs_stat(repo:git_path(remote_ref)) and not repo:rev_parse(remote_ref)
    if repo:config("push.default") == "upstream" or missing then
      return remote, m, true
    end
  end
  return remote, merge, false
end

---The remote and the branch on it that the ref stands for.
---@return string remote, string merge
local function resolve_remote(repo, remote, d)
  local merge, moved = "", true
  local ref = d.ref
  if remote ~= "" and (ref:match("^refs/remotes/[^/]+/[^/]") or ref:match("^refs/heads/[^/]")) then
    merge = ref:match("^refs/heads/(.+)$") or ref:match("^refs/remotes/[^/]+/(.+)$")
  elseif ref:match("^refs/remotes/[^/]+/[^/]") then
    remote, merge = ref:match("^refs/remotes/([^/]+)/(.+)$")
  elseif ref:match("^refs/heads/[^/]") then
    remote, merge, moved = branch_upstream(repo, remote, ref:sub(12))
  else
    moved = false
  end
  if moved then
    d.ref = "refs/heads/" .. merge
  end
  if remote == "" or remote == "." then
    remote = remote_default(repo)
  end
  return remote, merge
end

---The commit (and, for a range, the lines) the URL points at: a branch or
---tag name without a range, else the merge-base with what the remote has.
local function pick_commit(repo, req, d, provider_ref, bufname, arg)
  local blob_range = req.count > 0 and d.typ == "blob"
  local line1 = blob_range and req.line1 or 0
  local line2 = blob_range and req.count or 0
  if d.commit ~= "" or (d.typ ~= "tree" and d.typ ~= "blob") then
    return line1, line2
  end
  if req.count < 0 then
    d.commit = d.ref:match("^refs/heads/(.*)$") or d.ref:match("^refs/tags/(.*)$") or ""
  elseif provider_ref ~= "" then
    local own = owner(repo, bufname)
    d.commit = chomp(repo, { "merge-base", provider_ref, own == "" and "@" or own, "--" }) or ""
    local full_sha = d.commit:match("^%x+$") and #d.commit >= 40
    if line2 > 0 and arg == "" and full_sha and d.typ == "blob" then
      line1, line2 = blame_lines(repo, d.commit, d.path, line1, line2, req.buf)
    end
  end
  if d.commit == "" then
    d.commit = repo:rev_parse(d.ref == "" and "HEAD" or d.ref) or ""
  end
  return line1, line2
end

---Upstream's options dict, with paths and types encoded as it does.
---@return fugitive.BrowseOpts opts, string remote_url
local function finish(repo, remote, d, line1, line2)
  local rurl = remote:find(":", 1, true) and remote or remote_url(repo, remote)
  ---@type fugitive.BrowseOpts
  local opts = {
    git_dir = repo.git_dir,
    repo = { git_dir = repo.git_dir },
    remote = rurl == "" and remote or rurl,
    remote_name = remote,
    commit = url_encode(d.commit),
    path = (url_encode(d.path):gsub("%%20", " ")),
    type = d.typ,
    line1 = line1,
    line2 = line2,
  }
  if d.path == "" and d.typ == "ref" and d.ref:match("^refs/") then
    opts.path, opts.type = ".git/" .. url_encode(d.ref), ""
  elseif d.path == "" and d.typ == "root" then
    opts.path, opts.type = ".git/index", ""
  elseif d.path ~= "" and d.typ == "tree" then
    opts.path = opts.path:gsub("/?$", "/")
  end
  return opts, rurl
end

---Build upstream's options dict.
---@param req fugitive.BrowseRequest
---@return fugitive.BrowseOpts|string|nil opts a string is a direct URL
---@return string? err
---@return string? remote_url
function M.build(req)
  local repo = require("nvim-fugitive.git.repo").for_buf(req.buf)
  if not repo then
    return nil, "not a git repository"
  end
  local arg = req.arg or ""
  local remote, expanded, url = parse_arg(repo, arg)
  if url then
    return url
  end
  ---@cast remote string
  ---@cast expanded string
  local bufname = vim.bo[req.buf].buftype:match("^nofile$") and ""
    or vim.api.nvim_buf_get_name(req.buf)
  local full
  if expanded == "" then
    full, expanded = buffer_target(repo, bufname)
  else
    full = arg_target(repo, expanded)
  end
  local d = describe(repo, full, expanded)
  full_ref(repo, d)
  local merge
  remote, merge = resolve_remote(repo, remote, d)
  local provider_ref = (merge == "" or remote == "") and d.ref
    or ("refs/remotes/" .. remote .. "/" .. merge)
  if d.forbid or req.count >= 0 then
    d.ref = ""
    d.typ = d.typ == "ref" and "commit" or d.typ
  elseif d.typ == "ref" and (d.ref:match("^refs/heads/[^/]") or d.ref:match("^refs/tags/[^/]")) then
    d.commit = d.ref:match("^refs/[^/]+/(.*)$")
  end
  local line1, line2 = pick_commit(repo, req, d, provider_ref, bufname, arg)
  local opts, rurl = finish(repo, remote, d, line1, line2)
  return opts, nil, rurl
end

---Call `g:fugitive_browse_handlers`, each with a fresh copy of `opts`.
---@param opts fugitive.BrowseOpts
---@return string?
function M.call_vim_handlers(opts)
  local n = vim.fn.eval("len(get(g:, 'fugitive_browse_handlers', []))")
  for i = 0, n - 1 do
    vim.g._fugitive_browse_opts = opts
    local ok, url = pcall(
      vim.fn.eval,
      string.format("call(g:fugitive_browse_handlers[%d], [copy(g:_fugitive_browse_opts)])", i)
    )
    vim.g._fugitive_browse_opts = nil
    if ok and type(url) == "string" and url:find("://", 1, true) then
      return url
    end
  end
end

---Open (or yank) a URL like upstream's s:BrowserOpen.
---@param url string
---@param yank boolean
function M.open_url(url, yank)
  local main, query, anchor = url:match("^([^#?]*)(%??[^#]*)(#?.*)$")
  url = main .. query:gsub(" ", "+") .. anchor
  url = url:gsub('[ <>|"]', function(c)
    return string.format("%%%02X", c:byte())
  end)
  if yank then
    pcall(vim.fn.setreg, "+", url)
    vim.fn.setreg('"', url)
    notify.info(url)
    return url
  end
  notify.info(url)
  local ok, err = pcall(vim.ui.open, url)
  if not ok then
    notify.error("could not open " .. url .. ": " .. tostring(err))
  end
  return url
end

---@param req fugitive.BrowseRequest
---@param yank boolean
---@return string? url
function M.browse(req, yank)
  local ok, opts, err, rurl = pcall(M.build, req)
  if not ok then
    notify.error((tostring(opts):gsub("^fugitive: ", "")))
    return
  end
  if not opts then
    notify.error(err)
    return
  end
  if type(opts) == "string" then
    return M.open_url(opts, yank)
  end
  local url = M.call_vim_handlers(opts) or require("nvim-fugitive.integrations.browse").url(opts)
  if url then
    return M.open_url(url, yank)
  end
  if rurl and rurl ~= "" then
    notify.error("no GBrowse handler installed for '" .. rurl .. "'")
  else
    notify.error("could not find remote named '" .. opts.remote_name .. "'")
  end
end

---:GBrowse user command
function M.command(cmd)
  local count
  if cmd.range == 0 then
    count = -1
  elseif cmd.range == 1 then
    count = cmd.line1 -- :5GBrowse / :0GBrowse
  else
    count = cmd.line2
  end
  return M.browse({
    arg = vim.trim(cmd.args or ""),
    count = count,
    line1 = cmd.line1,
    range = cmd.range,
    buf = vim.api.nvim_get_current_buf(),
  }, cmd.bang)
end

return M
