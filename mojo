#!/usr/bin/env bash
# Runs the most recently built mojo compiler from a monorepo checkout, passing
# all arguments through.  `mojo --which` prints the selected binary instead.
#
# Bazel writes mojo to a different bazel-out/<config>/ directory depending on
# how it was built, and the bazel-bin symlink used by .derived/build/bin/mojo
# can point to a stale one.  This picks the newest that runs on this machine
# (many are cross-compiled for Linux).
#
# The checkout used is the one enclosing the current directory, else
# $MODULAR_REPO, else ~/monorepo.

set -euo pipefail

repo=$(git rev-parse --show-toplevel 2>/dev/null || true)
if [[ -z "$repo" || ! -d "$repo/Mojo/tools/mojo" ]]; then
  repo=${MODULAR_REPO:-$HOME/monorepo}
fi

mojo=""
while IFS= read -r candidate; do
  # Binaries for another platform fail to execute; skip them.
  if [[ -x "$candidate" ]] && "$candidate" --version >/dev/null 2>&1; then
    mojo=$candidate
    break
  fi
done < <(ls -tL "$repo"/bazel-out/*/bin/Mojo/tools/mojo/mojo 2>/dev/null)

if [[ -z "$mojo" ]]; then
  echo "mojo: no mojo built for this machine in $repo" >&2
  echo "mojo: try: cd $repo && ./bazelw build //Mojo/tools/mojo" >&2
  exit 1
fi

if [[ "${1:-}" == "--which" ]]; then
  echo "$mojo"
  exit 0
fi

# Find modular.cfg (and so the stdlib) in the same checkout as the compiler, and
# have mojo re-invoke this binary rather than the one modular.cfg names.
export MODULAR_DERIVED_PATH="$repo/.derived"
export MODULAR_MOJO_MAX_DRIVER_PATH="$mojo"
exec "$mojo" "$@"
