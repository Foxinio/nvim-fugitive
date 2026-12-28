DEPS    ?= .deps
NVIM    ?= nvim
PLENARY := $(DEPS)/plenary.nvim
# optional: telescope tests are pending without it
TELESCOPE := $(DEPS)/telescope.nvim
# optional: which-key labels; the which-key tests are pending without it
WHICHKEY  := $(DEPS)/which-key.nvim
# optional: git's colours in the float; the colour tests are pending without it
COLORS    := $(DEPS)/term-color-parser.nvim
# optional: gitsigns attaching to fugitive:// buffers; pending without it
GITSIGNS  := $(DEPS)/gitsigns.nvim
# `make coverage` only
LUACOV    := $(DEPS)/luacov
INIT    := tests/minimal_init.lua
BUSTED   = $(call BUSTED_WITH,$(NVIM),$(1))
BUSTED_WITH = sh scripts/test.sh $(1) $(INIT) $(2)

.PHONY: test unit integration parity large bench coverage style lint format deps clean

test: unit integration

unit: deps
	$(call BUSTED,tests/unit)

integration: deps
	$(call BUSTED,tests/integration)

# Upstream parity harness (M0/M1 only): needs a checkout of tpope/vim-fugitive.
# UPDATE_FIXTURES=1 rewrites tests/fixtures/browse_upstream.json.
UPSTREAM ?= ../vim-fugitive
parity: deps
	UPSTREAM=$(abspath $(UPSTREAM)) FIXTURES=$(abspath tests/fixtures) $(call BUSTED,tests/parity)

# An everyday session in a big repository (tests/large/scenario.lua): git's
# own, 330 MB with its history, cloned once.
LARGE_REPO ?= $(DEPS)/git
large: deps $(LARGE_REPO)
	LARGE_REPO=$(abspath $(LARGE_REPO)) $(call BUSTED,tests/large)

# The same session measured, this checkout against BENCH_BASE; fails when it
# got clearly more expensive (scripts/bench.lua). Uncommitted changes count
# too. Report: .tests/bench/report.md
BENCH_BASE ?= origin/main
bench: deps $(LARGE_REPO)
	BENCH_BASE=$(BENCH_BASE) LARGE_REPO=$(abspath $(LARGE_REPO)) $(NVIM) -l scripts/bench.lua

$(DEPS)/git:
	git clone -q -c advice.detachedHead=false --single-branch --branch v2.50.0 https://github.com/git/git $(DEPS)/git

# Line coverage of the plugin by the behavioural tests, with luacov:
# integration and (when UPSTREAM is a checkout) parity, not unit tests.
# Fails below a floor in .coverage-min.lua; COVERAGE_RAISE=1 raises them.
# Report: .tests/coverage/luacov.report.out
# COVERAGE_BASE=origin/main also writes the PR comment (coverage of changes).
# COVERAGE_ALSO=<nvim> first runs the integration tests with that Neovim too,
# so code that only another release takes (lua/nvim-fugitive/compat.lua) counts.
coverage: deps $(LUACOV)
	rm -rf .tests/coverage && mkdir -p .tests/coverage
	if [ -n "$(COVERAGE_ALSO)" ]; then FUGITIVE_COVERAGE=1 $(call BUSTED_WITH,$(COVERAGE_ALSO),tests/integration); fi
	FUGITIVE_COVERAGE=1 $(call BUSTED,tests/integration)
	@if [ -d "$(UPSTREAM)" ]; then \
		FUGITIVE_COVERAGE=1 UPSTREAM=$(abspath $(UPSTREAM)) FIXTURES=$(abspath tests/fixtures) $(call BUSTED,tests/parity); \
	else echo "coverage: no $(UPSTREAM), parity tests not counted"; fi
	COVERAGE_BASE=$(COVERAGE_BASE) COVERAGE_RAISE=$(COVERAGE_RAISE) $(NVIM) -l scripts/coverage.lua

$(LUACOV):
	git clone --depth 1 https://github.com/lunarmodules/luacov $(LUACOV)

# File and function lengths against CONTRIBUTING.md "Code style";
# STYLE_STRICT=1 fails on anything over a limit that .style-allow doesn't keep.
style:
	STYLE_STRICT=$(STYLE_STRICT) $(NVIM) -l scripts/style.lua

lint:
	stylua --check lua plugin tests scripts
	selene lua plugin scripts
	@mkdir -p .tests
	# lua-language-server exits 0 even when it finds problems: check its report
	VIMRUNTIME=$$($(NVIM) --headless --clean -c 'lua io.stdout:write(vim.env.VIMRUNTIME)' -c 'qa!') \
		lua-language-server --check lua --configpath=$(CURDIR)/.luarc.json --checklevel=Warning \
		--logpath=$(CURDIR)/.tests/luals > .tests/luals.out 2>&1; cat .tests/luals.out
	@grep -q "no problems found" .tests/luals.out

format:
	stylua lua plugin tests scripts

deps: $(PLENARY) $(TELESCOPE) $(WHICHKEY) $(COLORS) $(GITSIGNS)

$(PLENARY):
	git clone --depth 1 https://github.com/nvim-lua/plenary.nvim $(PLENARY)

$(TELESCOPE):
	git clone --depth 1 https://github.com/nvim-telescope/telescope.nvim $(TELESCOPE)

$(WHICHKEY):
	git clone --depth 1 https://github.com/folke/which-key.nvim $(WHICHKEY)

$(COLORS):
	git clone --depth 1 https://github.com/Foxinio/term-color-parser.nvim $(COLORS)

$(GITSIGNS):
	git clone --depth 1 https://github.com/lewis6991/gitsigns.nvim $(GITSIGNS)

clean:
	rm -rf $(DEPS) .tests
