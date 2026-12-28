# Contributing to nvim-fugitive

## Setup

```sh
make deps    # clones the test dependencies (plenary.nvim, telescope.nvim, term-color-parser.nvim) into .deps/ (git-ignored)
```

Requirements for development: Neovim ≥ 0.11, git ≥ 2.40, and for linting
[stylua](https://github.com/JohnnyMorganz/StyLua) **2.0.2** (CI pins this
version, newer releases format differently),
[selene](https://github.com/Kampfkarren/selene) and
[lua-language-server](https://github.com/LuaLS/lua-language-server).

## Make targets

```sh
make test     # unit + integration suites (plenary-busted, headless, one Neovim per file via scripts/test.sh)
make unit     # tests/unit only: pure modules, no buffers
make integration
make parity   # compare with upstream vim-fugitive: UPSTREAM=../vim-fugitive
make large    # tests/large: a session in git's own repository (cloned into .deps/, 330 MB)
make bench    # what that session costs compared with BENCH_BASE=origin/main
make coverage # line coverage by integration tests (luacov): UPSTREAM=... adds parity
make lint     # stylua --check, selene, lua-language-server on lua/
make format   # stylua
make style    # lengths against the code style below; CI fails on anything over
              # a limit that .style-allow does not keep (STYLE_STRICT=1)
```

Pass `NVIM=/path/to/nvim` to run the suites with another Neovim binary.

Run a single test file with the same isolated configuration:

```sh
nvim --headless --noplugin -u tests/minimal_init.lua \
  -c "PlenaryBustedFile tests/integration/summary_spec.lua"
```

## The test suite is hermetic

Running the tests must never touch anything outside a temporary directory:

- every test builds throwaway repositories (`tests/helpers.lua`: `H.repo`,
  `H.clone`) and drives real git against them; remotes are local paths;
- `tests/minimal_init.lua` clears inherited `GIT_*` variables, points `HOME`
  and `XDG_CONFIG_HOME` at a temporary directory, disables the global and
  system git config, credential prompts and askpass helpers, and sets
  `BROWSER=true`;
- `vim.ui.open` is replaced by a stub that records URLs in
  `_G.fugitive_test_opened` — assert on that instead of opening anything;
- child Neovims (the plenary runner, the parity harness) use the same init
  or equivalent stubs.

If you add a feature that launches an external program, stub it in
`tests/minimal_init.lua` and add an assertion to `tests/unit/smoke_spec.lua`.

## Parity harness

`tests/parity/` runs the same scenarios against upstream vim-fugitive in a
child Neovim and compares the summary buffer text, the repository state
after maps, and `:GBrowse` handler dictionaries. Refresh the captured
dictionaries in `tests/fixtures/browse_upstream.json` with:

```sh
make parity UPSTREAM=../vim-fugitive UPDATE_FIXTURES=1
```

The regular integration suite compares ours against that fixture, so it
does not need upstream.

## Large repository

`tests/large/scenario.lua` is an everyday session in a big repository: git's
own at v2.50.0 (4,600 files, 77,000 commits), with 1,053 changed files. It
opens the summary, expands diffs, stages, unstages, commits, blames, lists a
file's history and completes a revision. `make large` runs it as a test.

`make bench` runs the same session on your working tree and on `BENCH_BASE`
(default `origin/main`), on the same machine, and prints a table of each
step's cost. It fails when a step:

- starts more git processes than the base;
- runs over 15% (and 100,000) more Lua instructions, counted with the JIT off;
- takes over 1.5 times as long (and 100 ms longer), with each of its five runs
  slower than all five of the base.

The counts are nearly the same on every run, whatever the machine. The time
is not, on CI least of all, so there only a big slowdown counts; it is there
for what the counts miss, such as a git command that got slower.

CI runs both in the `large repository` job, the benchmark on PRs only, against
the PR's base. When a change is worth its cost, say so in the PR: the job
stays red on that PR, and the next one compares with the new base.

## Layout

```
plugin/fugitive.lua        commands and autocommands
lua/nvim-fugitive/
  init.lua                 setup(), public Lua API
  config.lua               defaults, validation, map tables
  git/{exec,repo,status,diff}.lua
  object.lua               fugitive:// URLs and object names
  buffers/{reader,editor,diffsplit,blame}.lua, buffers/summary/
  cmd/{git,routes,grep,move,browse,complete,edit,log,difftool}.lua
  ui/{notify,float,output,terminal}.lua
  discard.lua conflict.lua hunks.lua watch.lua maps.lua
  api.lua                  the upstream-compatible Vimscript API
  integrations/{overseer,gitsigns}.lua, integrations/{telescope,browse}/
lua/telescope/_extensions/fugitive.lua
autoload/fugitive.vim      fugitive#Head() & co. for statusline plugins
doc/fugitive.txt           the user manual (handwritten)
tests/{unit,integration,parity,large,fixtures}/
```

Principles (see [project.md](project.md) §6): one git execution layer
(`git/exec.lua`), pure parsers separate from UI so unit tests need no
buffers, integrations loaded lazily with `pcall(require, …)`, and every
mutation ends in `User FugitiveChanged`.

## Code style

### Plugin code (`lua/`, `plugin/`, `ftplugin/`, `autoload/`)

Files:

- around 500 lines is the aim; up to 700 needs no explanation;
- 700–1000 lines only with a good reason;
- over 1000 lines only for files that carry data (long tables, config): at
  most `require`s and small helpers at the top besides the data.

In a data file, a function inside the data only wires an entry to its
behaviour (calls a function, fills in arguments). A handler that works
something out (reads state, branches) belongs in the module of the
behaviour it implements. Code that uses the data (lookups, dispatch,
building maps from it) belongs in a module of its own, not after the data.

Functions are measured at the module's top level only (`local function f`,
`function M.f`, `M.f = function`, `function M:f`). Everything nested inside
one counts towards it, with one exception: a table constructor counts as one
line however it is formatted, plus the full length of any functions defined
inside it.

- 20–50 lines is the aim; 50–70 is accepted, under 50 preferred;
- 70–100 lines only with a good reason;
- over 100 lines only for functions made mostly of nested callbacks and
  continuations, with the logic moved to helpers those callbacks call.

A good reason belongs in the commit message or the PR description, never in
a code comment.

A module ends by returning a name (`return M`). An inline table or function
may be returned only when it takes 10 lines or fewer; anything larger is
defined and named first. A function call may be returned when its arguments
are names defined above, e.g.
`return require("telescope").register_extension(extension)`.

### Tests (`tests/`)

The length limits above don't apply; any lengths below are suggestions.

- One feature per spec file, named after it (`blame_spec.lua`). A thorough
  spec of one element of a feature may be as long as it needs; split a file
  only when it mixes separate features, never for length alone.
- `describe` names the area; `it` states the behaviour as a sentence
  ("stages the file under the cursor"), so a failure reads on its own.
- Each `it` arranges, acts and asserts one behaviour, ideally in under about
  40 lines. A long scenario is fine with its steps marked by short comments.
  A bug fix gets its own regression `it`, named after the behaviour that
  broke.
- Little logic: loops only to run one test over a table of parameters, no
  `if` that can skip an assertion, and expected values written out, not
  computed with the code under test.
- A helper used by one spec is a local function at the top of that spec; one
  used by two or more moves to `tests/helpers.lua` (split into
  `tests/helpers/<area>.lua` once that passes about 500 lines). Helper
  modules end in `return M` too.
- Wait only with `H.wait(cond, "label")`, never a fixed sleep, and restore
  any changed state in `after_each` (see the hermetic rules above).
- `assert.are.same(expected, actual)`, expected first. Compare a whole
  result (buffer lines, a table) rather than many small checks, and give
  lookups that can fail a message:
  `assert(H.find_line(p), "no line matching " .. p)`.
- `tests/fixtures/` holds data and has no length limit.

## Coverage

`make coverage` runs the integration and (when `UPSTREAM` is a checkout)
parity tests with luacov counting the plugin's lines (`lua/nvim-fugitive`,
`plugin`, `ftplugin`), then prints a table of files sorted by coverage. The
line-by-line report is `.tests/coverage/luacov.report.out`.

