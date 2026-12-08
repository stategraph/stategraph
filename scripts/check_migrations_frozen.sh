#!/usr/bin/env bash
# Fail when the names of a frozen migration list differ from the names that
# release 4.0.0 shipped, or come in another order. A database that ran 4.0.0
# holds these names, in this order, before the name of every later migration,
# and a start refuses a database whose names are not a prefix of the list
# (RFD 3223). A new migration goes to the end of the `migrations` list of
# code/src/sgs_migrations/sgs_migrations.ml, with its file in
# code/src/sgs_migrations/migrations/.
#
# Usage (run from a package directory, as the dune rules in code/src/*/dune do):
#
#   check_migrations_frozen.sh <module.ml> <list> <names-file>
#
# Example:
#
#   check_migrations_frozen.sh terrat_migrations.ml migrations terrat_migrations.frozen
set -u

usage="usage: check_migrations_frozen.sh <module.ml> <list> <names-file>"
module=${1:?$usage}
list=${2:?$usage}
frozen=${3:?$usage}

die() {
  echo "ERROR: $1" >&2
  if [ $# -gt 1 ]; then
    echo "$2" >&2
  fi
  exit 1
}

[ -f "$module" ] || die "module $module not found"
[ -f "$frozen" ] || die "names file $frozen not found"

# The entries of `let <list> = [ ... ]`, as ocamlformat writes them: one
# ("name", ...) or ( "name", ...) at the start of a line, four spaces in.
names=$(awk -v start="^let $list =" '$0 ~ start { found = 1 } found' "$module" \
  | awk '/^  \]$/ { exit } { print }' \
  | grep -oE '^    \( ?"[^"]+",' \
  | sed -E 's/^    \( ?"([^"]+)",/\1/')

[ -n "$names" ] || die "no entry found in the list $list of $module"

if ! changes=$(diff <(echo "$names") "$frozen"); then
  die "the list $list of $module is frozen (RFD 3223): add the migration to the end of the migrations list of code/src/sgs_migrations/sgs_migrations.ml, with its file in code/src/sgs_migrations/migrations/. Lines with < are in $module, lines with > are in $frozen" \
    "$changes"
fi
