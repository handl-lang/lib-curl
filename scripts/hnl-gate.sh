#!/usr/bin/env bash
# hnl gate — `typecheck` + `lint` + `test` over this package's `.hnl` sources.
#
# Committed sources live in `src/` (one package per repo, ADR-0128 split);
# the generated port/adapter pair is emitted under
# `handl-packages/generated/` from the committed spec + config in `specs/`
# — a gitignored build artifact this script regenerates first, so a fresh
# checkout gates clean. Nothing else covers `.hnl` — `cargo` never sees them.
#
# Usage:  HNL=../host-cli/target/debug/hnl scripts/hnl-gate.sh
set -euo pipefail

SRC_DIR="${SRC_DIR:-src}"
GEN_DIR="${GEN_DIR:-handl-packages/generated}"
SPEC_DIR="${SPEC_DIR:-specs}"
HNL="${HNL:-../host-cli/target/debug/hnl}"
if [ ! -x "$HNL" ]; then
  echo "error: no hnl binary at '$HNL'" >&2
  echo "       build it:   (cd ../host-cli && cargo build --bin hnl)" >&2
  exit 1
fi

# Resolve a system header to a real path — /usr/include on Arch/Fedora,
# /usr/include/<triplet> on Debian/Ubuntu multiarch. Returns 1 when the
# dev headers are not installed.
resolve_header() {
  for d in /usr/include "/usr/include/$(uname -m)-linux-gnu" /usr/local/include; do
    [ -f "$d/$1" ] && { printf '%s\n' "$d/$1"; return 0; }
  done
  return 1
}

# Regenerate the port/adapter pair from the committed spec first — always
# re-emit so the gate covers the current spec, not a stale artifact. The
# `c` backend needs libclang (set LIBCLANG_PATH when the loader cannot
# find it); the spec's `#include <curl/curl.h>` needs the libcurl dev
# headers — warn + skip regen when they are not installed rather than
# failing the whole gate.
# HNL_GATE_SKIP_REGEN=1 skips the regen leg — used by `hnl run gate`
# (pkg.hnl), whose dependsOn regen task has already produced fresh
# handl-packages/generated/ output (cache hit restores it, miss re-ran
# the same `hnl codegen c` command).
if [ "${HNL_GATE_SKIP_REGEN:-0}" = "1" ]; then
  echo "== hnl codegen skipped (HNL_GATE_SKIP_REGEN=1) =="
elif [ -f "$SPEC_DIR/curl.h" ]; then
  echo "== hnl codegen c $SPEC_DIR/curl.h --output $GEN_DIR/curl =="
  if resolve_header curl/curl.h >/dev/null; then
    "$HNL" codegen c "$SPEC_DIR/curl.h" --output "$GEN_DIR/curl" --config "$SPEC_DIR/curl.codegen.yaml"
  else
    echo "   warning: curl/curl.h not found — skipping curl regen (install libcurl headers)" >&2
  fi
fi

scan_dirs=("$SRC_DIR")
[ -d "$GEN_DIR" ] && scan_dirs+=("$GEN_DIR")

# The corpus is mixed-dialect. This detector mirrors
# `handl-plugin-ext-detect::detect_dialect` — the authority `hnl
# typecheck`/`lint` route on — not the older dogfood gate:
#
# - `Dialect::Contract` (first top-level line `axiom `) is *gateable*:
#   `hnl typecheck` validates it via the contract parser.
# - `Dialect::Arrow` is skipped: top-level `cap`/`op`/`handl`/`tag`
#   declarations, call-form combinators (`arr(`/`first(`/`choice(`/
#   `loop(`/`comp(`/`app(`), or `rec {`.
# - Everything else is `Dialect::Canonical` — including `~>` lambdas and
#   `>>>`/`|||` composition (canonical operators since ADR-0119) and
#   `export name: Sig := impl` contract declarations (P-015).
is_canonical() {
  awk '
  function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
  function strip_comment(s) { gsub(/--.*$/, "", s); return trim(s) }
  function top_level(s) {
    if (s ~ /^[[:space:]]*$/) return ""
    if (s ~ /^[[:space:]]/) return ""
    return strip_comment(s)
  }
  BEGIN { first=1; contract=0; arrow=0 }
  {
    tl = top_level($0)
    if (first && tl != "") {
      if (tl ~ /^axiom /) { contract=1 }
      first = 0
    }
    if (tl ~ /^(cap|op|handl|tag) /) { arrow = 1 }
    code = strip_comment($0)
    if (code != "") {
      if (code ~ /(^|[^a-zA-Z0-9_.])(arr|first|choice|loop|comp|app)\(/)
        { arrow = 1 }
      if (code ~ /(^|[^a-zA-Z0-9_.])rec[[:space:]]*\{/) { arrow = 1 }
    }
  }
  # Contract wins over arrow markers, matching detect_dialect order.
  END { exit ((arrow && !contract) ? 1 : 0) }
  ' "$1"
}

sources=()
tests=()
skipped=0
while IFS= read -r f; do
  if is_canonical "$f"; then
    case "$f" in
      *.test.hnl) tests+=("$f") ;;
      *) sources+=("$f") ;;
    esac
  else
    skipped=$((skipped + 1))
  fi