Coverage counts behavioural tests only: unit tests run in `make test` but
not here. Raise coverage with integration tests that drive real buffers,
commands and maps, not with unit tests.

It fails when coverage drops below a floor in `.coverage-min.lua`:

- `total`: the whole plugin;
- `files`: each file, in whole percent, with half a point of slack because
  the same code covers a few tenths differently between runs (a new file has
  no floor until the next raise); CI raises a file's floor to a point under
  what the run reached, since a timing-dependent file can move by more;
- `changes`: the code lines a PR adds or changes (95%), in all and in each
  changed file, checked when `COVERAGE_BASE` is set, as it is on PRs.

The floors only go up by themselves: on a PR from this repository, the CI
`coverage` job raises any floor that coverage now exceeds and commits
`.coverage-min.lua` to the PR's branch (locally:
`make coverage COVERAGE_RAISE=1`). Lower a floor only by hand, for example
when code moves to another file, with the reason in the PR. CI shows the
table in the job summary and keeps the report as an artifact.

On a PR, the job also comments a table: total coverage and coverage of the
lines the PR changes, for all files and for each changed file. It edits the
same comment on every push. To see it locally:
`make coverage COVERAGE_BASE=origin/main`, then `.tests/coverage/comment.md`.

## Commits

Small commits, one topic each, with tests and `doc/fugitive.txt` updated in
the same commit. `make test` and `make lint` must pass. CI runs the suites
on the newest patch release of Neovim 0.11, 0.12 and 0.13, and on nightly
(Linux); a job pinned to git 2.40; the parity harness; the large repository
session, with its benchmark on PRs; coverage, which runs the integration
suite on both 0.11 and 0.13; and lint, against both the 0.11 and the 0.13
runtime.

Code that differs between Neovim releases goes through
`lua/nvim-fugitive/compat.lua`: buffer-local maps (`compat.keymap`),
autocmds with a buffer (`compat.autocmd`), window sizes (`compat.resize`) and
`compat.text_diff`. Add new cases there, picked once at load by feature.
