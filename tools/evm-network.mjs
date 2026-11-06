// Resolve the EVM networks this repository can deploy to.
//
// One registry, one source for the chain id, the deployment environment, the RPC secret and the verifier key. The
// deploy workflow calls this tool instead of hard-coding `arbitrum` in several steps. Adding a network is an entry
// here plus its secrets; no workflow edit.
//
// Usage:
//   node tools/evm-network.mjs field <network> <field>
//   node tools/evm-network.mjs release <contracts-tag>
//   node tools/evm-network.mjs check
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const FILE = join(ROOT, "tools", "evm-networks.json");
const NETWORKS = JSON.parse(readFileSync(FILE, "utf8"));
const PREFIXES = ["contracts-testnet", "contracts-mainnet"];
const NETWORK_PATTERN = /^[a-z0-9][a-z0-9-]*$/;
const SECRET_PATTERN = /^[A-Z][A-Z0-9_]*$/;

function die(message) {
  console.error(message);
  process.exit(1);
}

function entry(name) {
  const value = NETWORKS[name];
  if (!value) die(`unknown EVM network: ${name}`);
  return value;
}

function resolveRelease(tag) {
  for (const prefix of PREFIXES) {
    if (!tag.startsWith(`${prefix}-`)) continue;
    const suffix = tag.slice(prefix.length + 1);
    const candidates = Object.entries(NETWORKS)
      .filter(([name, cfg]) => cfg.releasePrefix === prefix && suffix.startsWith(`${name}-`))
      .sort(([a], [b]) => b.length - a.length);
    if (candidates.length) return candidates[0][0];

    // Legacy tags name only the class: contracts-testnet-2026.11.04. Keep them working for the network that
    // already owns that prefix; do not guess for an unknown named network.
    const legacy = Object.entries(NETWORKS).find(
      ([, cfg]) => cfg.releasePrefix === prefix && cfg.legacy === true,
    );
    if (legacy && new RegExp(`^${prefix}-\\d{4}\\.\\d{2}\\.\\d{2}(?:-|$)`).test(tag)) return legacy[0];
    die(`release ${tag} does not name a network in ${prefix}`);
  }
  die(`release ${tag} is not a contracts release`);
}

function check() {
  const problems = [];
  const chainIds = new Map();
  const rpcSecrets = new Map();
  for (const [name, cfg] of Object.entries(NETWORKS)) {
    if (!NETWORK_PATTERN.test(name)) problems.push(`${name}: not a network slug`);
    if (!Number.isSafeInteger(cfg.chainId) || cfg.chainId <= 0) problems.push(`${name}: bad chainId`);
    if (chainIds.has(cfg.chainId)) problems.push(`${name}: chainId ${cfg.chainId} is also ${chainIds.get(cfg.chainId)}`);
    chainIds.set(cfg.chainId, name);
    if (!PREFIXES.includes(cfg.releasePrefix)) problems.push(`${name}: bad releasePrefix`);
    if (!SECRET_PATTERN.test(cfg.rpcSecret || "")) problems.push(`${name}: bad rpcSecret`);
    if (rpcSecrets.has(cfg.rpcSecret)) problems.push(`${name}: rpcSecret is also used by ${rpcSecrets.get(cfg.rpcSecret)}`);
    rpcSecrets.set(cfg.rpcSecret, name);
    if (!SECRET_PATTERN.test(cfg.verifierKeySecret || "")) problems.push(`${name}: bad verifierKeySecret`);
    if (typeof cfg.environment !== "string" || !cfg.environment.trim()) problems.push(`${name}: empty environment`);
    if (cfg.legacy === true) {
      const prefix = cfg.releasePrefix;
      if (!new RegExp(`^${prefix}-\\d{4}\\.\\d{2}\\.\\d{2}(?:-|$)`).test(`${prefix}-2026.11.04`)) {
        problems.push(`${name}: legacy prefix is malformed`);
      }
    }
    const sample = `${cfg.releasePrefix}-${name}-2026.11.04`;
    if (resolveRelease(sample) !== name) problems.push(`${name}: release ${sample} does not resolve to it`);
  }
  for (const prefix of PREFIXES) {
    if (!Object.values(NETWORKS).some((cfg) => cfg.releasePrefix === prefix && cfg.legacy === true)) {
      problems.push(`${prefix}: no legacy network`);
    }
  }
  if (problems.length) die(problems.join("\n"));
  console.log(`evm networks: ${Object.keys(NETWORKS).length} entries`);
}

const [command, ...args] = process.argv.slice(2);
if (command === "field") {
  const [name, field] = args;
  if (!name || !field) die("usage: field <network> <field>");
  const value = entry(name)[field];
  if (value === undefined) die(`unknown field ${field} on ${name}`);
  process.stdout.write(`${value}\n`);
} else if (command === "release") {
  if (!args[0]) die("usage: release <contracts-tag>");
  process.stdout.write(`${resolveRelease(args[0])}\n`);
} else if (command === "check") {
  check();
} else {
  die("usage: field <network> <field> | release <contracts-tag> | check");
}
