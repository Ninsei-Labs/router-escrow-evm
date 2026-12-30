// SOURCE FINGERPRINT GUARD for the NinseiSwap contracts.
//
// WHY THIS EXISTS. Every predicted order address and every termsHash commitment is derived from the
// escrow bytecode, which is derived from these sources byte for byte. One changed byte in a source
// file therefore moves every derived address and every signed commitment silently. A change must be
// VISIBLE and must require a conscious update of the recorded fingerprint; it must never slip through
// as an ordinary edit.
//
// SELF-CONTAINED: this repository needs nothing from the mirror and touches no network. The
// recorded blob ids are git blob hashes (sha1 of "blob <len>\0<content>"), computed here directly, so
// the guard does not even need the git binary.
//
// WHAT IT CHECKS
//   1. COMPLETENESS. Every .sol file on disk is listed in fingerprint/sources.txt, and every listed
//      path exists. A new, renamed or deleted source cannot hide.
//   2. BLOB IDENTITY. For every listed path the recorded git blob id equals the id of the file on
//      disk - the same id `git hash-object <file>` prints.
//   3. CANONICAL DIGEST. sha256 of the listing lines sorted by path and joined with "\n" (no trailing
//      newline) equals the pinned digest. That digest is the number the mirror computes over the same
//      sources by the SAME rule; the two agreeing is exactly what makes this copy provably
//      byte-identical.
//
// THE PATHS. Entries are labelled with the paths the sources carry THERE (mvp/contracts/<rel>),
// because the fingerprint identifies those sources. This repository is a
// byte-for-byte copy of that tree with the mvp/contracts/ wrapper removed, so an entry is resolved
// here by stripping the mvp/contracts/ prefix.
//
// Run:  node tools/check-fingerprint.mjs            (checks; exit 1 on any drift)
//       node tools/check-fingerprint.mjs --teeth    (also proves the guard reddens - breaks a copy)
import { cpSync, mkdtempSync, readFileSync, readdirSync, statSync, rmSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { join, dirname, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { tmpdir } from "node:os";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const PREFIX = "mvp/contracts/";

// Canonical digests: sha256 of the listing lines, sorted by path, joined with "\n", no trailing newline.
// SOURCES_DIGEST pins THIS tree: it moves with sources.txt whenever a source changes, and the change is stated here.
const SOURCES_DIGEST = "229fa10e7b3ea7bd38b080b9a620f0d05a96f9570fc7fcdd9fd3ff7c5008b042";
const SUPPORT_DIGEST = "7f08058d088f5a3ff4d936617ebf2a9ace8024ce259e7b2634c0872f95b4acea";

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

// Every .sol file under a repository root, labelled the way the listing labels them.
const solFiles = (root, dir = root, out = []) => {
  for (const name of readdirSync(dir)) {
    if (name === ".git" || name === "node_modules" || name === "out" || name === "cache") continue;
    const p = join(dir, name);
    if (statSync(p).isDirectory()) solFiles(root, p, out);
    else if (name.endsWith(".sol")) out.push(PREFIX + relative(root, p).replaceAll("\\", "/"));
  }
  return out;
};

// Inspect one listing against a repository root: blob ids, missing files, digest.
const inspectListing = (root, entries, expectedDigest) => {
  const missing = [];
  const badBlob = [];
  for (const e of entries) {
    let buf;
    try { buf = readFileSync(join(root, localPath(e.label))); }
    catch { missing.push(e.label); continue; }
    const got = gitBlobId(buf);
    if (got !== e.blob) badBlob.push(e.label + " (recorded " + e.blob.slice(0, 12) + ", on disk " + got.slice(0, 12) + ")");
  }
  const digest = digestOf(entries);
  return { missing, badBlob, digest, digestOk: digest === expectedDigest };
};

const inspectCompleteness = (root, entries) => {
  const onDisk = solFiles(root).sort();
  const listed = entries.map((e) => e.label).sort();
  return {
    unlisted: onDisk.filter((p) => !listed.includes(p)),
    phantom: listed.filter((p) => !onDisk.includes(p)),
  };
};

const reportListing = (label, result, expectedDigest) => {
  check(`${label}: every listed file exists`, result.missing.length === 0, result.missing.slice(0, 5).join(", "));
  check(`${label}: every listed file has the recorded git blob id`, result.badBlob.length === 0,
    result.badBlob.slice(0, 5).join(" | "));
  check(`${label}: canonical digest matches the pinned value`, result.digestOk,
    result.digestOk ? result.digest.slice(0, 16) + "..." : `got ${result.digest} , expected ${expectedDigest}`);
};

console.log("=== 1) source listing (all .sol) ===");
const sources = parseListing(SOURCES_FILE);
reportListing("sources.txt", inspectListing(ROOT, sources, SOURCES_DIGEST), SOURCES_DIGEST);
{
  const { unlisted, phantom } = inspectCompleteness(ROOT, sources);
  check("sources.txt lists every .sol in the repository", unlisted.length === 0, "unlisted: " + unlisted.join(", "));
  check("sources.txt lists no file that does not exist", phantom.length === 0, "not on disk: " + phantom.join(", "));
}

console.log("=== 2) support listing (foundry.toml, README.md, .gitignore) ===");
const support = parseListing(SUPPORT_FILE);
reportListing("support.txt", inspectListing(ROOT, support, SUPPORT_DIGEST), SUPPORT_DIGEST);

// BREAKING RUN: the guard is only trusted once it has been shown to redden. Work on a copy so the
// real tree is never touched. Three cases: a flipped byte, a deleted file, an added unlisted source.
if (process.argv.includes("--teeth")) {
  console.log("=== 3) breaking run on a copy ===");
  const tmpBase = mkdtempSync(join(tmpdir(), "contracts-fingerprint-"));
  const tmp = join(tmpBase, "tree");
  try {
    cpSync(ROOT, tmp, {
      recursive: true,
      filter: (src) => {
        const rel = relative(ROOT, src);
        if (!rel) return true;
        return ![".git", "out", "cache", "node_modules"].includes(rel.split(sep)[0]);
      },
    });

    const clean = inspectListing(tmp, sources, SOURCES_DIGEST);
    const cleanComplete = inspectCompleteness(tmp, sources);
    check("control: an untouched copy passes",
      clean.missing.length === 0 && clean.badBlob.length === 0 && clean.digestOk
        && cleanComplete.unlisted.length === 0 && cleanComplete.phantom.length === 0);

    const firstLabel = sources[0].label;
    const written = join(tmp, localPath(firstLabel));
    const src = readFileSync(written);
    const flipped = Buffer.from(src);
    flipped[flipped.length - 2] ^= 1;
    writeFileSync(written, flipped);
    const afterFlip = inspectListing(tmp, sources, SOURCES_DIGEST);
    check("breaking run: a single flipped byte reddens",
      afterFlip.badBlob.some((entry) => entry.startsWith(firstLabel + " ")),
      afterFlip.badBlob.length ? "" : "a changed byte was NOT seen");

    writeFileSync(written, src);
    rmSync(written, { force: true });
    const afterDelete = inspectListing(tmp, sources, SOURCES_DIGEST);
    check("breaking run: a missing file reddens", afterDelete.missing.includes(firstLabel),
      afterDelete.missing.length ? "" : "a deleted file was NOT seen");

    writeFileSync(written, src);
    const added = PREFIX + "NewUnlisted.sol";
    writeFileSync(join(tmp, localPath(added)), "// new source\n");
    const afterAdd = inspectCompleteness(tmp, sources);
    check("breaking run: an added unlisted source reddens", afterAdd.unlisted.includes(added),
      afterAdd.unlisted.includes(added) ? "" : "an added source was NOT seen");
  } finally {
    rmSync(tmpBase, { recursive: true, force: true });
  }
}

console.log("");
console.log(fails.length ? "FAILED: " + fails.length + " (passed " + pass + ")" : "source fingerprint: " + pass + " checks passed.");
process.exit(fails.length ? 1 : 0);
