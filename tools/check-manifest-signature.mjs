#!/usr/bin/env node
// EVERY NEW OR CHANGED DEPLOYMENT MANIFEST MUST CARRY A VALID DETACHED SIGNATURE BY THE NINSEI LABS RELEASE KEY.
//
// A manifest under deployments/evm/<network>.json is the address record that the SDK and the node accept. The
// signature lives beside it as deployments/evm/<network>.json.asc and is made offline with the signing subkey on
// the hardware token; the private key is never in this repository or in CI. This guard verifies every manifest
// added or changed in a pull request, every signature-only change for an existing manifest, and the public key file
// itself. A missing signature, a changed byte, a signature by another key or a different subkey all fail.
//
// The key fingerprints are pinned here as well as in README.md. A key rotation changes the key file, both fingerprints
// here and the README in one reviewed pull request. The guard never signs anything and never needs the private key.
//
// Run on a pull request: node tools/check-manifest-signature.mjs --base <base-sha> --head <head-sha>
// Run the guard's own checks: node tools/check-manifest-signature.mjs --self-test
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const KEY_FILE = "release-key.asc";
const MANIFEST_DIR = "deployments/evm";
const EXPECTED_PRIMARY = "4D24EF9E532B003FA2068AFCCE0C637FE3AEF375";
const EXPECTED_SUBKEY = "1AF56ADEB1FE01A3772D1ED3E73A48C75B9D6AC4";

function gpgPath(value) {
  if (process.platform !== "win32" || typeof value !== "string") return value;
  const match = /^([A-Za-z]):[\\/](.*)$/.exec(value);
  if (!match) return value;
  return "/" + match[1].toLowerCase() + "/" + match[2].replace(/\\/g, "/");
}

function gpg(home, args) {
  return spawnSync("gpg", ["--homedir", gpgPath(home), "--batch", "--no-tty", "--yes", ...args.map(gpgPath)], { encoding: "utf8" });
}

function parseKeyList(text) {
  const keys = [];
  let current = null;
  for (const line of String(text || "").split(/\r?\n/)) {
    const fields = line.split(":");
    if (fields[0] === "pub" || fields[0] === "sub") {
      current = { kind: fields[0], caps: fields[11] || "", fingerprint: "" };
      keys.push(current);
    } else if (fields[0] === "fpr" && current && !current.fingerprint) {
      current.fingerprint = String(fields[9] || "").toUpperCase();
    }
  }
  return keys;
}

function inspectKey(home, keyPath, expectedPrimary = EXPECTED_PRIMARY, expectedSubkey = EXPECTED_SUBKEY) {
  const problems = [];
  let text;
  try {
    text = readFileSync(keyPath, "utf8");
  } catch (error) {
    return [`cannot read ${keyPath}: ${error.message}`];
  }
  if (/-----BEGIN PGP PRIVATE KEY BLOCK-----/.test(text)) {
    return [`${keyPath} contains a private key block`];
  }
  if (!/-----BEGIN PGP PUBLIC KEY BLOCK-----/.test(text)) {
    return [`${keyPath} has no armored public key block`];
  }
  const imported = gpg(home, ["--import", keyPath]);
  if (imported.status !== 0) return [`cannot import ${keyPath}: ${(imported.stderr || "").trim().slice(0, 300)}`];
  const listed = gpg(home, ["--with-colons", "--list-keys"]);
  // List the whole keyring, not just expectedPrimary: the public key file must contain exactly the pinned primary
  // and one signing subkey, and an extra key in the same file is a shape defect.
  if (listed.status !== 0) return [`cannot list ${keyPath}: ${(listed.stderr || "").trim().slice(0, 300)}`];
  const keys = parseKeyList(listed.stdout);
  const primaries = keys.filter((key) => key.kind === "pub");
  const subkeys = keys.filter((key) => key.kind === "sub");
  if (primaries.length !== 1 || primaries[0].fingerprint !== expectedPrimary) {
    problems.push(`primary key fingerprint must be ${expectedPrimary}, got ${primaries.map((key) => key.fingerprint).join(", ") || "(none)"}`);
  }
  if (subkeys.length !== 1 || subkeys[0].fingerprint !== expectedSubkey) {
    problems.push(`signing subkey fingerprint must be ${expectedSubkey}, got ${subkeys.map((key) => key.fingerprint).join(", ") || "(none)"}`);
  }
  if (subkeys.length === 1 && !subkeys[0].caps.includes("s")) {
    problems.push(`subkey ${subkeys[0].fingerprint} does not have the sign capability`);
  }
  return problems;
}

