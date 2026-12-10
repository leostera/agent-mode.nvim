.PHONY: test test-live typecheck spock semguard deps

# The plugins agent-mode uses, for the tests: in .deps/, or set SNACKS to
# a checkout you already have.
SNACKS ?= .deps/snacks.nvim
deps: $(SNACKS)
$(SNACKS):
	git clone --quiet --depth 1 https://github.com/folke/snacks.nvim $(SNACKS)

# Unit and integration tests. The language server tests run when
# lua-language-server is on PATH or installed by mason.
export AGENT_MODE_SNACKS = $(abspath $(SNACKS))
test: deps
	nvim --headless -l tests/unit_spec.lua
	nvim --headless -l tests/integration_spec.lua

# Real agents and models; costs tokens. Pick agents with
# AGENTS=claude,codex,opencode,pi (and axo with AGENT_MODE_AXO_SESSION set).
AGENTS ?= pi
test-live: deps
	AGENT_MODE_LIVE=$(AGENTS) nvim --headless -l tests/live_spec.lua

# Type-check lua/ and plugin/ with lua-language-server against Neovim's
# runtime (LuaCATS annotations).
LUA_LS ?= lua-language-server
typecheck:
	VIMRUNTIME=$$(nvim --clean --headless -c 'lua io.stdout:write(vim.env.VIMRUNTIME)' +qa) \
	  $(LUA_LS) --check . --checklevel=Warning --configpath=.luarc.json

# Check Spock formal specifications (concrete models, bug models, and unbounded proofs).
SPOCK ?= spock
spock:
	$(SPOCK) check specs/

# Check SemGuard semantic rules.
SEMGUARD ?= semguard
semguard:
	$(SEMGUARD) check --no-server
