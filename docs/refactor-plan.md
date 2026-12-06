# Code-style refactoring plan

Bringing the plugin code to the rules in CONTRIBUTING.md "Code style".

## The audit
Function lengths below use those rules: a table counts as one line, plus any functions inside it.

- **Files over 700 lines:**
  - `buffers/summary/actions/registry.lua` (1052)
  - `config.lua` (761)
  - `buffers/summary/init.lua` (750)
  - `buffers/reader.lua` (726)
- **Module return breaking the rule:** `lua/telescope/_extensions/fugitive.lua`.
- **Functions over 100 lines:**
  - `cmd/browse.lua` `M.build` (256)
  - `summary/render.lua` `M.render` (208)
  - `summary/snapshot.lua` `M.gather` (157)
  - `config.lua` `validate` (127)
  - `blame.lua` `M.open` (106)
  - `reader.lua` `M.target_under_cursor` (104)
  - `reader.lua` `M.read` (103)
  - `discard.lua` `M.discard` (102)
  - `cmd/git.lua` `M.run_float` (101)
- **Functions of 70–100 lines:**
  - telescope `pickers.log` (97) and `pickers.refs` (76)
  - `exec.build` (96)
  - `snapshot` `inline_diffs` (95)
  - `open.target` (92)
  - `health` `gitconfig` (89)
  - `routes.classify` (87)
  - `diff.parse` (83)
  - `diffsplit.split` (83)
  - `log.log` (81)
  - `git.run` (81)
  - `reader.actions` (78)
  - `status.parse` (74)
  - `diff.build_patch` (74)
  - `stage.selection` (72)
  - `navigate.stage_jump` (71)
  - `tree.build` (70)

## Rules for every PR
- **Behaviour doesn't change.** `make test`, `make parity` and `make lint` pass.
- **Coverage comes from behavioural tests only:** `tests/integration/`, driving real buffers, commands and maps against temporary repos. Never unit tests.
- **Tests come first** where the code being split is poorly covered, written against today's code.
- **The coverage floors** (total, per file, changed lines) keep each PR honest. Lowering one, for example when code moves between files, is done by hand with the reason in the PR.
- **Reasons for code kept long** go in the PR description or commit message, never in comments.

## PRs
Each PR is one area, roughly 200–600 changed lines. PRs 2–10 can merge in any order after PR 1.

### PR 0, done (#46)
Coverage counts integration and parity tests only. The floor went from 85 to 84.

### PR 0b
Coverage floors:
- a total floor;
- a floor for every file, at its current whole percent;
- 95% on the lines a PR changes;
- automatic raising, committed to the PR by CI.

### PR 1: `make style` (report only)
- `scripts/style.lua` (the treesitter audit) and a `make style` target.
- CI runs it in the lint job without failing.
- `.style-allow` lists the code kept with a reason, pointing to the PR that justified it.

### PR 2: action registry
- Move the `cmdline`, `close` and `stash_view` handlers into `actions/commands.lua`.
- Move `get`, `key_of`, `dispatch`, `actions_for`, `order` and `what` (line 950 to the end) into `actions/dispatch.lua`.
- About 850 lines remain, almost all data, so the data-file exception applies.
- Tests:
  - `.` on a file, a commit and a stash;
  - `gq` as the last window, in a split and in a tab;
  - viewing a missing stash with a count;
  - the wrong-section warning.

### PR 3: config
- Move `validate` into `config/validate.lua`, split by group: routes, maps, args, summary, log/watch/notify.
- Tests: `setup{}` with a bad value in each group.

### PR 4: summary rendering
- Lift `M.render`'s local helpers to module level, with a shared line builder: `section`, `add_diff`, `add_file`, `file_section`, `rebase_section`, `add_rev_diff`.
- Move `hint_keys`, `highlight` and `status_group` into `summary/highlight.lua`.
- Tests: expanded stash and commit diffs, flat-look rename labels, remapped hint keys.

### PR 5: summary snapshot
- Split `M.gather` into `headers`, `states` and `unpushed_unpulled`, and `inline_diffs` into one helper per section.
- Tests:
  - end-to-end bisect with default terms: start, good, bad, skip, the first bad commit and reset;
  - a cherry-pick in progress;
  - uninitialized submodules;
  - a push ref missing on the remote.
- Custom bisect terms come in a later feature PR.

### PR 6: object buffers
- Move `target_under_cursor`, `actions`, `navigate` and `jump` into `buffers/reader/navigate.lua`.
- Split `target_under_cursor` into tree, commit and diff lines, and `read` into `load_content` and `finish_buffer`.
- Tests: `<CR>` on tree entries, commit header lines and diff lines; stage objects; a failing ftplugin.

### PR 7: `:GBrowse`
- **Tests first:** `++remote=`, `@remote`, a bare remote, `.git/refs` paths, a tracking branch, `branch.x.remote = .`, ranges and counts.
- Then split `M.build` into `parse_arg`, `resolve_target`, `describe_object`, `resolve_ref`, `resolve_remote` and `finish`.

### PR 8: running git
- `run_float`: move the stream decoding into `stream_into` and the window setup into `open_pager`.
- `git.run`: move the route branches into `run_route`.
- `exec.build`: split into env, colour, `-c` translation and final env.
- `log.log`: split into `log_args` and `to_qf_items`.
- `routes.classify`: move the alias loop into `unfold_aliases`.
- Tests: paginate and no-pager routing, nested and shell aliases, `:Gclog` over a range and with a path, `<C-c>` in the pager.

### PR 9: summary actions and parsers
- Split `open.target` (per item kind), `stage.selection` (single line and range), `stage_jump` (counted and uncounted), `tree.build`, `diff.build_patch` (`hunk_patch`) and `status.parse` (`parse_record`).
- Keep `diff.parse`, with its reason in the PR: it's one state machine.
- Tests: staging a visual range across files, counted `gs`/`gu`, unmerged files, renames. `navigate.lua` is the least covered file.

### PR 10: the rest
- Split `blame.open` (run, buffer, window), `discard.discard` (plan, journal, destroy), `diffsplit.split` (`split_conflict`) and `health.gitconfig` (per check group).
- The telescope extension defines its table first and returns `register_extension(extension)`.
- Keep pickers `log` and `refs`, with the reason that they are mostly telescope callbacks; their `attach_mappings` bodies become named helpers.
- Tests: blame from a blame window, discard and restore, `:checkhealth`, telescope mappings.

### PR 11: enforce
- `make style` fails CI on anything over the limits that isn't in `.style-allow`.
