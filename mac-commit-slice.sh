#!/usr/bin/env bash
# mac-commit-slice.sh — Transactional commit-slice sample runner for macOS.
# Cuts a slice of a pushed commit (or of a buffered run), stages/runs/tests ONLY
# that slice in an isolated buffer, prints the sliced commit hash and diff, and
# reverts by default so the Mac is left completely unchanged.
# Zero dependencies: bash, git, and standard macOS/POSIX tools.
# Uses APFS copy-on-write (cp -cR) on macOS, with cp -R fallback elsewhere.

set -euo pipefail

MODE="revert"          # revert (default) | keep | commit
FROM_REPO=""
FROM_COMMIT=""
TARGET_DIR=""
RUN_CMD=""
TEST_CMD=""
SLICES=()
SAMPLE_MODE=0

DEFAULT_REPO="https://github.com/fitzyracing1/mac-buffered-run.git"
DEFAULT_COMMIT="69903cd"
DEFAULT_SLICE="mac-buffered-run.sh"

usage() {
  cat << 'USAGE'
Usage: ./mac-commit-slice.sh [options]

Cut a slice of a pushed commit:
  --from-repo <url-or-path>   Source repository (sample default: https://github.com/fitzyracing1/mac-buffered-run.git)
  --from-commit <ref>        Commit to slice (sample default: 69903cd; otherwise HEAD)
  --slice <paths>            Pathspecs to keep, comma-separated and/or repeated
                             (sample default: mac-buffered-run.sh)

Cut a slice of a buffered run's own changes:
  --target <dir>             Directory to snapshot into the buffer
  --cmd <command>            Command to run inside the buffered workspace
  --test <command>           Test command to run against the sliced state
  --slice <paths>            Only these paths enter the sliced commit, diff, test, and --commit

Modes:
  (default)                  Revert: discard the buffer and verify the host / --target SHA-256 is unchanged
  --keep                     Keep the buffer so you can inspect git log and git diff
  --commit                   Apply ONLY the sliced changes back to --target if tests pass,
                             and save a rollback .patch in /tmp
  -h, --help                 Show this help

With no arguments, runs the built-in sample: slice mac-buffered-run.sh out of
pushed commit 69903cd of fitzyracing1/mac-buffered-run, test it in isolation, revert.
USAGE
}

die() { echo "error: $*" >&2; exit 1; }

add_slices() {
  local raw="$1" part
  local IFS=','
  # shellcheck disable=SC2086
  for part in $raw; do
    part="${part#"${part%%[![:space:]]*}"}"
    part="${part%"${part##*[![:space:]]}"}"
    [[ -z "$part" ]] && continue
    case "$part" in
      /*) die "slice path must be relative: $part" ;;
      ..|../*|*/..|*/../*) die "slice path must not contain ..: $part" ;;
    esac
    SLICES+=("$part")
  done
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from-repo)   [[ $# -ge 2 ]] || die "--from-repo needs a value"; FROM_REPO="$2"; shift 2 ;;
    --from-commit) [[ $# -ge 2 ]] || die "--from-commit needs a value"; FROM_COMMIT="$2"; shift 2 ;;
    --target)      [[ $# -ge 2 ]] || die "--target needs a value"; TARGET_DIR="$2"; shift 2 ;;
    --cmd)         [[ $# -ge 2 ]] || die "--cmd needs a value"; RUN_CMD="$2"; shift 2 ;;
    --test)        [[ $# -ge 2 ]] || die "--test needs a value"; TEST_CMD="$2"; shift 2 ;;
    --slice)       [[ $# -ge 2 ]] || die "--slice needs a value"; add_slices "$2"; shift 2 ;;
    --keep)        MODE="keep"; shift ;;
    --commit)      MODE="commit"; shift ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ -n "$TARGET_DIR" && ( -n "$FROM_REPO" || -n "$FROM_COMMIT" ) ]]; then
  die "use either --target (slice a buffered run) or --from-repo/--from-commit (slice a pushed commit), not both"
fi

if [[ -z "$TARGET_DIR" && -z "$FROM_REPO" && -z "$FROM_COMMIT" && ${#SLICES[@]} -eq 0 && -z "$RUN_CMD" && -z "$TEST_CMD" ]]; then
  SAMPLE_MODE=1
fi

if [[ -z "$TARGET_DIR" ]]; then
  if [[ -z "$FROM_REPO" ]]; then
    FROM_REPO="$DEFAULT_REPO"
  fi
  if [[ -z "$FROM_COMMIT" ]]; then
    if [[ "$SAMPLE_MODE" -eq 1 || "$FROM_REPO" == "$DEFAULT_REPO" ]]; then
      FROM_COMMIT="$DEFAULT_COMMIT"
    else
      FROM_COMMIT="HEAD"
    fi
  fi
  if [[ ${#SLICES[@]} -eq 0 ]]; then
    SLICES=("$DEFAULT_SLICE")
  fi
fi

# Isolated buffer
BUFFER_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/mac-commit-slice.XXXXXX")"
WORK_DIR="$BUFFER_ROOT/work"
ISO_HOME="$BUFFER_ROOT/home"
ISO_TMP="$BUFFER_ROOT/tmp"
SRC_DIR="$BUFFER_ROOT/source"
FULL_DIR="$BUFFER_ROOT/full"
mkdir -p "$WORK_DIR" "$ISO_HOME" "$ISO_TMP"

cleanup() {
  if [[ "$MODE" != "keep" && -d "$BUFFER_ROOT" ]]; then
    rm -rf "$BUFFER_ROOT"
  fi
}
trap cleanup EXIT

hash_stream() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256
  else
    sha256sum
  fi
}

# Deterministic directory fingerprint (contents, modes, symlink targets).
dir_fingerprint() {
  local d="$1"
  if [[ ! -d "$d" ]]; then
    echo "none"
    return
  fi
  (
    cd "$d"
    find . \( -type f -o -type l \) | LC_ALL=C sort | while IFS= read -r f; do
      if [[ -L "$f" ]]; then
        printf 'L %s %s\n' "$f" "$(readlink "$f")"
      else
        printf 'F %s %s ' "$f" "$(ls -l "$f" | awk '{print $1}')"
        hash_stream < "$f" | awk '{print $1}'
      fi
    done
  ) | hash_stream | awk '{print $1}'
}

clone_into() {
  local src="$1" dest="$2"
  mkdir -p "$dest"
  if [[ "$(uname -s)" == "Darwin" ]] && cp -cR "$src/." "$dest/" 2>/dev/null; then
    echo "    Cloned $src using APFS copy-on-write (cp -cR)."
  else
    cp -R "$src/." "$dest/"
    echo "    Copied $src into buffer (cp -R)."
  fi
}

copy_one() {
  local src="$1" dest="$2"
  mkdir -p "$(dirname "$dest")"
  rm -rf "$dest"
  if [[ -L "$src" ]]; then
    cp -R "$src" "$dest"
  elif [[ "$(uname -s)" == "Darwin" ]] && cp -cR "$src" "$dest" 2>/dev/null; then
    :
  else
    cp -R "$src" "$dest"
  fi
}

# Copy path $3 from tree $1 into tree $2, or delete it from $2 if missing in $1.
place_path() {
  local src_root="$1" dst_root="$2" rel="$3"
  rel="${rel#./}"
  if [[ -e "$src_root/$rel" || -L "$src_root/$rel" ]]; then
    copy_one "$src_root/$rel" "$dst_root/$rel"
  else
    rm -rf "$dst_root/$rel"
  fi
}

init_buffer_git() {
  local d="$1"
  (
    cd "$d"
    rm -rf .git
    git init -q
    git config user.name "mac-commit-slice"
    git config user.email "slice@local"
    git config commit.gpgsign false
    git add -A
    git commit -q --allow-empty -m "baseline"
  )
}

isolated() {
  local cmd="$1"
  (
    cd "$WORK_DIR"
    env -i \
      PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin" \
      HOME="$ISO_HOME" \
      TMPDIR="$ISO_TMP" \
      XDG_CONFIG_HOME="$ISO_HOME/.config" \
      XDG_CACHE_HOME="$ISO_HOME/.cache" \
      bash -c "$cmd"
  )
}

# Drop every change that is not inside one of the slice pathspecs.
# WORK_DIR currently holds the full result. Baseline is BASE_COMMIT.
keep_only_slice() {
  local p
  rm -rf "$FULL_DIR"
  mkdir -p "$FULL_DIR"
  # Snapshot the full post-run tree (excluding the buffer's own .git)
  (
    cd "$WORK_DIR"
    # copy contents except .git
    find . -mindepth 1 -maxdepth 1 ! -name .git -exec cp -R {} "$FULL_DIR/" \;
  )
  git -C "$WORK_DIR" reset --hard -q "$BASE_COMMIT"
  git -C "$WORK_DIR" clean -fdq
  if [[ ${#SLICES[@]} -eq 0 ]]; then
    # No slice given for a buffered run: keep every change.
    (
      cd "$FULL_DIR"
      find . -mindepth 1 -maxdepth 1 -exec cp -R {} "$WORK_DIR/" \;
    )
    return
  fi
  for p in "${SLICES[@]}"; do
    place_path "$FULL_DIR" "$WORK_DIR" "$p"
  done
}

slice_list() {
  local p out=""
  for p in "${SLICES[@]}"; do
    if [[ -n "$out" ]]; then out="$out, "; fi
    out="$out$p"
  done
  if [[ -z "$out" ]]; then out="(all changed paths)"; fi
  printf '%s' "$out"
}

HOST_DIR=""
BEFORE_HASH="none"
SOURCE_IS_LOCAL=0
LOCAL_SOURCE=""

echo "==> [1/5] BUFFER: Preparing isolated workspace at $WORK_DIR"
echo "    Slice: $(slice_list)"

if [[ -n "$TARGET_DIR" ]]; then
  [[ -d "$TARGET_DIR" ]] || die "--target is not a directory: $TARGET_DIR"
  TARGET_DIR="$(cd "$TARGET_DIR" && pwd)"
  HOST_DIR="$TARGET_DIR"
  BEFORE_HASH="$(dir_fingerprint "$TARGET_DIR")"
  clone_into "$TARGET_DIR" "$WORK_DIR"
  init_buffer_git "$WORK_DIR"
else
  # Slice a pushed commit. Never write into a local source repo.
  if [[ -d "$FROM_REPO" ]]; then
    SOURCE_IS_LOCAL=1
    LOCAL_SOURCE="$(cd "$FROM_REPO" && pwd)"
    HOST_DIR="$LOCAL_SOURCE"
    BEFORE_HASH="$(dir_fingerprint "$LOCAL_SOURCE")"
    git clone -q --no-local "$LOCAL_SOURCE" "$SRC_DIR"
    echo "    Cloned local repository $LOCAL_SOURCE into the buffer."
  else
    HOST_DIR="$(pwd)"
    BEFORE_HASH="$(dir_fingerprint "$HOST_DIR")"
    git clone -q "$FROM_REPO" "$SRC_DIR"
    echo "    Cloned $FROM_REPO into the buffer."
  fi

  RESOLVED="$(git -C "$SRC_DIR" rev-parse --verify "${FROM_COMMIT}^{commit}")" \
    || die "cannot resolve commit: $FROM_COMMIT"
  echo "    Source commit: $RESOLVED"

  # Baseline is the parent tree, so the diff is the slice of what this commit changed.
  # A root commit has an empty parent.
  if git -C "$SRC_DIR" rev-parse --verify "${RESOLVED}^" >/dev/null 2>&1; then
    PARENT="$(git -C "$SRC_DIR" rev-parse "${RESOLVED}^")"
    git -C "$SRC_DIR" checkout -q "$PARENT"
    echo "    Baseline parent: $PARENT"
  else
    git -C "$SRC_DIR" checkout -q "$RESOLVED"
    echo "    Baseline parent: (none; root commit, empty baseline)"
  fi

  # Materialize baseline into WORK_DIR without the source .git
  if git -C "$SRC_DIR" rev-parse --verify "${RESOLVED}^" >/dev/null 2>&1; then
    (
      cd "$SRC_DIR"
      git archive --format=tar HEAD | tar -x -C "$WORK_DIR"
    )
  else
    : # empty baseline
  fi
  init_buffer_git "$WORK_DIR"

  # Extract the commit tree, then keep only sliced paths on top of the baseline.
  COMMIT_TREE="$BUFFER_ROOT/commit-tree"
  mkdir -p "$COMMIT_TREE"
  git -C "$SRC_DIR" archive --format=tar "$RESOLVED" | tar -x -C "$COMMIT_TREE"
  rm -rf "$FULL_DIR"
  mkdir -p "$FULL_DIR"
  # full = baseline, then overlay entire commit (so deletions in the commit are represented)
  (
    cd "$WORK_DIR"
    find . -mindepth 1 -maxdepth 1 ! -name .git -exec cp -R {} "$FULL_DIR/" \;
  )
  # Replace FULL_DIR contents with the commit tree
  find "$FULL_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} \;
  (
    cd "$COMMIT_TREE"
    find . -mindepth 1 -maxdepth 1 -exec cp -R {} "$FULL_DIR/" \;
  )
fi

BASE_COMMIT="$(git -C "$WORK_DIR" rev-parse HEAD)"
BASE_SHORT="$(git -C "$WORK_DIR" rev-parse --short HEAD)"
echo "    Baseline commit: $BASE_SHORT"

RUN_EXIT=0

if [[ -n "$TARGET_DIR" ]]; then
  echo "==> [2/5] RUN: Executing inside isolated environment (HOME=$ISO_HOME)"
  if [[ -z "$RUN_CMD" ]]; then
    RUN_CMD='true'
  fi
  isolated "$RUN_CMD" || RUN_EXIT=$?
  echo "    Run exit code: $RUN_EXIT"
  keep_only_slice
else
  echo "==> [2/5] SLICE: Cutting selected paths out of source commit $RESOLVED"
  # WORK_DIR is baseline. Overlay only sliced paths from the commit tree.
  for p in "${SLICES[@]}"; do
    place_path "$FULL_DIR" "$WORK_DIR" "$p"
  done
  if [[ -n "$RUN_CMD" ]]; then
    echo "    Running command inside isolated environment (HOME=$ISO_HOME)"
    isolated "$RUN_CMD" || RUN_EXIT=$?
    echo "    Run exit code: $RUN_EXIT"
    # If the command changed files, keep only the slice again so unsliced edits cannot enter.
    keep_only_slice
  fi
fi

(
  cd "$WORK_DIR"
  git add -A
  git commit -q --allow-empty -m "sliced commit ($(slice_list))"
)
SLICE_COMMIT="$(git -C "$WORK_DIR" rev-parse HEAD)"
SLICE_SHORT="$(git -C "$WORK_DIR" rev-parse --short HEAD)"
echo "    Sliced commit: $SLICE_COMMIT"
echo "    Diff against baseline:"
git -C "$WORK_DIR" diff --stat "$BASE_COMMIT" "$SLICE_COMMIT" | sed 's/^/      /'
echo "    Diff:"
git -C "$WORK_DIR" diff "$BASE_COMMIT" "$SLICE_COMMIT" | sed 's/^/      /'

# Confirm the sliced commit only touches sliced paths, when slices were named.
if [[ ${#SLICES[@]} -gt 0 ]]; then
  unexpected=0
  while IFS= read -r changed; do
    [[ -z "$changed" ]] && continue
    matched=0
    for p in "${SLICES[@]}"; do
      p="${p#./}"
      p="${p%/}"
      if [[ "$changed" == "$p" || "$changed" == "$p/"* ]]; then
        matched=1
        break
      fi
    done
    if [[ "$matched" -eq 0 ]]; then
      echo "    WARNING: unsliced path entered the sliced commit: $changed" >&2
      unexpected=1
    fi
  done < <(git -C "$WORK_DIR" diff --name-only "$BASE_COMMIT" "$SLICE_COMMIT")
  if [[ "$unexpected" -ne 0 ]]; then
    die "sliced commit contains paths outside the slice"
  fi
fi

echo "==> [3/5] TEST: Verifying sliced state"
if [[ -z "$TEST_CMD" ]]; then
  if [[ -z "$TARGET_DIR" ]]; then
    TEST_CMD='test -f mac-buffered-run.sh && bash -n mac-buffered-run.sh && test ! -e README.md && test ! -e LICENSE && grep -q "mac-buffered-run" mac-buffered-run.sh'
  else
    TEST_CMD='true'
  fi
fi

TEST_EXIT=0
isolated "$TEST_CMD" || TEST_EXIT=$?

if [[ "$RUN_EXIT" -eq 0 && "$TEST_EXIT" -eq 0 ]]; then
  echo "    Tests PASSED."
  PASSED=1
else
  echo "    Tests FAILED (run_exit=$RUN_EXIT, test_exit=$TEST_EXIT)."
  PASSED=0
fi

APPLIED=0
ROLLBACK_PATCH=""

if [[ "$MODE" == "commit" ]]; then
  if [[ "$PASSED" -ne 1 ]]; then
    echo "==> [4/5] REVERT: Refusing to commit because run/tests failed. Target left unchanged."
    git -C "$WORK_DIR" reset --hard -q "$BASE_COMMIT"
    git -C "$WORK_DIR" clean -fdq
  elif [[ -z "$TARGET_DIR" ]]; then
    echo "==> [4/5] REVERT: No --target directory given, so sliced commit changes are not written to disk."
    git -C "$WORK_DIR" reset --hard -q "$BASE_COMMIT"
    git -C "$WORK_DIR" clean -fdq
  else
    ROLLBACK_PATCH="/tmp/mac-commit-slice-rollback-$(date +%Y%m%d-%H%M%S)-$$.patch"
    # Reverse patch: sliced -> baseline, limited to sliced paths (or all if no slice named)
    if [[ ${#SLICES[@]} -gt 0 ]]; then
      git -C "$WORK_DIR" diff --binary "$SLICE_COMMIT" "$BASE_COMMIT" -- "${SLICES[@]}" > "$ROLLBACK_PATCH"
    else
      git -C "$WORK_DIR" diff --binary "$SLICE_COMMIT" "$BASE_COMMIT" > "$ROLLBACK_PATCH"
    fi
    echo "==> [4/5] COMMIT: Applying ONLY sliced changes to $TARGET_DIR"
    if [[ ${#SLICES[@]} -eq 0 ]]; then
      # apply all sliced-commit differences (which are all changes)
      while IFS= read -r changed; do
        [[ -z "$changed" ]] && continue
        place_path "$WORK_DIR" "$TARGET_DIR" "$changed"
      done < <(git -C "$WORK_DIR" diff --name-only "$BASE_COMMIT" "$SLICE_COMMIT")
    else
      for p in "${SLICES[@]}"; do
        place_path "$WORK_DIR" "$TARGET_DIR" "$p"
      done
    fi
    APPLIED=1
    echo "    Applied. Rollback patch: $ROLLBACK_PATCH"
    echo "    To revert later: (cd \"$TARGET_DIR\" && git apply --binary \"$ROLLBACK_PATCH\")"
  fi
elif [[ "$MODE" == "keep" ]]; then
  echo "==> [4/5] KEEP: Host left untouched. Inspect buffer at: $WORK_DIR"
  echo "    Sliced commit: $SLICE_COMMIT"
  echo "    View diff:  git -C \"$WORK_DIR\" diff $BASE_SHORT $SLICE_SHORT"
  echo "    View log:   git -C \"$WORK_DIR\" log --oneline"
  echo "    Delete buf: rm -rf \"$BUFFER_ROOT\""
else
  echo "==> [4/5] REVERT: Resetting to $BASE_SHORT and discarding buffer."
  git -C "$WORK_DIR" reset --hard -q "$BASE_COMMIT"
  git -C "$WORK_DIR" clean -fdq
fi

echo "==> [5/5] VERIFY:"
if [[ "$APPLIED" -eq 1 ]]; then
  AFTER_HASH="$(dir_fingerprint "$TARGET_DIR")"
  echo "    Sliced changes applied to target."
  echo "    Target SHA-256 before: $BEFORE_HASH"
  echo "    Target SHA-256 after:  $AFTER_HASH"
else
  if [[ -n "$HOST_DIR" ]]; then
    AFTER_HASH="$(dir_fingerprint "$HOST_DIR")"
    if [[ "$BEFORE_HASH" == "$AFTER_HASH" ]]; then
      if [[ -n "$TARGET_DIR" ]]; then
        echo "    Target unchanged (SHA-256: $AFTER_HASH)."
      elif [[ "$SOURCE_IS_LOCAL" -eq 1 ]]; then
        echo "    Source repository unchanged (SHA-256: $AFTER_HASH)."
      else
        echo "    Host unchanged (SHA-256: $AFTER_HASH)."
      fi
    else
      echo "    WARNING: fingerprint changed!" >&2
      echo "    before: $BEFORE_HASH" >&2
      echo "    after:  $AFTER_HASH" >&2
      exit 1
    fi
  else
    echo "    Host unchanged (isolated slice completed cleanly)."
  fi
fi

if [[ "$PASSED" -ne 1 ]]; then
  exit 1
fi
if [[ "$MODE" == "commit" && "$PASSED" -ne 1 ]]; then
  exit 1
fi
exit 0
