#!/usr/bin/env node
// Copy reviewed contract-release manifests into the SDK and open/update the pin PR there.
//
// One tag identifies the release across networks: by default every deployments/evm/*.json whose release.tag equals
// the tag is copied into one SDK branch and one draft PR. A re-run with the same tag updates that branch and its open
// PR with the latest manifest instead of exiting at "already open". NETWORK or NETWORKS restricts the selection.
//
// Works on Linux and Windows: Node + git only (no bash, mktemp, sed or gh). The SDK remains the consumer source:
// the script copies the manifests, runs the SDK's own `tools/gen-deployment-pins.mjs --write`, and commits the
// manifests plus the generated pins. It never edits the generated file by hand.
//
// Required: SDK_TOKEN, TAG. Optional: NETWORK, NETWORKS (comma-separated), SDK_REPOSITORY,
// SDK_BASE_BRANCH. A token needs Contents: write and Pull requests: write on the SDK repository.
// Use --dry-run to print the selected manifests and branch without touching the network.
// Use --network <slug> (repeatable or comma-separated) for an explicit selection.

import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const args = process.argv.slice(2);
const opts = { networks: [] };
const flags = new Set();

function fail(message) {
  console.error(`::error::${message}`);
  process.exit(1);
}

for (let i = 0; i < args.length; i += 1) {
  const arg = args[i];
  if (!arg.startsWith("--")) fail(`unexpected argument: ${arg}`);
  const key = arg.slice(2);
  if (key === "help" || key === "dry-run") {
    flags.add(key);
    continue;
  }
  const next = args[i + 1];
  if (next === undefined || next.startsWith("--")) fail(`--${key} needs a value`);
  if (key === "network") opts.networks.push(...next.split(",").map((item) => item.trim()).filter(Boolean));
  else opts[key] = next;
  i += 1;
}
if (flags.has("help")) {
  console.log(
    "usage: node tools/sync-sdk-pins.mjs --tag <tag> [--network <slug>[,<slug>...]] [--dry-run]\n"
    + "env: SDK_TOKEN, TAG, NETWORK/NETWORKS, SDK_REPOSITORY (default Ninsei-Labs/sdk), SDK_BASE_BRANCH (default main)",
  );
  process.exit(0);
}

const tag = opts.tag || process.env.TAG || "";
if (!tag.trim()) fail("TAG is required (or --tag)");
const sdkRepository = opts["sdk-repo"] || process.env.SDK_REPOSITORY || "Ninsei-Labs/sdk";
if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(sdkRepository)) fail(`invalid SDK repository: ${sdkRepository}`);
const baseBranch = opts["base-branch"] || process.env.SDK_BASE_BRANCH || "main";
const branch = `develop/deploy-${tag.replace(/[^A-Za-z0-9._-]/g, "-")}`;

function manifestNetworks() {
  const dir = join(ROOT, "deployments", "evm");
  if (!existsSync(dir)) return [];
  return readdirSync(dir).filter((name) => name.endsWith(".json")).map((name) => name.slice(0, -5)).sort();
}

let requested = [...opts.networks];
if (!requested.length && process.env.NETWORKS) {
  requested = process.env.NETWORKS.split(",").map((item) => item.trim()).filter(Boolean);
}
if (!requested.length && process.env.NETWORK) requested = [process.env.NETWORK];

const candidates = requested.length ? [...new Set(requested)] : manifestNetworks();
const selected = [];
for (const network of candidates) {
  const manifestPath = join(ROOT, "deployments", "evm", `${network}.json`);
  if (!existsSync(manifestPath)) fail(`no manifest at deployments/evm/${network}.json`);
  let manifest;
  try {
    manifest = JSON.parse(readFileSync(manifestPath, "utf8"));
  } catch (error) {
    fail(`cannot parse ${manifestPath}: ${error.message}`);
  }
  const signaturePath = manifestPath + ".asc";
  if (manifest.network !== network) {
    fail(`${manifestPath} names network ${JSON.stringify(manifest.network)}, not ${network}`);
  }
  const manifestTag = manifest.release && manifest.release.tag;
  if (manifestTag !== tag) {
    if (requested.length) fail(`${manifestPath} has release.tag ${JSON.stringify(manifestTag)}, not ${JSON.stringify(tag)}`);
    continue;
  }
  if (!existsSync(signaturePath)) {
    fail(`no detached signature at deployments/evm/${network}.json.asc; sign the manifest with the release key before syncing`);
  }
  selected.push({ network, manifestPath, signaturePath, manifest });
}
if (!selected.length) {
  fail(`no manifest in deployments/evm matches release.tag ${JSON.stringify(tag)}; pass --network to select explicitly`);
}
selected.sort((a, b) => a.network.localeCompare(b.network));