done < <(find "${scan_dirs[@]}" -name '*.hnl' | sort)

if [ "${#sources[@]}" -eq 0 ] && [ "${#tests[@]}" -eq 0 ]; then
  echo "only non-canonical (arrow/contract) sources under ${scan_dirs[*]}/ — gate skipped"
  exit 0
fi

# Coverage floor: a repo with gateable `.hnl` sources must carry at
# least one `*.test.hnl` (any dialect — file presence is the contract;
# dialect-skipped tests are a separate migration gap). Surfaces that
# are declarations only — contract axioms, generated bindings,
# comment-only doc files — opt out in pkg.hnl:
#   test_coverage: "none",   -- <reason>
test_dirs=()
if declare -p scan_dirs >/dev/null 2>&1; then test_dirs=("${scan_dirs[@]}"); else test_dirs=("$SRC_DIR"); fi
test_files=$(find "${test_dirs[@]}" -name '*.test.hnl' 2>/dev/null | wc -l)
test_files=${test_files//[[:space:]]/}
if [ "$test_files" -eq 0 ] && ! grep -qE 'test_coverage:[[:space:]]*"none"' pkg.hnl 2>/dev/null; then
  echo "hnl gate FAILED: .hnl sources but no *.test.hnl under ${test_dirs[*]}." >&2
  echo "  add a test file, or declare test_coverage: \"none\" in pkg.hnl" >&2
  echo "  (with a -- comment saying why the surface is untestable)." >&2
  exit 1
fi

echo "== hnl typecheck (${#sources[@]} sources, ${#tests[@]} test files, ${skipped} dialect skipped) =="
"$HNL" typecheck "${sources[@]}" ${tests[@]+"${tests[@]}"}

echo
echo "== hnl lint =="
"$HNL" lint "${sources[@]}" ${tests[@]+"${tests[@]}"}

if [ "${#tests[@]}" -gt 0 ]; then
  echo
  # `--jobs 1` inside each file: these suites can share one fixture process,
  # so running a file's cases concurrently makes them fight over it.
  echo "== hnl test (per file; in-file jobs: 1) =="
  failed_files=0
  for t in "${tests[@]}"; do
    echo "-- $t"
    if out=$("$HNL" test --jobs 1 "$t" 2>&1); then
      printf '%s\n' "$out" | tail -2
      continue
    fi
    printf '%s\n' "$out"
    # A package repo ships no host module chain, so cases that reach a native
    # it does not provide (`uchar.*`, `unorm2.*`, …) fail with
    # `call_host: function '<name>' not found`. Those are host-dependent by
    # construction: report them, but do not fail the gate on them alone.
    real=$(printf '%s\n' "$out" | grep '^FAIL' | grep -vc 'call_host: function ' || true)
    if [ "${real:-0}" -eq 0 ]; then
      echo "   (all failures are missing host natives — not counted)"
    else
      failed_files=$((failed_files + 1))
    fi
  done
  if [ "$failed_files" -ne 0 ]; then
    echo "hnl gate FAILED: $failed_files test file(s) with real failures." >&2
    exit 1
  fi
fi

echo
echo "hnl gate passed."
