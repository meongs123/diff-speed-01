// Build the WASM module from tools/diff.wat and regenerate solve.js.
// Build-time only: wabt (wat2wasm) is NOT shipped; solve.js embeds the
// resulting bytes as a base64 string. Run: node tools/build-wasm.mjs
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, unlinkSync, writeFileSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const wat = join(root, 'tools', 'diff.wat');
const wasm = join(root, 'tools', 'diff.wasm');
const template = join(root, 'tools', 'solve-template.js');
// wat2wasm (wabt) is a build-time tool only: it is NOT shipped in the repo.
// It is found via $WABT_BIN, or a tools/wabt install, or a wabt install next
// to the workspace (npm install wabt), or a wat2wasm on PATH.
const candidates = [
  process.env.WABT_BIN,
  join(root, 'tools', 'wabt', 'node_modules', '.bin', 'wat2wasm'),
  join(root, '..', 'wabt-shared', 'node_modules', '.bin', 'wat2wasm'),
  'wat2wasm',
].filter(Boolean);
const wabt = candidates.find((c) => c === 'wat2wasm' || existsSync(c));
if (!wabt) throw new Error('wat2wasm (wabt) not found; npm install wabt, or set $WABT_BIN');

const sha256 = (buf) => createHash('sha256').update(buf).digest('hex');

execFileSync(wabt, [wat, '-o', wasm, '--enable-all'], { stdio: 'inherit' });
const bytes = readFileSync(wasm);
const b64 = bytes.toString('base64');
console.log(`wasm ${bytes.length} bytes -> base64 ${b64.length} chars, sha256 ${sha256(bytes)}`);

const tpl = readFileSync(template, 'utf8');
if (!tpl.includes('__WASM_B64__')) throw new Error('solve-template.js: __WASM_B64__ placeholder missing');
const solve = tpl.replace('"__WASM_B64__"', '"' + b64 + '"');
writeFileSync(join(root, 'solve.js'), solve);
console.log('wrote solve.js');

// No .wasm binary file ships in the repo: delete the assembled artefact.
unlinkSync(wasm);
if (existsSync(wasm)) throw new Error('tools/diff.wasm still present after delete');
console.log('deleted tools/diff.wasm');

// Re-verify: re-assemble diff.wat to a temp file and check the base64 embed
// in the freshly written solve.js decodes to exactly those bytes (sha256).
const dir = mkdtempSync(join(tmpdir(), 'diff-wasm-verify-'));
try {
  const wasm2 = join(dir, 'diff.wasm');
  execFileSync(wabt, [wat, '-o', wasm2, '--enable-all'], { stdio: 'inherit' });
  const bytes2 = readFileSync(wasm2);
  const m = readFileSync(join(root, 'solve.js'), 'utf8').match(/WASM_B64 = "([^"]+)"/);
  if (!m) throw new Error('solve.js: WASM_B64 embed not found');
  const embedded = Buffer.from(m[1], 'base64');
  const h1 = sha256(embedded);
  const h2 = sha256(bytes2);
  console.log(`embed sha256 ${h1}`);
  console.log(`fresh sha256 ${h2}`);
  if (h1 !== h2) throw new Error('solve.js embed does NOT match freshly assembled diff.wat');
  console.log('embed verified: solve.js base64 == freshly assembled diff.wat');
} finally {
  rmSync(dir, { recursive: true, force: true });
}
