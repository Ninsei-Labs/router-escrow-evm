// Check that a fuzz campaign actually executed each named action in a harness.
//
// Fuzzer reports list a test as "passed" even when the action body was never reached. This tool reads the
// lcov line counts and requires at least one executed line inside every named function body. It is used by the
// manual deep-fuzz workflow after the multi-order Medusa run.
//
// Usage:
//   node tools/check-fuzz-coverage.mjs <lcov> <source> <action> [<action> ...]
//   node tools/check-fuzz-coverage.mjs --self-test

import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { fileURLToPath } from "node:url";

function selfTest() {
  const dir = mkdtempSync(join(tmpdir(), "fuzz-coverage-self-test-"));
  const source = [
    "contract Harness {",
    "    function oneLine(uint256 time) external {",
    "        _helper(time);",
    "    }",
    "    function sameLine(uint256 time) external { _helper(time); }",
    "    function wrapped(",
    "        uint256 time",
    "    ) external {",
    "        _helper(time);",
    "    }",
    "    function commented(uint256 time) external {",
    "        // a closing brace in a comment: } and an opening brace {",
    "        _helper(time);",
    "    }",
    "    function twoStatements(uint256 time) external {",
    "        uint256 local = time; // a brace in a string: \"}\" stays in the body",
    "        _helper(local);",
    "    }",
    "    /// function ghosted(uint256 time) external {",
    "    function ghosted(uint256 time) external {",
    "        _helper(time);",
    "    }",
    "    function _helper(uint256 time) private {",
    "        count = time;",
    "    }",
    "}",
  ].join("\n");
  const lines = source.split("\n");
  const lineOf = (needle, from = 0) => {
    const at = lines.findIndex((line, index) => index >= from && line.includes(needle));
    if (at < 0) throw new Error("self-test source lost line: " + needle);
    return at + 1;
  };
  const oneLine = lineOf("_helper(time);", lineOf("function oneLine"));
  const sameLine = lineOf("function sameLine");
  const wrapped = lineOf("_helper(time);", lineOf("function wrapped"));
  const commented = lineOf("_helper(time);", lineOf("function commented"));
  const twoStatements = lineOf("uint256 local = time;", lineOf("function twoStatements"));
  const ghosted = lineOf("_helper(time);", lineOf("function ghosted", lineOf("/// function ghosted")));
  const helper = lineOf("count = time;");
  const lcovWith = (sections) => sections.flatMap(([path, rows]) => [`SF:${path}`,
    ...rows.map(([line, count]) => `DA:${line},${count}`), "end_of_record"]).join("\n");
  const lcovOf = (rows) => lcovWith([["/tmp/Harness.sol", rows]]);
  const cases = [
    { name: "one-line body with an executed line passes", rows: [[oneLine, 1]], actions: ["oneLine"], fail: false },
    { name: "single-line function with an executed declaration line passes", rows: [[sameLine, 1]],
      actions: ["sameLine"], fail: false },
    { name: "multi-line declaration finds the body after the brace", rows: [[wrapped, 1]],
      actions: ["wrapped"], fail: false },
    { name: "braces in a comment do not hide the body", rows: [[commented, 1]], actions: ["commented"], fail: false },
    { name: "braces in a string do not hide the body", rows: [[twoStatements, 1]],
      actions: ["twoStatements"], fail: false },
    { name: "a function name in a comment is not the definition", rows: [[ghosted, 1]],
      actions: ["ghosted"], fail: false },
    { name: "a later section for the same basename keeps earlier counts",
      sections: [["/tmp/a/Harness.sol", [[oneLine, 1]]], ["/tmp/b/Harness.sol", [[oneLine, 0]]]],
      actions: ["oneLine"], fail: false },
    { name: "an action with no executed line fails and is named", rows: [[sameLine, 1], [helper, 1]],
      actions: ["oneLine"], fail: true, mentions: "oneLine" },
    { name: "a helper line does not make an uncovered action pass", rows: [[sameLine, 1], [helper, 1]],
      actions: ["oneLine", "sameLine"], fail: true, mentions: "oneLine" },
    { name: "a missing function fails and is named", rows: [[oneLine, 1]], actions: ["missingAction"],
      fail: true, mentions: "missingAction" },
  ];
  const problems = [];
  try {
    const file = join(dir, "Harness.sol");
    writeFileSync(file, source);
    for (const [index, item] of cases.entries()) {
      const lcov = join(dir, `case-${index}.lcov`);
      writeFileSync(lcov, item.sections ? lcovWith(item.sections) : lcovOf(item.rows));
      const result = spawnSync(process.execPath, [fileURLToPath(import.meta.url), lcov, file, ...item.actions], {
        encoding: "utf8",
      });
      const output = String(result.stdout || "") + String(result.stderr || "");
      const failed = result.status !== 0;
      if (failed !== item.fail || (item.mentions && !output.includes(item.mentions))) {
        problems.push(item.name + ": exit " + result.status + " output " + output.trim());
      } else {
        console.log("  ok    self-test: " + item.name);
      }
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
  if (problems.length) {
    for (const problem of problems) console.error("  FAIL  self-test: " + problem);
    console.error("FAILED: " + problems.length + " self-test case(s)");
    process.exit(1);
  }
  console.log("self-test: " + cases.length + " cases passed");
  process.exit(0);
}

if (process.argv.includes("--self-test")) selfTest();

const [lcovPath, sourcePath, ...actions] = process.argv.slice(2);
if (!lcovPath || !sourcePath || actions.length === 0) {
  throw new Error("usage: check-fuzz-coverage.mjs <lcov> <source> <action> [...]");
}

const source = readFileSync(sourcePath, "utf8").split(/\r?\n/);

function codeOnly(line, state) {
  let out = "";
  let quote = null;
  for (let i = 0; i < line.length; i += 1) {
    const char = line[i];
    const next = line[i + 1];
    if (state.block) {
      if (char === "*" && next === "/") { state.block = false; i += 1; out += "  "; }
      else out += " ";
    } else if (quote) {
      out += " ";
      if (char === "\\") { i += 1; out += " "; }
      else if (char === quote) quote = null;
    } else if (char === "/" && next === "/") {
      out += " ".repeat(line.length - i);
      break;
    } else if (char === "/" && next === "*") {
      state.block = true;
      i += 1;
      out += "  ";
    } else if (char === "\"" || char === "'") {
      quote = char;
      out += " ";
    } else {
      out += char;
    }
  }
  return out;
}

const ranges = new Map();
for (const action of actions) {
  // The action name comes from the caller, never from the fuzz report. Escape it before building the matcher so a
  // name containing regex metacharacters cannot turn into a pattern.
  const escaped = action.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const pattern = new RegExp(`^\\s*function\\s+${escaped}\\s*\\(`);
  const commentState = { block: false };
  const start = source.findIndex((line) => pattern.test(codeOnly(line, commentState)));
  if (start === -1) throw new Error(`no function ${action} in ${sourcePath}`);
  // Scan the function declaration through its closing brace, ignoring comments and string literals so a brace
  // in either cannot close the body early. A multi-line declaration starts its body after the opening brace; a
  // one-line body keeps its declaration line, where the compiler records coverage for it.
  let depth = 0;
  let open = null;
  let close = null;
  let codeAfterOpen = false;
  let blockComment = false;
  let finished = false;
  for (let i = start; i < source.length && !finished; i += 1) {
    const line = source[i];
    let quote = null;
    for (let j = 0; j < line.length; j += 1) {
      const char = line[j];
      const next = line[j + 1];
      if (blockComment) {
        if (char === "*" && next === "/") { blockComment = false; j += 1; }
        continue;
      }
      if (quote) {
        if (char === "\\") j += 1;
        else if (char === quote) quote = null;
        continue;
      }
      if (char === "/" && next === "/") break;
      if (char === "/" && next === "*") { blockComment = true; j += 1; continue; }
      if (char === "\"" || char === "'") { quote = char; continue; }
      if (char === "{") {
        depth += 1;
        if (depth === 1 && open === null) { open = i + 1; codeAfterOpen = false; }
      } else if (char === "}") {
        if (depth === 0) throw new Error(`unbalanced braces in ${action}`);
        depth -= 1;
        if (depth === 0 && open !== null) { close = i + 1; finished = true; break; }
      } else if (open === i + 1 && depth > 0 && !/\s/.test(char)) {
        codeAfterOpen = true;
      }
    }
  }
  if (open === null || close === null) throw new Error(`no body for ${action}`);
  const firstLine = open === close ? open : (codeAfterOpen ? open : open + 1);
  ranges.set(action, { start: firstLine, end: close });
}

const counts = new Map();
let current = null;
let foundSection = false;
for (const line of readFileSync(lcovPath, "utf8").split(/\r?\n/)) {
  if (line.startsWith("SF:")) {
    current = basename(line.slice(3).trim()) === basename(sourcePath) ? counts : null;
    if (current) foundSection = true;
  } else if (current && line.startsWith("DA:")) {
    const [number, count] = line.slice(3).split(",");
    const lineNumber = Number(number);
    current.set(lineNumber, Math.max(current.get(lineNumber) || 0, Number(count)));
  }
}
if (!foundSection) throw new Error(`${lcovPath} has no section for ${sourcePath}`);

let failed = 0;
for (const [action, range] of ranges) {
  let executed = 0;
  for (let line = range.start; line <= range.end; line++) {
    if ((counts.get(line) || 0) > 0) executed++;
  }
  if (executed === 0) {
    console.error(`FAIL ${action}: no executed line in ${range.start}-${range.end}`);
    failed++;
  } else {
    console.log(`ok   ${action}: ${executed} executed line(s)`);
  }
}
if (failed > 0) process.exit(1);
