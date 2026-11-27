// diff-speed-01 — a fast, exact drop-in for makefun-diff 1.0.0.
//
// Written from the published rule (competition.yaml / the reference header):
// lines split on '\n' only, common prefix then common suffix kept, then a
// greedy Myers search that keeps, per diagonal, the path furthest into the
// old text, prefers a deletion when deletion and insertion reach the same
// point, never steps past either end, prunes no edge diagonal, and snakes
// over every run of equal lines. The first path to reach both ends wins.
//
// Speed comes from layout, not from a different algorithm:
//   - every line body is interned once to a small integer id (one Map
//     pass per side; lines with '\n' and bare last lines in separate
//     maps, so "x\n" and "x" never share an id), so the whole search
//     compares integers in typed arrays;
//   - the search keeps only the furthest x per diagonal, in one
//     Int32Array per edit distance d, with x stored as x+1 and 0 meaning
//     "no path on this diagonal" — no per-step objects, no linked lists;
//   - the script is rebuilt by walking that table backwards, recomputing
//     each step's deletion/insertion choice from the stored table, which
//     reproduces the forward tie-break exactly;
//   - prefix/suffix trimming happens on ids, and the patch is emitted
//     into one string array joined once.
//
// No state is kept between calls: each run() interns and searches alone.

const KEEP = 0;
const DELETE = 1;
const INSERT = 2;

/** Split a text into its line bodies: cut after every '\n' and drop the
 * empty tail piece a trailing newline leaves. The bodies carry no '\n';
 * only the last body of a text that does not end in '\n' is a bare line. */
function splitLines(text) {
  const parts = text.split('\n');
  if (parts[parts.length - 1] === '') parts.pop();
  return parts;
}

/**
 * The edit script of the middle slices A[aLo..aHi) into B[bLo..bHi), as two
 * parallel arrays: kinds[i] in {KEEP, DELETE, INSERT} and counts[i].
 * Callers handle the trivial all-empty / one-side-empty middles themselves.
 */