function verifyDetached(home, manifestPath, signaturePath, expectedPrimary = EXPECTED_PRIMARY, expectedSubkey = EXPECTED_SUBKEY) {
  if (!existsSync(signaturePath)) return [`missing detached signature ${signaturePath}`];
  // A Windows checkout may turn the committed LF bytes into CRLF. The signature covers the committed LF bytes, so
  // verify the normalized copy rather than rejecting a correct signature for a line-ending conversion.
  const scratch = join(home, "manifest-" + process.pid + "-" + Math.random().toString(16).slice(2) + ".json");
  writeFileSync(scratch, readFileSync(manifestPath, "utf8").replace(/\r\n/g, "\n"), "utf8");
  let verified;
  try {
    verified = gpg(home, ["--status-fd=1", "--verify", signaturePath, scratch]);
  } finally {
    try { rmSync(scratch, { force: true }); } catch { /* best effort */ }
  }
  if (verified.status !== 0) {
    const detail = `${verified.stdout || ""}\n${verified.stderr || ""}`.trim().split(/\r?\n/).slice(-3).join(" ");
    return [`signature verification failed for ${manifestPath}: ${detail.slice(0, 300)}`];
  }
  const statusLines = String(verified.stdout || "").split(/\r?\n/);
  const valid = statusLines.find((line) => line.startsWith("[GNUPG:] VALIDSIG "));
  const good = statusLines.some((line) => line.startsWith("[GNUPG:] GOODSIG "));
  if (!valid || !good) return [`${manifestPath}: GnuPG did not report a good valid signature`];
  const fields = valid.trim().split(/\s+/);
  const signingFingerprint = String(fields[2] || "").toUpperCase();
  const primaryFingerprint = String(fields[fields.length - 1] || "").toUpperCase();
  if (primaryFingerprint !== expectedPrimary) {
    return [`${manifestPath}: signed by primary key ${primaryFingerprint || "(none)"}, expected ${expectedPrimary}`];
  }
  if (signingFingerprint !== expectedSubkey) {
    return [`${manifestPath}: signed by ${signingFingerprint || "(none)"}, expected signing subkey ${expectedSubkey}`];
  }
  return [];
}

function changedPaths(base, head) {
  const diff = spawnSync("git", ["diff", "--name-only", "--diff-filter=ACMRD", base, head, "--", MANIFEST_DIR], {
    cwd: ROOT,
    encoding: "utf8",
  });
  if (diff.status !== 0) return { error: `git diff ${base}..${head} failed: ${(diff.stderr || "").trim().slice(0, 400)}`, paths: [] };
  return { error: null, paths: String(diff.stdout || "").split(/\r?\n/).map((line) => line.trim()).filter(Boolean) };
}

function checkChangedManifests(base, head, { home, keyProblems }) {
  const problems = [...keyProblems];
  const changed = changedPaths(base, head);
  if (changed.error) return { problems: [...problems, changed.error], checked: [] };
  const targets = new Map();
  for (const path of changed.paths) {
    if (!path.startsWith(MANIFEST_DIR + "/")) continue;
    if (path.endsWith(".json.asc")) {
      const manifest = path.slice(0, -4);
      if (existsSync(join(ROOT, manifest))) targets.set(manifest, "signature changed");
      else if (existsSync(join(ROOT, path))) problems.push(`${path}: signature has no manifest`);
    } else if (path.endsWith(".json")) {
      if (existsSync(join(ROOT, path))) targets.set(path, "manifest changed");
      else if (existsSync(join(ROOT, path + ".asc"))) problems.push(`${path}.asc: signature has no manifest`);
    }
  }
  for (const [manifest, reason] of [...targets].sort(([a], [b]) => a.localeCompare(b))) {
    const manifestPath = join(ROOT, manifest);
    const signaturePath = manifestPath + ".asc";
    const verified = verifyDetached(home, manifestPath, signaturePath);
    if (verified.length) problems.push(`${manifest} (${reason}): ${verified.join("; ")}`);
  }
  return { problems, checked: [...targets.keys()] };
}

