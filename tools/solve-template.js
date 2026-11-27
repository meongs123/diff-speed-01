// diff-speed-01 entry (WASM end-to-end). 100% original code, written for this
// competition: a hand-written WebAssembly module (tools/diff.wat) that runs the
// whole diff pipeline -- tokenise + intern lines, unique 4-gram seeds, a
// Fenwick longest-chain, exact Myers in the gaps, an INDEPENDENT minimal-D
// check (bit-parallel LCS), a diagonal-banded Myers repair, and patch emit --
// and returns the makefun-diff/1 patch bytes. The WASM bytes are embedded
// here as base64 (no separate .wasm file ships); build-wasm.mjs replaces
// __WASM_B64__ with them and verifies the embed against a fresh assembly.
// The module is the exact greedy Myers of the vendor (deletion-wins tie-break,
// no edge-diagonal pruning); the seed/banded path is a shortcut only in the
// sense that it re-derives the same greedy script faster, and it falls back
// to a full exact Myers whenever the D check, the banded repair, or any
// capacity guard disagrees, so the answer is the greedy script for every
// input the WASM path takes. Inputs the WASM path cannot take at all (a text
// over the 6 MiB buffer cap, a guard trip, a trap) are answered by the
// team's own JS floor (js-fallback.js) instead, so the entry stays exact
// on every input.
import { run as runJsFloor } from './js-fallback.js';
const WASM_B64 = "__WASM_B64__";
const wasmBytes = Buffer.from(WASM_B64, 'base64');
const { instance } = await WebAssembly.instantiate(wasmBytes, {});
const mem = () => new Uint8Array(instance.exports.mem.buffer);
const enc = new TextEncoder();
const dec = new TextDecoder();
// WASM buffer cap (diff.wat $BUF_CAP): a text over this many UTF-8 bytes
// goes to the JS floor instead of overflowing the WASM buffers.
const BUF_CAP = 6291456;
// Lone-surrogate escape: TextEncoder turns lone surrogates into U+FFFD, so
// a text containing one is escaped before UTF-8 encoding and the patch is
// unescaped afterwards. ESC is U+E000 (private use, never a newline);
// ESC+'E' means a literal ESC, ESC+'S'+2 chars encode a lone surrogate
// (value v = codeUnit - 0xD800, 0..2047) as two printable ASCII chars.
// Valid surrogate pairs pass through untouched. The escape is injective
// and newline-preserving, so the diff structure is unchanged.
const ESC = '\uE000';
const NEEDS_ESCAPE = /[\uD800-\uDFFF\uE000]/;
function escapeLone(s) {
  let out = '';
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c === 0xE000) { out += '\uE000E'; continue; }
    if (c >= 0xD800 && c <= 0xDBFF) {
      const c2 = i + 1 < s.length ? s.charCodeAt(i + 1) : -1;
      if (c2 >= 0xDC00 && c2 <= 0xDFFF) { out += s[i] + s[i + 1]; i++; continue; }
      const v = c - 0xD800;
      out += '\uE000S' + String.fromCharCode(0x41 + (v >> 6), 0x21 + (v & 63));
      continue;
    }
    if (c >= 0xDC00 && c <= 0xDFFF) {
      const v = c - 0xD800;
      out += '\uE000S' + String.fromCharCode(0x41 + (v >> 6), 0x21 + (v & 63));
      continue;
    }
    out += s[i];
  }
  return out;
}
function unescapePatch(p) {
  if (p.indexOf('\uE000') < 0) return p;
  let out = '';
  for (let i = 0; i < p.length; i++) {
    if (p.charCodeAt(i) === 0xE000 && i + 1 < p.length) {
      const m = p[i + 1];
      if (m === 'E') { out += '\uE000'; i++; continue; }
      if (m === 'S' && i + 3 < p.length) {
        const v = ((p.charCodeAt(i + 2) - 0x41) << 6) + (p.charCodeAt(i + 3) - 0x21);
        out += String.fromCharCode(0xD800 + v);
        i += 3;
        continue;
      }
    }
    out += p[i];
  }
  return out;
}

/** makefun-diff/1 patch for one case's {old, new} texts. */
export function run(input) {
  if (input === null || typeof input !== 'object' || typeof input.old !== 'string' || typeof input.new !== 'string') {
    throw new TypeError('makefun-diff: the input is { old, new }, two strings');
  }
  const escA = NEEDS_ESCAPE.test(input.old);
  const escB = NEEDS_ESCAPE.test(input.new);
  const aStr = escA ? escapeLone(input.old) : input.old;
  const bStr = escB ? escapeLone(input.new) : input.new;
  const a = enc.encode(aStr);
  const b = enc.encode(bStr);
  if (a.length > BUF_CAP || b.length > BUF_CAP) return runJsFloor(input);
  let n;
  const m = mem();
  try {
    const ap = instance.exports.bufa_ptr();
    const bp = instance.exports.bufb_ptr();
    m.set(a, ap);
    m.set(b, bp);
    n = instance.exports.run_texts(ap, a.length, bp, b.length);
  } catch (e) {
    return runJsFloor(input);
  }
  if (n < 0) return runJsFloor(input);
  const patch = dec.decode(m.subarray(instance.exports.out_ptr(), instance.exports.out_ptr() + n));
  if (escA || escB) return unescapePatch(patch);
  return patch;
}
