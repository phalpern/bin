#!/usr/bin/env bash
# Compiles one Mojo file two ways (A and B) and diffs the generated code at
# each requested stage: elaborated MLIR, LLVM IR, optimized LLVM IR, assembly.
#
# Uses the kgen and std.mojoc built under .derived/build/bin of a modular
# checkout: the one enclosing the current directory, else $MODULAR_REPO, else
# ~/monorepo. Run `./bazelw run //:install` there once, and pass --build (or
# rebuild //Mojo/stdlib/std:std yourself) after editing the stdlib.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: codegen-diff.sh [options] FILE.mojo

Sides:
  -a FLAGS           extra compiler flags for side A, e.g. -a "-D ASSERT=none"
  -b FLAGS           extra compiler flags for side B
  --a-file FILE      source file for side A (default: FILE.mojo)
  --b-file FILE      source file for side B (default: FILE.mojo)
  --a-std DIR        directory holding the std.mojoc side A imports
  --b-std DIR        directory holding the std.mojoc side B imports
                     (default for both: .derived/build/bin, the current build)

Stages and output:
  -s STAGES          comma-separated subset of mlir,llvm,llvm-opt,asm
                     (default: mlir,llvm-opt,asm)
  -o DIR             output directory (default: ./codegen-diff-out)
  --raw              diff the raw output; by default, block labels, SSA
                     numbers and similar renumbering noise are normalized
  -q                 print only the summary, not the diffs

Stdlib:
  --build            rebuild //Mojo/stdlib/std:std and kgen before compiling
  --snapshot-std DIR copy the current std.mojoc into DIR and exit; use it
                     with --a-std/--b-std to compare two stdlib versions

The checkout used is the one enclosing the current directory, else
$MODULAR_REPO, else ~/monorepo.

Example:
  codegen-diff.sh -a "-D ASSERT=none" -b "-D ASSERT=all" test.mojo
EOF
}

find_repo() {
  local top
  top=$(git rev-parse --show-toplevel 2>/dev/null || true)
  if [[ -n "$top" && -x "$top/.derived/build/bin/kgen" ]]; then
    echo "$top"
  else
    echo "${MODULAR_REPO:-$HOME/monorepo}"
  fi
}
repo=$(find_repo)
bin="$repo/.derived/build/bin"
kgen="$bin/kgen"

flags_a="" flags_b="" file_a="" file_b="" std_a="" std_b=""
stages="mlir,llvm-opt,asm" out="$PWD/codegen-diff-out"
raw=0 quiet=0 build=0 snapshot="" src=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -a) flags_a="$2"; shift 2 ;;
    -b) flags_b="$2"; shift 2 ;;
    --a-file) file_a="$2"; shift 2 ;;
    --b-file) file_b="$2"; shift 2 ;;
    --a-std) std_a="$2"; shift 2 ;;
    --b-std) std_b="$2"; shift 2 ;;
    -s) stages="$2"; shift 2 ;;
    -o) out="$2"; shift 2 ;;
    --raw) raw=1; shift ;;
    -q) quiet=1; shift ;;
    --build) build=1; shift ;;
    --snapshot-std) snapshot="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) src="$1"; shift ;;
  esac
done

if [[ $build -eq 1 ]]; then
  (cd "$repo" && ./bazelw build --curses=no --noshow_progress \
    //Mojo/stdlib/std:std //Mojo/tools/kgen)
fi

if [[ -n "$snapshot" ]]; then
  mkdir -p "$snapshot"
  cp -L "$bin/std.mojoc" "$snapshot/std.mojoc"
  chmod u+w "$snapshot/std.mojoc"
  echo "Copied $(readlink -f "$bin/std.mojoc") to $snapshot/std.mojoc"
  exit 0
fi

file_a=${file_a:-$src}
file_b=${file_b:-$src}
if [[ -z "$file_a" || -z "$file_b" ]]; then
  usage >&2
  exit 2
fi
[[ -x "$kgen" ]] || {
  echo "missing $kgen; run ./bazelw run //:install in $repo" >&2
  exit 1
}

# The env var replaces the configured import path rather than extending it, so
# rebuild the whole list with the chosen stdlib directory in front.
default_path=$(sed -n 's/^import_path = //p' "$repo/.derived/modular.cfg" | tr -d ';')
import_path_for() {
  if [[ -n "$1" ]]; then
    echo "$(cd "$1" && pwd),${default_path#"$bin",}"
  else
    echo "$default_path"
  fi
}

ext_for() {
  case "$1" in
    mlir) echo mlir ;; llvm) echo ll ;; llvm-opt) echo opt.ll ;; asm) echo s ;;
    *) echo "unknown stage: $1" >&2; exit 2 ;;
  esac
}