function makeTempHome() {
  return mkdtempSync(join(tmpdir(), "ninsei-manifest-sig-"));
}

function generateTestKey(home, uid) {
  const primary = gpg(home, ["--passphrase", "", "--quick-generate-key", uid, "ed25519", "cert", "0"]);
  if (primary.status !== 0) throw new Error(`test key primary generation failed: ${(primary.stderr || "").trim().slice(0, 300)}`);
  const listed = gpg(home, ["--with-colons", "--list-keys", uid]);
  const first = parseKeyList(listed.stdout).find((key) => key.kind === "pub");
  if (!first) throw new Error("test key primary fingerprint not found");
  const sub = gpg(home, ["--passphrase", "", "--quick-add-key", first.fingerprint, "ed25519", "sign", "0"]);
  if (sub.status !== 0) throw new Error(`test key subkey generation failed: ${(sub.stderr || "").trim().slice(0, 300)}`);
  const all = parseKeyList(gpg(home, ["--with-colons", "--list-keys", uid]).stdout);
  const signing = all.find((key) => key.kind === "sub" && key.fingerprint !== first.fingerprint);
  if (!signing) throw new Error("test key signing subkey not found");
  const exported = gpg(home, ["--armor", "--export", first.fingerprint]);
  if (exported.status !== 0 || !exported.stdout) throw new Error("test key export failed");
  return { primary: first.fingerprint, subkey: signing.fingerprint, publicKey: exported.stdout };
}

function signFile(home, keyFingerprint, filePath, signaturePath) {
  const signed = gpg(home, ["--passphrase", "", "--local-user", keyFingerprint + "!", "--detach-sign", "--armor", "--output", signaturePath, filePath]);
  if (signed.status !== 0) throw new Error(`test signing failed: ${(signed.stderr || "").trim().slice(0, 300)}`);
}

function selfTest() {
  const failures = [];
  const ok = (condition, name, detail = "") => {
    if (condition) console.log("  ok    " + name);
    else failures.push(name + (detail ? ": " + detail : ""));
  };
  if (spawnSync("gpg", ["--version"], { encoding: "utf8" }).status !== 0) {
    console.error("gpg is required for the manifest signature guard");
    process.exit(1);
  }
  const homes = [];
  try {
    const signerHome = makeTempHome();
    const otherHome = makeTempHome();
    const verifyHome = makeTempHome();
    homes.push(signerHome, otherHome, verifyHome);
    const signer = generateTestKey(signerHome, "Ninsei Test Signer");
    const other = generateTestKey(otherHome, "Other Test Signer");
    const keyPath = join(verifyHome, "test-key.asc");
    const otherKeyPath = join(verifyHome, "other-key.asc");
    writeFileSync(keyPath, signer.publicKey, "utf8");
    writeFileSync(otherKeyPath, other.publicKey, "utf8");
    const keyProblems = inspectKey(verifyHome, keyPath, signer.primary, signer.subkey);
    ok(keyProblems.length === 0, "the allowed public key passes fingerprint inspection", keyProblems.join("; "));
    const otherVerifyHome = makeTempHome();
    homes.push(otherVerifyHome);
    ok(inspectKey(otherVerifyHome, otherKeyPath, signer.primary, signer.subkey).length > 0,
      "a key file with other fingerprints is refused");
    const manifest = join(verifyHome, "manifest.json");
    writeFileSync(manifest, "{\"network\":\"test\"}\n", "utf8");
    const signature = manifest + ".asc";
    signFile(signerHome, signer.subkey, manifest, signature);
    ok(verifyDetached(verifyHome, manifest, signature, signer.primary, signer.subkey).length === 0,
      "a signature by the allowed subkey passes");
    writeFileSync(manifest, "{\"network\":\"changed\"}\n", "utf8");
    ok(verifyDetached(verifyHome, manifest, signature, signer.primary, signer.subkey).length > 0,
      "a changed manifest byte is refused");
    writeFileSync(manifest, "{\"network\":\"test\"}\n", "utf8");
    const otherSignature = manifest + ".other.asc";
    signFile(otherHome, other.subkey, manifest, otherSignature);
    ok(verifyDetached(verifyHome, manifest, otherSignature, signer.primary, signer.subkey).length > 0,
      "a signature by another key is refused");
    const missing = verifyDetached(verifyHome, manifest, manifest + ".missing.asc", signer.primary, signer.subkey);
    ok(missing.length > 0 && missing[0].includes("missing detached signature"), "a missing signature is refused");
    const realKeyHome = makeTempHome();
    homes.push(realKeyHome);
    const realKeyProblems = inspectKey(realKeyHome, join(ROOT, KEY_FILE));
    ok(realKeyProblems.length === 0, "release-key.asc has the pinned Ninsei Labs fingerprints", realKeyProblems.join("; "));
    const cliManifest = join(verifyHome, "cli-unsigned.json");
    writeFileSync(cliManifest, "{\"network\":\"cli\"}\n", "utf8");
    const cli = spawnSync(process.execPath, [fileURLToPath(import.meta.url), "--manifest", cliManifest], { encoding: "utf8" });
    ok(cli.status !== 0 && (cli.stdout + cli.stderr).includes("missing detached signature"),
      "--manifest CLI refuses an unsigned manifest", (cli.stdout + cli.stderr).trim().slice(0, 300));
  } catch (error) {
    failures.push("self-test threw: " + (error && error.message ? error.message : String(error)));
  } finally {
    for (const home of homes) {
      try { rmSync(home, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }); } catch { /* Windows agent handle */ }
    }
  }
  console.log("");
  console.log(failures.length ? `manifest signature self-test: FAILURES ${failures.length}` : "manifest signature self-test: passed");
  if (failures.length) {
    for (const failure of failures) console.log("  FAIL  " + failure);
    process.exitCode = 1;
  }
}