console.log(`tag: ${tag}`);
console.log(`sdk: ${sdkRepository} (branch ${branch}, base ${baseBranch})`);
for (const item of selected) console.log(`manifest: deployments/evm/${item.network}.json (signed: deployments/evm/${item.network}.json.asc)`);
for (const item of selected) {
  const verified = spawnSync(process.execPath, [
    join(ROOT, "tools", "check-manifest-signature.mjs"), "--manifest", item.manifestPath,
  ], { cwd: ROOT, encoding: "utf8" });
  if (verified.status !== 0) fail(`manifest signature is not acceptable for ${item.network}: ${(verified.stdout + verified.stderr).trim().slice(-1500)}`);
}
if (flags.has("dry-run")) {
  console.log("dry run: no SDK clone, commit, push or PR was made");
  process.exit(0);
}

const token = process.env.SDK_TOKEN || "";
if (!token) fail("SDK_TOKEN is required for the cross-repository pin PR");

const apiHeaders = {
  Authorization: `Bearer ${token}`,
  Accept: "application/vnd.github+json",
  "Content-Type": "application/json",
  "User-Agent": "ninsei-deploy-pins",
};
async function api(pathname, init = {}) {
  const response = await fetch(`https://api.github.com${pathname}`, { ...init, headers: { ...apiHeaders, ...(init.headers || {}) } });
  const text = await response.text();
  let body = null;
  try { body = text ? JSON.parse(text) : null; } catch { body = text; }
  return { status: response.status, body };
}

async function preflightToken() {
  const repo = await api(`/repos/${sdkRepository}`);
  if (repo.status === 404) {
    fail(`token cannot see ${sdkRepository} (404: check the repository owner and the token's selected repositories)`);
  }
  if (repo.status >= 400) fail(`cannot read ${sdkRepository}: HTTP ${repo.status} ${JSON.stringify(repo.body).slice(0, 300)}`);
  if (!repo.body || !repo.body.permissions || !repo.body.permissions.push) {
    fail(`token has no push permission on ${sdkRepository}`);
  }
  return repo.body;
}

function git(args, cwd, extraEnv = {}) {
  const auth = Buffer.from(`x-access-token:${token}`).toString("base64");
  const env = {
    ...process.env,
    GIT_TERMINAL_PROMPT: "0",
    GCM_INTERACTIVE: "never",
    GIT_CONFIG_COUNT: "1",
    GIT_CONFIG_KEY_0: "http.extraheader",
    GIT_CONFIG_VALUE_0: `AUTHORIZATION: basic ${auth}`,
    ...extraEnv,
  };
  const result = spawnSync("git", args, { cwd, env, encoding: "utf8" });
  if (result.error) fail(`git could not run: ${result.error.message}`);
  if (result.status !== 0) fail(`git ${args[0]} failed (${result.status}): ${(result.stdout + result.stderr).trim().slice(-1500)}`);
  return result.stdout || "";
}

function node(args, cwd) {
  const result = spawnSync(process.execPath, args, { cwd, encoding: "utf8" });
  if (result.error) fail(`node could not run: ${result.error.message}`);
  if (result.status !== 0) fail(`node ${args[0]} failed (${result.status}): ${(result.stdout + result.stderr).trim().slice(-1500)}`);
  return result.stdout || "";
}

