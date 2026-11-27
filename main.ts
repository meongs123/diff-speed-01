// diff-speed-01 entry driver. Reads every case from the input directory,
// answers each one alone with run() from solve.js, and writes the answers
// array to the output directory. The input/output directories default to
// /input and /output and can be overridden with MAKEFUN_INPUT_DIR and
// MAKEFUN_OUTPUT_DIR when running outside a container.
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { setFlagsFromString } from 'node:v8';

// Keep V8's incremental marking off for the whole run, exactly as the house
// baseline does; set before solve.js is imported so its WASM work runs
// under the same flag.
setFlagsFromString('--no-incremental-marking');

const { run } = (await import(new URL('./solve.js', import.meta.url).href)) as {
  run: (input: unknown) => unknown;
};

const INPUT_DIR = process.env.MAKEFUN_INPUT_DIR ?? '/input';
const OUTPUT_DIR = process.env.MAKEFUN_OUTPUT_DIR ?? '/output';

// cases.json is a JSON array of { id, input }; the answers keep the cases'
// order, one answer per case.
const cases = JSON.parse(readFileSync(join(INPUT_DIR, 'cases.json'), 'utf8')) as {
  id: string;
  input: unknown;
}[];

const answers: unknown[] = [];
for (const c of cases) answers.push(run(c.input));

mkdirSync(OUTPUT_DIR, { recursive: true });
writeFileSync(join(OUTPUT_DIR, 'answers.json'), JSON.stringify(answers));
