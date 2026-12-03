#!/usr/bin/env bash
# Generate parts of other files from docker/stategraph/Dockerfile, using cog.
# Blocks shared with it are delimited with `# region:NAME` / `# endregion:NAME`
# in the stategraph Dockerfile and pulled in by the cog blocks
# (`# [[[cog ... ]]]`) in the generated files.
#
#   render.sh            regenerate the generated files in place
#   render.sh --check    exit non-zero if a committed file is stale (CI gate)
#
# Requires cogapp (`pip install cogapp`, or `pipx install cogapp`).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
COG="${COG:-cog}"
TARGETS=(README.setup.md docker/terrat/Dockerfile.fips scripts/sg_install_ocaml_deps_macos scripts/sg_update_ocaml_deps)

stale=0
for target in "${TARGETS[@]}"; do
  if [ "${1:-}" = "--check" ]; then
    if $COG --check "$ROOT/$target" >/dev/null; then
      echo "$target is up to date"
    else
      echo "stale: $target — run docker/stategraph/render.sh and commit the result" >&2
      stale=1
    fi
  else
    $COG -r "$ROOT/$target"
    echo "wrote $target"
  fi
done
exit "$stale"
