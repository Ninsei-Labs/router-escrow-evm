// Resolve the EVM networks this repository can deploy to.
//
// One registry, one source for the chain id and the release prefix, so no tool and no release step hard-codes a
// network. Adding a network means an entry here.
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
  for (const [name, cfg] of Object.entries(NETWORKS)) {
    if (!NETWORK_PATTERN.test(name)) problems.push(`${name}: not a network slug`);
    if (!Number.isSafeInteger(cfg.chainId) || cfg.chainId <= 0) problems.push(`${name}: bad chainId`);
    if (chainIds.has(cfg.chainId)) problems.push(`${name}: chainId ${cfg.chainId} is also ${chainIds.get(cfg.chainId)}`);
    chainIds.set(cfg.chainId, name);
    if (!PREFIXES.includes(cfg.releasePrefix)) problems.push(`${name}: bad releasePrefix`);
    if (cfg.legacy === true) {
      const legacyTag = `${cfg.releasePrefix}-2026.11.04`;
      if (resolveRelease(legacyTag) !== name) problems.push(`${name}: legacy release ${legacyTag} does not resolve to it`);
    }
    const sample = `${cfg.releasePrefix}-${name}-2026.11.04`;
    if (resolveRelease(sample) !== name) problems.push(`${name}: release ${sample} does not resolve to it`);
    if (cfg.verify !== undefined) {
      if (!cfg.verify || typeof cfg.verify !== "object" || Array.isArray(cfg.verify)) {
        problems.push(`${name}: verify must be an object`);
      } else {
        if (typeof cfg.verify.verifier !== "string" || !cfg.verify.verifier) problems.push(`${name}: verify.verifier is missing`);
        if (cfg.verify.verifier === "blockscout" && !cfg.verify.verifierUrl) {
          problems.push(`${name}: Blockscout needs verify.verifierUrl`);
        }
        if (cfg.verify.verifierUrl !== undefined && (typeof cfg.verify.verifierUrl !== "string" || !/^https:\/\//.test(cfg.verify.verifierUrl))) {
          problems.push(`${name}: verify.verifierUrl must be https`);
        }
        if (cfg.verify.apiKeyEnv !== undefined && (typeof cfg.verify.apiKeyEnv !== "string" || !/^[A-Z][A-Z0-9_]*$/.test(cfg.verify.apiKeyEnv))) {
          problems.push(`${name}: verify.apiKeyEnv must be an environment variable name`);
        }
      }
    }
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
