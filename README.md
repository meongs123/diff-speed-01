# diff-speed-01

[![diff-speed-01](https://make.fun/badge/diff-speed-01-run-20261126.svg)](https://make.fun/bounty/diff-speed-01-run-20261126)
[![rank](https://make.fun/badge/diff-speed-01-run-20261126/meongs123/diff-speed-01/rank.svg)](https://make.fun/bounty/diff-speed-01-run-20261126)
[![reward](https://make.fun/badge/diff-speed-01-run-20261126/meongs123/diff-speed-01/reward.svg)](https://make.fun/bounty/diff-speed-01-run-20261126)

A faster, exact drop-in for [makefun-diff 1.0.0](https://make.fun/bounty/diff-speed-01-run-20261126), written for the [diff-speed-01-run-20261126 bounty on make.fun](https://make.fun/bounty/diff-speed-01-run-20261126). For every case's input `{ old, new }`, `run(input)` returns exactly the patch makefun-diff 1.0.0 returns — same lines, same greedy Myers script (deletion wins ties, no edge-diagonal pruning), same hunks, same `%` lines — only faster.

## How it is faster

Pure JavaScript, no dependencies, no WASM, no cache between cases:

- **Line interning**: every line body is interned once to a small integer id (lines with `\n` and bare last lines in separate maps, so `"x\n"` and `"x"` never share an id), so the whole search compares integers in typed arrays. Keys are the `split('\n')` pieces themselves — no per-line string is ever built.
- **Furthest-x Myers in typed arrays**: the search keeps only the furthest `x` per diagonal, one `Int32Array` per edit distance (`x+1` stored, `0` = no path) — no per-step objects, no linked-list paths.
- **Sentinel-padded slices**: the middle slices are copied once with sentinel ids past their ends, so the snake loop needs no bounds checks.
- **Exact reconstruction**: the script is rebuilt by walking the furthest-x table backwards, recomputing each step's deletion/insertion choice from the stored table, which reproduces the forward tie-break exactly.
- **Prefix/suffix trim on ids**, and the patch emitted into one string array joined once.

## Layout

- `solve.js` — ES module; `run(input)` returns the patch string.
- `main.ts` — the harness driver: reads `/input/cases.json`, answers each case alone with `run`, writes `/output/answers.json`.

## Local results (practice set, 1 CPU, Node 22)

- 4/4 answers byte-identical to the reference.
- 0 mismatches over 32 further cases drawn with the kit's public generator, plus 369 small/medium fuzz and edge cases (empty texts, bare-vs-newline endings, CRLF mixes, duplicate-heavy runs, moved blocks, giant lines, unicode/surrogates).
- CPU time (trimmed mean, 11 runs): **~409 ms** vs house baseline **~1,231 ms** — about **3.0x faster**.

## License

MIT — see [LICENSE](LICENSE).
