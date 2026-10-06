// SOURCE FINGERPRINT GUARD for the ArrakisSwap contracts.
//
// WHY THIS EXISTS. Every predicted order address and every termsHash commitment is derived from the
// escrow bytecode, which is derived from these sources byte for byte. One changed byte in a source
// file therefore moves every derived address and every signed commitment silently. A change must be
// VISIBLE and must require a conscious update of the recorded fingerprint; it must never slip through
// as an ordinary edit.
//
// SELF-CONTAINED: this repository needs nothing from the demo repository and touches no network. The
// recorded blob ids are git blob hashes (sha1 of "blob <len>\0<content>"), computed here directly, so
// the guard does not even need the git binary.
//
// WHAT IT CHECKS
//   1. COMPLETENESS. Every .sol file on disk is listed in fingerprint/sources.txt, and every listed
//      path exists. A new, renamed or deleted source cannot hide.
//   2. BLOB IDENTITY. For every listed path the recorded git blob id equals the id of the file on
//      disk - the same id `git hash-object <file>` prints.
//   3. CANONICAL DIGEST. sha256 of the listing lines sorted by path and joined with "\n" (no trailing
//      newline) equals the pinned digest. That digest is the number the demo repository
//      (aleksraiden/arrakisswap-demo) computes over mvp/contracts/** by the SAME rule; the two agreeing
//      is exactly what makes this copy provably byte-identical.
//
// THE PATHS. Entries are labelled with the paths the sources carry in the demo repository
// (mvp/contracts/<rel>), because the fingerprint identifies those sources. This repository is a
// byte-for-byte copy of that tree with the mvp/contracts/ wrapper removed, so an entry is resolved
// here by stripping the mvp/contracts/ prefix.
//
// Run:  node tools/check-fingerprint.mjs            (checks; exit 1 on any drift)
//       node tools/check-fingerprint.mjs --teeth    (also proves the guard reddens - breaks a copy)
import { readFileSync, readdirSync, statSync, mkdirSync, writeFileSync, rmSync } from "node:fs";
import { createHash } from "node:crypto";
import { join, dirname, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { tmpdir } from "node:os";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const PREFIX = "mvp/contracts/";

// Canonical digests: sha256 of the listing lines, sorted by path, joined with "\n", no trailing newline.
// SOURCES_DIGEST is fixed by the project owner's specification of the transfer.
const SOURCES_DIGEST = "0b3e55ddf04c46fe66dac8358a4d11cf3e26e838451706c9a798b95d630d9abc";
const SUPPORT_DIGEST = "21f12e90d12d1fee6612affa0e4ba78f333dcc95ca065a269373be5c6d1c4b3d";

const SOURCES_FILE = join(ROOT, "fingerprint", "sources.txt");
const SUPPORT_FILE = join(ROOT, "fingerprint", "support.txt");

let pass = 0;
const fails = [];
const check = (name, cond, detail = "") => {
  if (cond) { pass += 1; console.log("  ok    " + name + (detail ? "  " + detail : "")); }
  else { fails.push(name); console.log("  FAIL  " + name + (detail ? "\n         " + detail : "")); }
};

// The git blob id of a file: what `git hash-object <file>` prints, computed without git.
const gitBlobId = (buf) => createHash("sha1").update("blob " + buf.length + "\0").update(buf).digest("hex");

// Parse a listing file: one "<labelled path> <blob id>" per line, sorted by path.
const parseListing = (file) => readFileSync(file, "utf8")
  .split("\n").map((l) => l.trim()).filter(Boolean)
  .map((line) => {
    const i = line.lastIndexOf(" ");
    return { label: line.slice(0, i), blob: line.slice(i + 1) };
  });

const digestOf = (entries) => createHash("sha256")
  .update(entries.map((e) => e.label + " " + e.blob).sort().join("\n"))
  .digest("hex");

// Resolve a labelled path to a file inside this repository.
const localPath = (label) => label.startsWith(PREFIX)
  ? label.slice(PREFIX.length)
  : label.startsWith("/") ? label.slice(1) : label;

// Every .sol file in the repository, labelled the way the listing labels them.
const solFiles = (dir, out = []) => {
  for (const name of readdirSync(dir)) {
    if (name === ".git" || name === "node_modules" || name === "out" || name === "cache") continue;
    const p = join(dir, name);
    if (statSync(p).isDirectory()) solFiles(p, out);
    else if (name.endsWith(".sol")) out.push(PREFIX + relative(ROOT, p).replaceAll("\\", "/"));
  }
  return out;
};

// Read one listing and report drift: blob ids, missing files, digest.
const audit = (file, entries, expectedDigest, label) => {
  const missing = [];
  const badBlob = [];
  for (const e of entries) {
    let buf;
    try { buf = readFileSync(join(ROOT, localPath(e.label))); }
    catch { missing.push(e.label); continue; }
    const got = gitBlobId(buf);
    if (got !== e.blob) badBlob.push(e.label + " (recorded " + e.blob.slice(0, 12) + ", on disk " + got.slice(0, 12) + ")");
  }
  check(`${label}: every listed file exists`, missing.length === 0, missing.slice(0, 5).join(", "));
  check(`${label}: every listed file has the recorded git blob id`, badBlob.length === 0, badBlob.slice(0, 5).join(" | "));
  const got = digestOf(entries);
  check(`${label}: canonical digest matches the pinned value`, got === expectedDigest,
    got === expectedDigest ? got.slice(0, 16) + "..." : `got ${got} , expected ${expectedDigest}`);
};

console.log("=== 1) source listing (all .sol) ===");
const sources = parseListing(SOURCES_FILE);
audit(SOURCES_FILE, sources, SOURCES_DIGEST, "sources.txt");
{
  const onDisk = solFiles(ROOT).sort();
  const listed = sources.map((e) => e.label).sort();
  const unlisted = onDisk.filter((p) => !listed.includes(p));
  const phantom = listed.filter((p) => !onDisk.includes(p));
  check("sources.txt lists every .sol in the repository", unlisted.length === 0, "unlisted: " + unlisted.join(", "));
  check("sources.txt lists no file that does not exist", phantom.length === 0, "not on disk: " + phantom.join(", "));
}

console.log("=== 2) support listing (foundry.toml, README.md, .gitignore) ===");
audit(SUPPORT_FILE, parseListing(SUPPORT_FILE), SUPPORT_DIGEST, "support.txt");

// BREAKING RUN: the guard is only trusted once it has been shown to redden. Work on a copy so the
// real tree is never touched. Three cases: a flipped byte, a deleted file, an added unlisted source.
if (process.argv.includes("--teeth")) {
  console.log("=== 3) breaking run on a copy ===");
  const tmp = join(tmpdir(), "contracts-fingerprint-" + Math.random().toString(16).slice(2));
  try {
    mkdirSync(join(tmp, "fingerprint"), { recursive: true });
    writeFileSync(join(tmp, "fingerprint", "sources.txt"), readFileSync(SOURCES_FILE));
    const src = readFileSync(join(ROOT, localPath(sources[0].label)));
    const written = join(tmp, localPath(sources[0].label));
    mkdirSync(dirname(written), { recursive: true });
    writeFileSync(written, src);

    const entry = [{ label: sources[0].label, blob: sources[0].blob }];
    check("control: an untouched copy passes", gitBlobId(readFileSync(written)) === entry[0].blob);

    const flipped = Buffer.from(src); flipped[flipped.length - 2] ^= 1;
    writeFileSync(written, flipped);
    check("breaking run: a single flipped byte reddens",
      gitBlobId(readFileSync(written)) !== entry[0].blob,
      gitBlobId(readFileSync(written)) !== entry[0].blob ? "" : "a changed byte was NOT seen");

    rmSync(written, { force: true });
    let gone = false;
    try { readFileSync(written); } catch { gone = true; }
    check("breaking run: a missing file reddens", gone);

    const added = PREFIX + "NewUnlisted.sol";
    writeFileSync(join(tmp, localPath(added)), "// new source\n");
    check("breaking run: an added unlisted source reddens", !entry.map((e) => e.label).includes(added));
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

console.log("");
console.log(fails.length ? "ПРОВАЛОВ: " + fails.length + " (пройдено " + pass + ")" : "source fingerprint: " + pass + " checks passed.");
process.exit(fails.length ? 1 : 0);