function middleRuns(A, aLo, aHi, B, bLo, bHi) {
  const N = aHi - aLo;
  const M = bHi - bLo;
  // Views of the middle slices, each padded with a sentinel id (-1 / -2,
  // never a real id) so the snake loop needs no bounds checks: it stops
  // where the two sentinels differ, exactly at the slice ends.
  const A2 = new Int32Array(N + 1);
  A2.set(A.subarray(aLo, aHi));
  A2[N] = -1;
  const B2 = new Int32Array(M + 1);
  B2.set(B.subarray(bLo, bHi));
  B2[M] = -2;
  // The only diagonal that can finish is k = N - M.
  const kTarget = N - M;
  // Table of furthest-x values: vs[d] is an Int32Array of length 2d+1,
  // vs[d][k + d] holds (x after the snake at distance d on diagonal k) + 1,
  // or 0 when no path reached that diagonal.
  const vs = [];
  // d = 0: the opening snake from the first lines of both slices.
  let x = 0;
  let y = 0;
  while (A2[x] === B2[y]) {
    x++;
    y++;
  }
  const v0 = new Int32Array(1);
  v0[0] = x + 1;
  vs.push(v0);
  let D = 0;
  let kEnd = 0;
  if (x === N && y === M) {
    return { kinds: x > 0 ? [KEEP] : [], counts: x > 0 ? [x] : [] };
  }
  const maxD = N + M;
  outer: for (let d = 1; d <= maxD; d++) {
    const prev = vs[d - 1];
    const cur = new Int32Array(2 * d + 1);
    vs.push(cur);
    const top = 2 * d;
    const last = top - 2;
    // Running pair: at step j the deletion candidate reads prev[j-2] and
    // the insertion candidate prev[j]; the next step reuses prev[j] as its
    // deletion candidate, so each slot is loaded once.
    let pvD = 0;
    let pvI = prev[0];
    for (let j = 0; j <= top; j += 2) {
      const k = j - d;
      // Deletion candidate: the d-1 path on diagonal k-1, one old line on.
      // Insertion candidate: the d-1 path on diagonal k+1, one new line on.
      // A stored 0 means no path reached that diagonal.
      let canDel = false;
      let delX = 0; // pre-snake x if the deletion is taken
      let byDel = -2;
      if (pvD !== 0) {
        const px = pvD - 1; // furthest x at d-1 on diagonal k-1
        if (px < N) {
          canDel = true;
          delX = px + 1;
          byDel = px; // oldPos + 1 of the deletion's path
        }
      }
      let canIns = false;
      let insX = 0; // pre-snake x if the insertion is taken
      let byIns = -2;
      if (pvI !== 0) {
        const px = pvI - 1; // furthest x at d-1 on diagonal k+1
        if (px - 1 - k < M) {
          canIns = true;
          insX = px;
          byIns = px - 1; // oldPos of the insertion's path
        }
      }
      // Advance the running pair before any continue below.
      const nextD = pvI;
      const nextI = j + 2 <= last ? prev[j + 2] : 0;
      pvD = nextD;
      pvI = nextI;
      if (!canDel && !canIns) {
        cur[j] = 0;
        continue;
      }
      // The reference tie-break: further into the old text wins, and a
      // deletion wins when both reach the same point.
      let sx = canDel && (!canIns || byDel >= byIns) ? delX : insX;
      let sy = sx - k;
      while (A2[sx] === B2[sy]) {
        sx++;
        sy++;
      }
      cur[j] = sx + 1;
      if (k === kTarget && sx === N) {
        D = d;
        kEnd = k;
        break outer;
      }
    }
  }
  if (D === 0) throw new Error('makefun-diff: the search ended without reaching both ends');

  // Walk the table backwards, recomputing each step's choice from the
  // stored values so the rebuilt script is the forward search's own.
  const rKinds = [];
  const rCounts = [];
  const pushRev = (kind, count) => {
    if (count <= 0) return;
    const n = rKinds.length;
    if (n > 0 && rKinds[n - 1] === kind) rCounts[n - 1] += count;
    else {
      rKinds.push(kind);
      rCounts.push(count);
    }
  };
  let d = D;
  let k = kEnd;
  x = N;
  while (d > 0) {
    const prev = vs[d - 1];
    const j = k + d;
    let canDel = false;
    let delX = 0;
    let byDel = -2;
    if (j >= 2) {
      const pv = prev[j - 2];
      if (pv !== 0) {
        const px = pv - 1;
        if (px < N) {
          canDel = true;
          delX = px + 1;
          byDel = px;
        }
      }
    }
    let canIns = false;
    let insX = 0;
    let byIns = -2;
    if (j <= 2 * d - 2) {
      const pv = prev[j];
      if (pv !== 0) {
        const px = pv - 1;
        if (px - 1 - k < M) {
          canIns = true;
          insX = px;
          byIns = px - 1;
        }
      }
    }
    const isDel = canDel && (!canIns || byDel >= byIns);
    const xMid = isDel ? delX : insX;
    pushRev(KEEP, x - xMid);
    if (isDel) {
      pushRev(DELETE, 1);
      x = xMid - 1;
      k = k - 1;
    } else {
      pushRev(INSERT, 1);
      x = xMid;
      k = k + 1;
    }
    d--;
  }
  pushRev(KEEP, x);
  rKinds.reverse();
  rCounts.reverse();
  return { kinds: rKinds, counts: rCounts };
}

/** One patch line: op, the line body, its newline, and a '%' line when the
 * line had no newline of its own. */
function written(op, body, hasNewline) {
  return hasNewline ? op + body + '\n' : op + body + '\n%\n';
}