function prBody() {
  const lines = [
    `The contracts release \`${tag}\` recorded the following manifest${selected.length === 1 ? "" : "s"}:`,
    "",
    ...selected.map((item) => `- \`deployments/evm/${item.network}.json\` and \`deployments/evm/${item.network}.json.asc\``),
    "",
    "This change copies the signed manifest[s] and their signatures, then regenerates the SDK pins. The generated file",
    "is produced by `node tools/gen-deployment-pins.mjs --write`; do not edit it by hand.",
  ];
  return lines.join("\n");
}

const body = prBody();
const title = `chore(deploy): sync ${selected.map((item) => item.network).join(", ")} pins from ${tag}`;
const [owner] = sdkRepository.split("/");
const work = mkdtempSync(join(tmpdir(), "ninsei-sdk-pins-"));
const sdk = join(work, "sdk");

try {
  await preflightToken();
  git(["clone", "--depth", "1", "--branch", baseBranch, `https://github.com/${sdkRepository}.git`, "sdk"], work);
  const remoteBranch = git(["ls-remote", "--heads", "origin", branch], sdk).trim();
  if (remoteBranch) {
    git(["fetch", "--depth", "1", "origin", branch], sdk);
    git(["checkout", "-B", branch, "FETCH_HEAD"], sdk);
  } else {
    git(["checkout", "-b", branch], sdk);
  }
  const allowed = new Set(["engine/core/deployments.generated.js"]);
  for (const item of selected) {
    const dest = join(sdk, "deployments", "evm", `${item.network}.json`);
    mkdirSync(dirname(dest), { recursive: true });
    copyFileSync(item.manifestPath, dest);
    copyFileSync(item.signaturePath, dest + ".asc");
    allowed.add(`deployments/evm/${item.network}.json`);
    allowed.add(`deployments/evm/${item.network}.json.asc`);
  }
  node(["tools/gen-deployment-pins.mjs", "--write"], sdk);
  const status = git(["status", "--porcelain"], sdk).split(/\r?\n/).filter(Boolean);
  const changed = status.map((line) => line.slice(3).trim());
  const unexpected = changed.filter((path) => !allowed.has(path));
  if (unexpected.length) fail(`SDK generator changed unexpected paths: ${unexpected.join(", ")}`);
  const openPrs = await api(`/repos/${sdkRepository}/pulls?state=open&base=${encodeURIComponent(baseBranch)}&head=${encodeURIComponent(`${owner}:${branch}`)}`);
  if (openPrs.status >= 400) fail(`cannot list SDK pull requests: HTTP ${openPrs.status}`);
  const existing = Array.isArray(openPrs.body) && openPrs.body.length ? openPrs.body[0] : null;

  if (!changed.length) {
    if (existing) {
      await api(`/repos/${sdkRepository}/pulls/${existing.number}`, { method: "PATCH", body: JSON.stringify({ title, body }) });
      console.log(`the SDK pins already match ${tag}; open PR #${existing.number} ${existing.html_url}`);
    } else {
      console.log(`the SDK pins already match ${tag}; nothing to commit`);
    }
    rmSync(work, { recursive: true, force: true });
    process.exit(0);
  }

  git(["config", "user.name", "Ninsei deployment bot"], sdk);
  git(["config", "user.email", "deployments@ninsei.finance"], sdk);
  git(["add", "--", ...changed], sdk);
  git(["commit", "-m", title], sdk);
  git(["push", "origin", `HEAD:${branch}`], sdk);

  if (existing) {
    const updated = await api(`/repos/${sdkRepository}/pulls/${existing.number}`, { method: "PATCH", body: JSON.stringify({ title, body }) });
    if (updated.status >= 400) fail(`could not update SDK pull request #${existing.number}: HTTP ${updated.status}`);
    console.log(`updated open SDK pin PR #${existing.number} ${existing.html_url}`);
  } else {
    const created = await api(`/repos/${sdkRepository}/pulls`, { method: "POST", body: JSON.stringify({ title, head: branch, base: baseBranch, body, draft: true }) });
    if (created.status !== 201) fail(`could not open SDK pull request: HTTP ${created.status} ${JSON.stringify(created.body).slice(0, 500)}`);
    console.log(`opened draft SDK pin PR #${created.body.number} ${created.body.html_url}`);
  }
} finally {
  try { rmSync(work, { recursive: true, force: true }); } catch { /* best effort */ }
}
