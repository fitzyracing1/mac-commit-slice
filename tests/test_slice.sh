#!/usr/bin/env bash
# Automated tests for mac-commit-slice.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/mac-commit-slice.sh"
FAILS=0
PASSES=0

pass() { echo "PASS: $*"; PASSES=$((PASSES + 1)); }
fail() { echo "FAIL: $*" >&2; FAILS=$((FAILS + 1)); }

fingerprint() {
  local d="$1"
  (
    cd "$d"
    find . \( -type f -o -type l \) | LC_ALL=C sort | while IFS= read -r f; do
      if [[ -L "$f" ]]; then
        printf 'L %s %s\n' "$f" "$(readlink "$f")"
      else
        printf 'F %s %s ' "$f" "$(ls -l "$f" | awk '{print $1}')"
        if command -v shasum >/dev/null 2>&1; then
          shasum -a 256 < "$f" | awk '{print $1}'
        else
          sha256sum < "$f" | awk '{print $1}'
        fi
      fi
    done
  ) | if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi | awk '{print $1}'
}

echo "== test 1: built-in sample slices mac-buffered-run.sh from pushed commit 69903cd =="
OUT1="$(mktemp)"
set +e
( cd "$ROOT" && "$SCRIPT" ) >"$OUT1" 2>&1
RC1=$?
set -e
if [[ "$RC1" -eq 0 ]] \
  && grep -q "Source commit: 69903cdc89a4187154be09aba1491af33f37d3e0" "$OUT1" \
  && grep -q "Sliced commit:" "$OUT1" \
  && grep -q "mac-buffered-run.sh | 200" "$OUT1" \
  && ! grep -q "README.md |" "$OUT1" \
  && ! grep -q "LICENSE |" "$OUT1" \
  && grep -q "Tests PASSED." "$OUT1" \
  && grep -q "REVERT:" "$OUT1" \
  && grep -q "Host unchanged" "$OUT1"; then
  pass "sample sliced pushed commit 69903cd, tested mac-buffered-run.sh in isolation, reverted"
else
  fail "sample run did not slice/test/revert as expected (exit $RC1)"
  cat "$OUT1" >&2
fi
rm -f "$OUT1"

echo "== test 2: multi-file buffered run keeps only the sliced path =="
T2="$(mktemp -d "${TMPDIR:-/tmp}/mcs-t2.XXXXXX")"
printf 'alpha=1\n' > "$T2/keep.txt"
printf 'beta=1\n' > "$T2/drop.txt"
printf 'gamma=1\n' > "$T2/also.txt"
BEFORE2="$(fingerprint "$T2")"
OUT2="$(mktemp)"
set +e
"$SCRIPT" --target "$T2" \
  --cmd 'printf "alpha=2\n" > keep.txt; printf "beta=2\n" > drop.txt; printf "new\n" > extra.txt' \
  --test 'grep -q "alpha=2" keep.txt && grep -q "beta=1" drop.txt && test ! -e extra.txt' \
  --slice keep.txt >"$OUT2" 2>&1
RC2=$?
set -e
AFTER2="$(fingerprint "$T2")"
if [[ "$RC2" -eq 0 ]] \
  && grep -q "keep.txt" "$OUT2" \
  && ! grep -Eq '^[[:space:]]+drop\.txt \|' "$OUT2" \
  && ! grep -Eq '^[[:space:]]+extra\.txt \|' "$OUT2" \
  && grep -q "Tests PASSED." "$OUT2" \
  && grep -q "Target unchanged" "$OUT2" \
  && [[ "$BEFORE2" == "$AFTER2" ]]; then
  pass "only keep.txt entered the sliced commit/diff; unsliced edits dropped; target unchanged"
else
  fail "multi-file slice did not isolate keep.txt (exit $RC2)"
  cat "$OUT2" >&2
  echo "before=$BEFORE2 after=$AFTER2" >&2
fi
rm -rf "$T2" "$OUT2"

echo "== test 3: --commit --slice applies only the sliced file and rollback patch restores fingerprint =="
T3="$(mktemp -d "${TMPDIR:-/tmp}/mcs-t3.XXXXXX")"
printf 'alpha=1\n' > "$T3/keep.txt"
printf 'beta=1\n' > "$T3/drop.txt"
BEFORE3="$(fingerprint "$T3")"
OUT3="$(mktemp)"
set +e
"$SCRIPT" --target "$T3" \
  --cmd 'printf "alpha=2\n" > keep.txt; printf "beta=2\n" > drop.txt' \
  --test 'grep -q "alpha=2" keep.txt && grep -q "beta=1" drop.txt' \
  --slice keep.txt --commit >"$OUT3" 2>&1
RC3=$?
set -e
PATCH="$(sed -n 's/.*Rollback patch: //p' "$OUT3" | head -n 1)"
KEEP_NOW="$(cat "$T3/keep.txt")"
DROP_NOW="$(cat "$T3/drop.txt")"
if [[ "$RC3" -eq 0 && "$KEEP_NOW" == "alpha=2" && "$DROP_NOW" == "beta=1" && -n "$PATCH" && -f "$PATCH" ]]; then
  set +e
  ( cd "$T3" && git apply --binary "$PATCH" )
  PRC=$?
  set -e
  AFTER3="$(fingerprint "$T3")"
  if [[ "$PRC" -eq 0 && "$AFTER3" == "$BEFORE3" && "$(cat "$T3/keep.txt")" == "alpha=1" && "$(cat "$T3/drop.txt")" == "beta=1" ]]; then
    pass "--commit applied only keep.txt; rollback patch restored original SHA-256"
  else
    fail "rollback patch did not restore target (apply exit $PRC)"
    echo "before=$BEFORE3 after=$AFTER3" >&2
    cat "$OUT3" >&2
  fi
else
  fail "--commit did not apply only the sliced file (exit $RC3)"
  echo "keep=$KEEP_NOW drop=$DROP_NOW patch=$PATCH" >&2
  cat "$OUT3" >&2
fi
rm -rf "$T3" "$OUT3"
[[ -n "${PATCH:-}" && -f "${PATCH:-}" ]] && rm -f "$PATCH"

echo "== test 4: failing test with --commit refuses to apply =="
T4="$(mktemp -d "${TMPDIR:-/tmp}/mcs-t4.XXXXXX")"
printf 'alpha=1\n' > "$T4/keep.txt"
printf 'beta=1\n' > "$T4/drop.txt"
BEFORE4="$(fingerprint "$T4")"
OUT4="$(mktemp)"
set +e
"$SCRIPT" --target "$T4" \
  --cmd 'printf "alpha=2\n" > keep.txt; printf "beta=2\n" > drop.txt' \
  --test 'false' \
  --slice keep.txt --commit >"$OUT4" 2>&1
RC4=$?
set -e
AFTER4="$(fingerprint "$T4")"
if [[ "$RC4" -ne 0 ]] \
  && grep -q "Refusing to commit" "$OUT4" \
  && [[ "$BEFORE4" == "$AFTER4" ]] \
  && [[ "$(cat "$T4/keep.txt")" == "alpha=1" ]] \
  && [[ "$(cat "$T4/drop.txt")" == "beta=1" ]]; then
  pass "failing test refused --commit and left target byte-for-byte unchanged"
else
  fail "failing --commit changed the target or did not refuse (exit $RC4)"
  echo "before=$BEFORE4 after=$AFTER4" >&2
  cat "$OUT4" >&2
fi
rm -rf "$T4" "$OUT4"

echo
echo "Results: $PASSES passed, $FAILS failed"
if [[ "$FAILS" -ne 0 ]]; then
  exit 1
fi
exit 0