/** makefun-diff 1.0.0's answer for one case's input { old, new }. */
export function run(input) {
  if (input === null || typeof input !== 'object' || typeof input.old !== 'string' || typeof input.new !== 'string') {
    throw new TypeError('makefun-diff: the input is { old, new }, two strings');
  }
  const oldText = input.old;
  const newText = input.new;
  const aStr = splitLines(oldText);
  const bStr = splitLines(newText);
  const n = aStr.length;
  const m = bStr.length;
  const aBare = n > 0 && oldText.charCodeAt(oldText.length - 1) !== 10;
  const bBare = m > 0 && newText.charCodeAt(newText.length - 1) !== 10;

  // Intern both sides to small integer ids. Lines with '\n' and bare last
  // lines (without) live in separate maps, so "x\n" and "x" can never
  // share an id, while equal bare lines in both texts do share one. Keys
  // are the split pieces themselves — no per-line string is ever built.
  const mapNl = new Map();
  const mapBare = new Map();
  let nextId = 0;
  const intern = (strs, bare, ids) => {
    const last = strs.length - 1;
    for (let i = 0; i < strs.length; i++) {
      const mp = bare && i === last ? mapBare : mapNl;
      const s = strs[i];
      let id = mp.get(s);
      if (id === undefined) {
        id = nextId++;
        mp.set(s, id);
      }
      ids[i] = id;
    }
  };
  const A = new Int32Array(n);
  intern(aStr, aBare, A);
  const B = new Int32Array(m);
  intern(bStr, bBare, B);

  // Common prefix, then common suffix of what is left, on ids.
  let prefix = 0;
  while (prefix < n && prefix < m && A[prefix] === B[prefix]) prefix++;
  let suffix = 0;
  while (suffix < n - prefix && suffix < m - prefix && A[n - 1 - suffix] === B[m - 1 - suffix]) suffix++;
  const aLo = prefix;
  const aHi = n - suffix;
  const bLo = prefix;
  const bHi = m - suffix;

  // The run list: prefix keep, the middle script, suffix keep.
  const kinds = [];
  const counts = [];
  const pushRun = (kind, count) => {
    if (count <= 0) return;
    const t = kinds.length;
    if (t > 0 && kinds[t - 1] === kind) counts[t - 1] += count;
    else {
      kinds.push(kind);
      counts.push(count);
    }
  };
  pushRun(KEEP, prefix);
  if (aHi > aLo && bHi > bLo) {
    const mid = middleRuns(A, aLo, aHi, B, bLo, bHi);
    for (let i = 0; i < mid.kinds.length; i++) pushRun(mid.kinds[i], mid.counts[i]);
  } else if (aHi > aLo) {
    pushRun(DELETE, aHi - aLo);
  } else if (bHi > bLo) {
    pushRun(INSERT, bHi - bLo);
  }
  pushRun(KEEP, suffix);

  // Group the runs into change runs: stretches of deletes/inserts
  // between two kept lines, each with its old/new start and totals.
  const changes = [];
  let o = 0;
  let p = 0;
  let deleted = 0;
  let inserted = 0;
  for (let i = 0; i < kinds.length; i++) {
    const kind = kinds[i];
    const count = counts[i];
    if (kind === KEEP) {
      o += count;
      p += count;
      continue;
    }
    let c = changes.length > 0 ? changes[changes.length - 1] : undefined;
    if (c === undefined || c.o + c.dels !== o || c.p + c.ins !== p) {
      c = { o, p, dels: 0, ins: 0 };
      changes.push(c);
    }
    if (kind === DELETE) {
      c.dels += count;
      o += count;
      deleted += count;
    } else {
      c.ins += count;
      p += count;
      inserted += count;
    }
  }

  // Group change runs into hunks: runs at most 6 kept lines apart share one.
  const hunks = [];
  for (let i = 0; i < changes.length; i++) {
    const c = changes[i];
    const h = hunks.length > 0 ? hunks[hunks.length - 1] : undefined;
    const prev = h !== undefined ? h[h.length - 1] : undefined;
    if (prev !== undefined && c.o - (prev.o + prev.dels) <= 6) h.push(c);
    else hunks.push([c]);
  }

  const out = [`makefun-diff/1 old=${n} new=${m} hunks=${hunks.length} deleted=${deleted} inserted=${inserted}\n`];
  for (let hi = 0; hi < hunks.length; hi++) {
    const h = hunks[hi];
    const first = h[0];
    const last = h[h.length - 1];
    const oldStart = first.o - 3 > 0 ? first.o - 3 : 0;
    const newStart = first.p - (first.o - oldStart);
    const after = n - (last.o + last.dels) < 3 ? n - (last.o + last.dels) : 3;
    const oldEnd = last.o + last.dels + after;
    const newEnd = last.p + last.ins + after;
    out.push(`@ ${oldStart + 1} ${oldEnd - oldStart} ${newStart + 1} ${newEnd - newStart}\n`);
    let at = oldStart;
    for (let ci = 0; ci < h.length; ci++) {
      const c = h[ci];
      for (; at < c.o; at++) out.push(written('=', aStr[at], !(aBare && at === n - 1)));
      for (let t = 0; t < c.dels; t++) out.push(written('-', aStr[c.o + t], !(aBare && c.o + t === n - 1)));
      for (let t = 0; t < c.ins; t++) out.push(written('+', bStr[c.p + t], !(bBare && c.p + t === m - 1)));
      at = c.o + c.dels;
    }
    for (; at < oldEnd; at++) out.push(written('=', aStr[at], !(aBare && at === n - 1)));
  }
  return out.join('');
}
