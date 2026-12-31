BASE ?= origin/main

MARKDOWN_FILES := $(shell find . \
	-path './.git' -prune -o \
	-path './image_out' -prune -o \
	-name '*.md' -print | sort)
WORKFLOW_FILES := workflows/df12-build-odw.js workflows/df12-build.js
TYPOS_CONFIG_BUILDER_VERSION ?= v0.1.3
TYPOS_CONFIG_BUILDER = uv tool run --python 3.14 --from \
	"git+https://github.com/leynos/typos-config-builder.git@$(TYPOS_CONFIG_BUILDER_VERSION)" \
	typos-config-builder
.PHONY: all clean fmt check-fmt lint typecheck markdownlint nixie spelling test test-modules test-workflow verify-modules verify-modules-strict workflow-parse workflow-build workflow-freshness docs-check yamllint actionlint

MDLINT ?= $(shell command -v markdownlint-cli2 2>/dev/null || printf '%s' "$$HOME/.bun/bin/markdownlint-cli2")
# `make fmt` and `make check-fmt` call mdtablefix directly. `--git` selects the
# Markdown files Git tracks and `--include-untracked` adds the untracked files
# Git does not ignore, so a new document is formatted before it is staged.
# Both modes need mdtablefix 0.6.0 or later; CI pins the version at the
# install-mdtablefix step.
MDTABLEFIX ?= mdtablefix
MDTABLEFIX_SELECT = --git --include-untracked
MDTABLEFIX_RULES = --wrap --renumber --breaks --ellipsis --fences

all: check-fmt lint typecheck markdownlint nixie docs-check test workflow-freshness verify-modules

# Reset fetched dependencies. The generated workflow artefact is deliberately
# NOT removed: it is a committed file (the sidecar copies it verbatim), so its
# reset path is `make workflow-build`, and `make workflow-freshness` polices
# staleness.
clean:
	rm -rf node_modules
	rm -f .typos-oxendict-base.json .typos-oxendict-base.toml

fmt:
	$(MDTABLEFIX) --in-place $(MDTABLEFIX_SELECT) $(MDTABLEFIX_RULES)
	@unset FORCE_COLOR; $(MDLINT) --fix "**/*.md"

# Regenerate the ODW workflow artifact from the module tree under src/.
workflow-build:
	bun scripts/build-workflow.mjs

# Fail when the committed artifact is stale relative to the src tree.
workflow-freshness: workflow-build
	git diff --exit-code -- workflows/df12-build-odw.js

check-fmt:
	git diff --check "$$(git merge-base HEAD $(BASE))..HEAD"
	$(MDTABLEFIX) --check $(MDTABLEFIX_SELECT) $(MDTABLEFIX_RULES)

lint: markdownlint workflow-parse yamllint actionlint
	node_modules/.bin/oxlint --config oxlint.config.mjs src

# The src tree is TypeScript restricted to erasable syntax; tsc enforces the
# restriction (erasableSyntaxOnly, verbatimModuleSyntax in tsconfig.json).
typecheck: workflow-parse
	node_modules/.bin/tsc -p tsconfig.json --noEmit

# Interrogate scans each target recursively, subject to its default exclusions.
INTERROGATE_VERSION ?= 1.7.0
INTERROGATE_TARGETS ?= tests
# Level 2 prints a MISSED row per undocumented definition, which the
# `interrogate` recipe below looks for: the rounded percentage alone can pass a
# lone gap.
INTERROGATE_FLAGS ?= -vv --fail-under 100
INTERROGATE ?= uv tool run --python 3.13 --from 'interrogate==$(INTERROGATE_VERSION)' interrogate

# Interrogate rounds its percentage to one decimal, so `--fail-under 100` alone
# can pass a lone gap. This recipe also fails when `grep` finds a MISSED row in
# the report on standard output. `grep` reads the whole report (no `-q`), so an
# early exit cannot break the pipe under `pipefail`.
.PHONY: interrogate
interrogate: ## Enforce complete Python docstring coverage
	@report="$$($(INTERROGATE) $(INTERROGATE_FLAGS) $(INTERROGATE_TARGETS))"; \
	  status=$$?; \
	  printf '%s\n' "$$report"; \
	  test "$$status" -eq 0 || exit "$$status"; \
	  if printf '%s\n' "$$report" | grep '| *MISSED *|' >/dev/null; then \
	    printf '%s\n' 'interrogate: undocumented definitions remain; see the MISSED rows above' >&2; \
	    exit 1; \
	  fi

# `lint` runs the docstring gate; Make adds this prerequisite to the `lint`
# rule above.
lint: interrogate

markdownlint:
	node_modules/.bin/markdownlint-cli2 $(MARKDOWN_FILES)
	+$(MAKE) spelling

spelling:
	$(TYPOS_CONFIG_BUILDER) gate --repository .

nixie:
	nixie --renderer merman $(MARKDOWN_FILES)

test: test-modules test-workflow

# Bun-run suites for the individual src modules: Gherkin BDD scenarios via
# bun-test-cucumber, fast-check properties, and the verified-twin
# differential test.
test-modules:
	bun test tests/modules

# Suites that exercise the workflow as a whole (helper-surface slicing,
# control-loop simulation, mock-adapter smoke) run against the built
# artefact, so they depend on a fresh build.
test-workflow: workflow-build
	node --test 'tests/*.test.mjs'
	uv run tests/run-odw-script-tests.py

# LemmaScript -> Dafny verification of the recovery decision-table model.
# Skips when dafny is not on PATH so the gate stays runnable everywhere;
# `make all` uses this lenient form so local runs without Dafny stay friendly.
verify-modules:
	@if command -v dafny >/dev/null 2>&1; then \
		node_modules/.bin/lsc check --backend=dafny verify/recovery-decision.model.ts; \
	else \
		echo "verify-modules: dafny not on PATH; skipping LemmaScript verification"; \
	fi

# Strict verification that FAILS when Dafny is absent. CI must run this (not
# the lenient verify-modules) so the Dafny-backed proof is a real PR gate
# rather than advisory. The CI job is responsible for installing Dafny.
verify-modules-strict:
	@command -v dafny >/dev/null 2>&1 || { echo "verify-modules-strict: dafny is required but not on PATH"; exit 1; }
	node_modules/.bin/lsc check --backend=dafny verify/recovery-decision.model.ts

workflow-parse:
	node -e "const fs=require('fs'); for (const path of process.argv.slice(1)) { let source=fs.readFileSync(path,'utf8').replace(/^export const meta\s*=/m,'const meta ='); new Function('return (async function __workflow_wrapped__() {\n' + source + '\n})'); console.log(path + ': wrapped JavaScript parses'); }" $(WORKFLOW_FILES)

# Zero-tolerance documentation gate: TypeDoc's notDocumented validation over
# the whole ODW module tree (typedoc.json). Every module needs a leading
# `@module` block and every exported declaration a JSDoc block; warnings are
# errors and no documentation artefacts are emitted.
docs-check:
	bun run docs:check

YAMLLINT ?= yamllint
ACTIONLINT ?= actionlint

# yamllint reads `.yamllint.yml`, which extends `.yamllint-estate.yml`, and
# resolves that path against the working directory, so it runs from the root.
yamllint: ## Lint every tracked YAML file strictly
	git ls-files --cached -- '*.yml' '*.yaml' >/dev/null
	git ls-files -z '*.yml' '*.yaml' | xargs -0 -r $(YAMLLINT) --strict --

actionlint: ## Lint the GitHub Actions workflows, including their shell scripts
	$(ACTIONLINT)
