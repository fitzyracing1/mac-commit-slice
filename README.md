# mac-commit-slice

Zero-dependency transactional commit-slice runner for macOS.

Cut a **slice** of a pushed commit (or of a buffered run), stage, run, and test **only that slice** in an isolated buffer, print the sliced commit hash and diff, and revert by default so the Mac is left completely unchanged.

## How it works

1. **Buffer:** Clones the source repository or `--target` into an isolated temp directory. On macOS this uses APFS copy-on-write (`cp -cR`); elsewhere it falls back to `cp -R`. The buffer gets its own Git baseline commit.
2. **Slice:** Keeps only the selected pathspecs. For a pushed commit, the baseline is that commit's parent (empty if it is a root commit), and only the sliced paths are taken from the commit. For a buffered run, the command may edit many files, but unsliced edits are dropped before the sliced commit is recorded.
3. **Run / test:** Commands run with `HOME`, `TMPDIR`, and XDG directories pointed inside the buffer. The sliced commit hash and diff are printed.
4. **Revert (default):** Resets to the baseline, deletes the buffer, and verifies the host or `--target` SHA-256 fingerprint is unchanged (`shasum -a 256` on macOS, `sha256sum` fallback).

## Usage

Built-in sample: slice `mac-buffered-run.sh` out of pushed commit `69903cd` of [fitzyracing1/mac-buffered-run](https://github.com/fitzyracing1/mac-buffered-run), test that file in isolation, and revert:

```bash
chmod +x mac-commit-slice.sh
./mac-commit-slice.sh
```

Same slice, spelled out:

```bash
./mac-commit-slice.sh \
  --from-repo https://github.com/fitzyracing1/mac-buffered-run.git \
  --from-commit 69903cd \
  --slice mac-buffered-run.sh
```

Slice a buffered run so only selected paths enter the sliced commit, the diff, the test, and an optional `--commit`:

```bash
./mac-commit-slice.sh \
  --target ~/path/to/folder \
  --cmd "your command" \
  --test "your test" \
  --slice keep.txt,other.txt
```

`--slice` can be repeated or comma-separated.

### Modes

- Default (revert): shows the sliced commit and diff, discards the buffer, and leaves the Mac untouched.
- `--keep`: keeps the buffer so you can inspect `git log` and `git diff`.
- `--commit`: applies **only** the sliced changes back to `--target` if the run and tests pass, and saves a rollback `.patch` in `/tmp`. If tests fail, nothing is applied.

## Tests

```bash
./tests/test_slice.sh
```

## License

MIT