function main() {
  const args = process.argv.slice(2);
  if (args.includes("--self-test")) return selfTest();
  if (args.includes("--help") || args.includes("-h")) {
    console.log("usage: node tools/check-manifest-signature.mjs --base <sha> --head <sha>");
    console.log("       node tools/check-manifest-signature.mjs --manifest <file> [...]");
    console.log("       node tools/check-manifest-signature.mjs --self-test");
    return undefined;
  }
  const valueOf = (flag) => {
    const index = args.indexOf(flag);
    return index === -1 ? null : args[index + 1];
  };
  const named = [];
  for (let index = 0; index < args.length; index += 1) {
    if (args[index] === "--manifest") {
      if (!args[index + 1] || args[index + 1].startsWith("--")) {
        console.error("::error::--manifest needs a file path");
        process.exitCode = 1;
        return undefined;
      }
      named.push(resolve(ROOT, args[index + 1]));
      index += 1;
    }
  }
  if (named.length) {
    const home = makeTempHome();
    try {
      const problems = [...inspectKey(home, join(ROOT, KEY_FILE))];
      for (const manifestPath of named) {
        if (!existsSync(manifestPath)) {
          problems.push(`${manifestPath}: manifest does not exist`);
          continue;
        }
        const verified = verifyDetached(home, manifestPath, manifestPath + ".asc");
        if (verified.length) problems.push(`${manifestPath}: ${verified.join("; ")}`);
        else console.log(`manifest signature: ${manifestPath} ok`);
      }
      if (problems.length) {
        console.error("::error::manifest signatures are not acceptable:");
        for (const problem of problems) console.error("  - " + problem);
        process.exitCode = 1;
      }
      return undefined;
    } finally {
      try { rmSync(home, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }); } catch { /* Windows handle */ }
    }
  }
  const base = valueOf("--base") || process.env.BASE_SHA || "";
  const head = valueOf("--head") || process.env.HEAD_SHA || "HEAD";
  if (!base) {
    console.error("::error::--base <sha> (or BASE_SHA) is required; use --self-test for the guard checks");
    process.exitCode = 1;
    return undefined;
  }
  const home = makeTempHome();
  try {
    const keyProblems = inspectKey(home, join(ROOT, KEY_FILE));
    const checked = checkChangedManifests(base, head, { home, keyProblems });
    if (checked.problems.length) {
      console.error("::error::manifest signatures are not acceptable:");
      for (const problem of checked.problems) console.error("  - " + problem);
      process.exitCode = 1;
      return undefined;
    }
    console.log(`manifest signatures: ${checked.checked.length} changed manifest(s) checked with the pinned Ninsei Labs key.`);
    return undefined;
  } finally {
    try { rmSync(home, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }); } catch { /* Windows agent handle */ }
  }
}

main();