compile() {  # side file std flags stage
  local side=$1 file=$2 std=$3 flags=$4 stage=$5
  local dest
  dest="$out/$side/$(basename "${file%.mojo}").$(ext_for "$stage")"
  local mode
  if [[ $stage == mlir ]]; then mode=(--elaborate -S); else mode=(--emit="$stage"); fi
  # shellcheck disable=SC2086 # flags are deliberately word-split
  MODULAR_MOJO_MAX_IMPORT_PATH=$(import_path_for "$std") \
    "$kgen" "${mode[@]}" $flags -o "$dest" "$file"
  echo "$dest"
}

# Renumbering noise: a one-line change shifts every later label and SSA name.
normalize() {
  perl -pe '
    s/\bLBB\d+_\d+/LBB_/g;
    s/\bL(tmp|loh|func_end|set)\d+/L$1_/g;
    s/%\d+\b/%N/g;
    s/!\d+\b/!N/g;
    s/#(memory_handle|loc|map)\d+/#$1/g;
    s/%([a-z_]+)_\d+\b/%$1_N/g;
  ' "$1"
}

# Prints "<instructions>\t<symbol>" for each function in a .s file. Mojo
# symbols are quoted and contain spaces, hence the tab separator.
asm_sizes() {
  awk '
    /^("[^"]+"|[A-Za-z_$][^ \t:]*):$/ && $0 !~ /^L/ {
      if (n > 0) print n "\t" fn
      fn = substr($0, 1, length($0) - 1); gsub(/^"|"$/, "", fn); n = 0; next
    }
    /^\t[a-z]/ && fn != "" { n++ }
    END { if (n > 0) print n "\t" fn }
  ' "$1"
}

# Prints "A\tB\tB-A\tsymbol" for the union of functions, largest growth first.
asm_size_table() {
  awk -F '\t' '
    FNR == NR { a[$2] = $1; seen[$2] = 1; next }
    { b[$2] = $1; seen[$2] = 1 }
    END { for (f in seen) printf "%7d\t%7d\t%7d\t%s\n", a[f], b[f], b[f] - a[f], f }
  ' <(asm_sizes "$1") <(asm_sizes "$2") | sort -t $'\t' -k3,3nr
}

rm -rf "$out"
mkdir -p "$out/a" "$out/b"
printf 'A: %s %s%s\nB: %s %s%s\n\n' \
  "$file_a" "$flags_a" "${std_a:+ (std: $std_a)}" \
  "$file_b" "$flags_b" "${std_b:+ (std: $std_b)}" | tee "$out/README"

IFS=, read -r -a stage_list <<< "$stages"
summary=()
for stage in "${stage_list[@]}"; do
  fa=$(compile a "$file_a" "$std_a" "$flags_a" "$stage")
  fb=$(compile b "$file_b" "$std_b" "$flags_b" "$stage")
  if [[ $raw -eq 1 ]]; then
    da=$fa db=$fb
  else
    da="$fa.norm" db="$fb.norm"
    normalize "$fa" > "$da"
    normalize "$fb" > "$db"
  fi
  d="$out/$stage.diff"
  diff -u "$da" "$db" > "$d" || true
  changed=$(grep -cE '^[-+][^-+]' "$d" || true)
  summary+=("$(printf '%-9s A=%6d lines  B=%6d lines  changed=%d  %s' \
    "$stage" "$(wc -l < "$fa")" "$(wc -l < "$fb")" "$changed" "$d")")
  if [[ $quiet -eq 0 && -s "$d" ]]; then
    echo "===== $stage ====="
    cat "$d"
    echo
  fi
  if [[ $stage == asm ]]; then
    asm_size_table "$fa" "$fb" > "$out/asm-sizes.txt"
  fi
done

echo "===== summary ====="
printf '%s\n' "${summary[@]}"
if [[ -f "$out/asm-sizes.txt" ]]; then
  echo
  echo "Per-function instruction counts that differ (A B B-A symbol):"
  awk -F '\t' '$3 != 0' "$out/asm-sizes.txt" | cut -c1-200 | head -20
  echo "(all functions: $out/asm-sizes.txt)"
fi
