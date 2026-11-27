# diff-speed-01 — WASM end-to-end

[![diff-speed-01](https://make.fun/badge/diff-speed-01-run-20261126.svg)](https://make.fun/competitions/diff-speed-01-run-20261126)
[![rank](https://make.fun/badge/diff-speed-01-run-20261126/meongs123/diff-speed-01/rank.svg)](https://make.fun/competitions/diff-speed-01-run-20261126)
[![reward](https://make.fun/badge/diff-speed-01-run-20261126/meongs123/diff-speed-01/reward.svg)](https://make.fun/competitions/diff-speed-01-run-20261126)

A faster drop-in for make.fun's own `makefun-diff` 1.0.0, for the
[diff-speed-01](https://make.fun/competitions/diff-speed-01-run-20261126)
competition. `run(input)` returns exactly `makefun-diff`'s answer — the
`makefun-diff/1` patch of `{ old, new }` — for every input, and does it by
running the whole diff pipeline inside a small hand-written WebAssembly
module.

## How it works

`solve.js` embeds a WebAssembly module (source: `tools/diff.wat`, assembled
at build time with `wabt` — build-time only, not shipped) and exposes
`run({ old, new })`. One JS↔WASM crossing per case. Inside the module:

1. **Tokenise + intern** — each text is split after every `\n` (a `\r` is
   part of its line; a last line without `\n` is a line too) and each
   distinct line is interned to a `u32` id.
2. **Unique 4-gram seeds** — 4-grams occurring exactly once in each text
   anchor the alignment.
3. **Fenwick longest chain** — the seeds are chained in lexicographically
   smallest (LEX-MIN) order. The chain reconstruction first tries a strict
   pick and retries relaxed (a successor may sit on a longer chain via
   another route); either way the result is the true LEX-MIN chain.
4. **Exact Myers in the gaps** — the regions between chained seeds are
   diffed with the exact greedy Myers (deletion-wins tie-break, no
   edge-diagonal pruning, snake after every step).
5. **Independent minimal-D check** — the seed path's edit count is verified
   against a bit-parallel LCS computed in WASM (`Dmin = n+m-2*LCS`,
   Crochemore/Allison-Dix), which does not depend on the seed, chain, or
   banded path at all. A mismatch falls back to a full exact Myers. (The
   old check — banded vs seed — was vacuous: a suboptimal seed path whose
   minimum inside the band equalled it was never caught. The LEX-MIN
   hypothesis is false on this distribution; the seed path is non-minimal
   in ~4% of cases.)
6. **Two-width diagonal-banded Myers repair** — a banded Myers around the
   seed path's diagonal profile re-derives the greedy script. A banded
   repair equals the vendor greedy script iff the greedy path stays
   inside the band (clipping only ever shrinks the losing predecessor,
   so it cannot flip an argmax on the path). The greedy path usually
   stays within ±4 of the seed path, but one fuzz case drifted to 42,
   outside the ±32 band, and produced a different minimal-D script
   (same D, same hunks, one hunk boundary shifted). So the repair runs
   at TWO widths (32 and 256) and the scripts must agree exactly;
   whenever they disagree, or the repair's edit count differs from the
   seed path's, or any step fails, the entry falls back to a full exact
   Myers. The remaining hole (greedy path outside both bands with both
   repairs agreeing on the same wrong script) was not observed in 840+
   cases; the largest drift seen is 42 against the 256 width.
7. **Patch emit** — the `makefun-diff/1` header, hunks merged when at most
   6 kept lines apart, deletions before insertions within a change, and a
   `%` line after a bare final line.

No cache between cases, no reads outside the repository, no network, no
wall-clock tricks, no randomness in the deterministic path.

## Capacity and the JS floor

The WASM buffers hold 6 MiB per text (new layout: BUFA/BUFB 6 MiB each;
the old 1.5 MiB cap silently overflowed past ~1.57 MB and corrupted the
input — the F1 bug). Every WASM region has a capacity guard; a guard trip
returns a negative code and `solve.js` answers with the team's own exact
JS floor (`js-fallback.js`, the JS entry's Myers, copied verbatim) instead
of emitting a corrupt patch. Inputs over the 6 MiB cap go to the JS floor
directly. Lone surrogates are escaped before UTF-8 encoding (TextEncoder
would turn them into U+FFFD) and the patch is unescaped afterwards, so
they round-trip exactly.

## Layout

- `solve.js` — the entry: `run(input)`, WASM embedded as base64.
- `js-fallback.js` — the team's own exact JS Myers, emergency fallback.
- `main.ts` — the driver: reads `/input/cases.json`, answers each case
  alone with `run`, writes `/output/answers.json`.
- `tools/diff.wat` — the hand-written WebAssembly source.
- `tools/solve-template.js` — the `solve.js` template (with a
  `__WASM_B64__` placeholder for the embedded bytes).
- `tools/build-wasm.mjs` — rebuilds the module and regenerates `solve.js`
  (`node tools/build-wasm.mjs`); it deletes the assembled `.wasm` (none
  ships in the repo) and re-verifies the embed against a fresh assembly
  by sha256.
- `tools/wabt/` — build-time assembler, not shipped or imported at runtime.
- `package.json` — `{"type":"module"}` (no module-type warning).

## Build & run

```sh
node tools/build-wasm.mjs   # assemble tools/diff.wat -> solve.js
node main.ts                # with /input/cases.json present
```

## Licence

MIT — see [LICENSE](LICENSE).
