.PHONY: all terrat
.PHONY: terrat_oss terrat_ee iris
.PHONY: test-terrat
.PHONY: generate-api-types check-api-types
.PHONY: check-migrations
.PHONY: clean

# Dune lives at the repo root so packages can reach ../../../api_schemas/
# (via ppx_blob). All commands here delegate to dune, invoked from the
# parent directory.
# Profile selection is centralised: dune-workspace pins `(profile release)`
# as the default.
# No target here passes --profile explicitly.
DUNE := dune
ROOT := $(CURDIR)/..

all: terrat

# Aggregate: build every server binary + the UI in a single dune invocation
# (the @code/terrat alias is defined in code/dune). One invocation matters
# because dune holds a workspace lock — listing the sub-targets as make
# prerequisites would let `make -j` launch parallel dune calls that block on
# each other.
terrat:
	cd $(ROOT) && $(DUNE) build @code/terrat

# Per-binary targets, useful for narrowing dev iteration to one server.
terrat_oss:
	cd $(ROOT) && $(DUNE) build code/src/terrat_oss/terrat_oss.exe

terrat_ee:
	cd $(ROOT) && $(DUNE) build code/src/terrat_ee/terrat_ee.exe

# UI assets (iris). Built last so backend dev iteration is fast.
iris:
	cd $(ROOT) && $(DUNE) build @code/src/iris/all

# Unit tests. TERRAT_TEST_DIRS defaults to the whole code/tests/ tree; a
# superset build (the monorepo) overrides it with a curated subset that
# excludes suites that repo does not build here (see Makefile.stategraph.inc).
TERRAT_TEST_DIRS := code/tests

test-terrat:
	cd $(ROOT) && $(DUNE) runtest $(TERRAT_TEST_DIRS)

# Code generation lives entirely in dune. Each generated library carries, next
# to its `(library)`: a `(rule (mode (promote (into .))) (targets (dir gen)) ...)`
# that runs the generator, formats the output with ocamlformat and promotes it
# into the library directory; a `(rule (mode (promote (into ../../../api_schemas/...))))`
# that normalises its input schema in place with `jq -S`, driven by
# `dune build @code/generate-api-types`; and a
# `<lib>.generate-api-types-pairs` rule declaring its `(input schema, destination
# dir)` pair. code/dune aggregates those pairs into `codegen-manifest`, so the
# set of generated libraries is never hand-listed here -- adding a library to
# the mechanism is purely a matter of editing its own dune file.
#
# This target just clears the previous output and dune directory target per pair
# (promote-into does not delete files the generator no longer produces, and
# dropping the target forces dune to re-run the promote rule on a warm tree),
# then asks dune to regenerate + re-normalise everything via the alias in a
# single invocation -- concurrent dune processes abort on dune's global build
# lock, so a per-pair loop under -j would race.
CODEGEN_MANIFEST := $(ROOT)/_build/default/code/codegen-manifest

generate-api-types:
	cd $(ROOT) && $(DUNE) build code/codegen-manifest
	@while read input dest; do \
	  echo "regenerating $$dest from $$input"; \
	  rm -f "$(ROOT)/$$dest"/*.ml "$(ROOT)/$$dest"/*.sql; \
	  rm -rf "$(ROOT)/_build/default/$$dest/gen"; \
	done < $(CODEGEN_MANIFEST)
	cd $(ROOT) && $(DUNE) build @code/generate-api-types

# OCaml counterpart of the frontend's `npm run check-api-types`: regenerate
# every dune-managed codegen target and fail if the committed output (or a
# normalised input schema) drifts.
#
# The list of the generated directories comes from the codegen manifest, so
# [paths] is read from it AFTER the generation, which builds the manifest: on a
# clean _build the manifest does not exist yet, and reading it first would
# leave [paths] with the schemas alone, silently checking nothing but them
# while still exiting 0.
#
# In a jj workspace (including a colocated one), which is preferred, the
# comparison runs against the working copy's own state before the generation:
# the commit id of @ is captured before and after the generation -- `jj log`
# snapshots the working copy first, so the id changes exactly when the
# generation changed a file -- and the two commits are diffed over the
# generated paths.  An empty diff means the generated files are in sync.  The
# id of @ is captured before ANY dune call: a dune build re-runs the promote
# rules and rewrites the generated files in place, which would erase the
# committed state the snapshot has to see.  A `git diff` in a colocated
# checkout would compare the worktree with the index jj exported last, which
# can miss a drift another tool staged.  A plain git clone falls back to
# `git diff --exit-code`: worktree against index, run after the generation, so
# a git branch needs no commit ids and reads [paths] after the generation too.
check-api-types:
	@if command -v jj >/dev/null 2>&1 && (cd $(ROOT) && jj root) >/dev/null 2>&1; then \
	  before=$$(cd $(ROOT) && jj log -r @ --no-graph -T commit_id 2>/dev/null) || { \
	    echo 'ERROR: cannot read the commit id of the jj working copy.'; exit 1; }; \
	  $(MAKE) generate-api-types || exit 1; \
	  paths="api_schemas $$(awk '{ print $$2 }' $(CODEGEN_MANIFEST))"; \
	  after=$$(cd $(ROOT) && jj log -r @ --no-graph -T commit_id); \
	  if [ "$$before" = "$$after" ]; then \
	    status=0; \
	  elif drift=$$(cd $(ROOT) && jj diff --from $$before --to $$after -s -- $$paths); then \
	    if [ -n "$$drift" ]; then printf '%s\n' "$$drift"; status=1; else status=0; fi; \
	  else \
	    status=1; \
	  fi; \
	elif (cd $(ROOT) && git rev-parse --is-inside-work-tree) >/dev/null 2>&1; then \
	  $(MAKE) generate-api-types || exit 1; \
	  paths="api_schemas $$(awk '{ print $$2 }' $(CODEGEN_MANIFEST))"; \
	  (cd $(ROOT) && git diff --exit-code -- $$paths); status=$$?; \
	else \
	  echo 'ERROR: cannot compare generated files: not a git work tree and not a jj repo.'; \
	  status=1; \
	fi; \
	if [ $$status -ne 0 ]; then \
	  echo 'ERROR: generated files are out of sync with the schemas in api_schemas/.'; \
	  echo 'Run `make -C code check-api-types` and commit the updated api_schemas/ + generated dirs.'; \
	  exit 1; \
	fi

# Fails when a migration file exists in a migrations/ directory without a
# matching registration in the package's migration module (terrat_migrations.ml,
# sgs_migrations.ml) -- a drift that otherwise only shows up in production as a
# schema change that never happened. Also wired into the @code/terrat and
# @code/stategraph aggregate aliases, so a normal build fails on it too.
check-migrations:
	cd $(ROOT) && $(DUNE) build @check-migrations

clean:
	cd $(ROOT) && $(DUNE) clean

include stategraph.mk
