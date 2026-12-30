#!/usr/bin/env node
// Multi-network coordinator for tools/deploy-createx.mjs.
//
// It runs the single-network preflight for every selected network, checks that the predicted factory (and a new
// registry) address is identical on all of them, prints one balance/cost/required/shortfall table, refuses to send
// if ANY network is short, and only then broadcasts each network in turn through the single-network operator.
// One --release-id and one --tag are passed unchanged to every network. It never bridges or swaps funds.

import { spawnSync } from "node:child_process";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { readFileSync } from "node:fs";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const NETWORKS = JSON.parse(readFileSync(join(ROOT, "tools", "evm-networks.json"), "utf8"));
const SCRIPT = join(ROOT, "tools", "deploy-createx.mjs");
const argv = process.argv.slice(2);

function fail(message) {
  console.error(`::error::${message}`);
  process.exit(1);
}

function valueAfter(args, flag) {
  const index = args.indexOf(flag);
  return index === -1 ? null : args[index + 1];
}

const rawValues = [];
const baseArgs = [];
for (let i = 0; i < argv.length; i += 1) {
  const arg = argv[i];
  if (arg === "--network") {
    if (argv[i + 1] === undefined || argv[i + 1].startsWith("--")) fail("--network needs a value");
    rawValues.push(...argv[i + 1].split(",").map((item) => item.trim()).filter(Boolean));
    i += 1;
    continue;
  }
  if (arg === "--broadcast" || arg === "--confirm" || arg === "--plan-json") {
    continue;
  }
  baseArgs.push(arg);
  if (arg.startsWith("--") && argv[i + 1] !== undefined && !argv[i + 1].startsWith("--")) {
    baseArgs.push(argv[i + 1]);
    i += 1;
  }
}

let networks = [...new Set(rawValues)];
if (!networks.length) fail("--network is required");
if (networks.includes("all")) {
  const explicit = networks.filter((name) => name !== "all");
  const mainnets = Object.entries(NETWORKS)
    .filter(([, cfg]) => cfg.releasePrefix === "contracts-mainnet")
    .map(([name]) => name);
  networks = [...new Set([...mainnets, ...explicit])];
}
for (const name of networks) {
  if (!NETWORKS[name]) fail(`unknown network: ${name} (see tools/evm-networks.json)`);
}
if (networks.length < 2) fail("at least two distinct networks are required (duplicate --network values collapse to one)");
if (argv.includes("--resume") || argv.includes("--verify-only")) {
  fail("--resume and --verify-only are single-network options; pass exactly one --network");
}
if (argv.includes("--rpc-url") || process.env.RPC_URL) {
  fail("multi-network preflight needs one RPC per network: set RPC_URL_<CHAINID> or RPC_URL_<NETWORK_SLUG_UPPER> (hyphens become underscores, e.g. RPC_URL_ARBITRUM_SEPOLIA) instead of --rpc-url/RPC_URL");
}
const missingRpc = [];
for (const name of networks) {
  const chain = NETWORKS[name].chainId;
  const vars = [`RPC_URL_${chain}`, `RPC_URL_${name.toUpperCase().replace(/[^A-Z0-9]/g, "_")}`];
  if (!vars.some((variable) => process.env[variable])) missingRpc.push(`${name} (${vars.join(" or ")})`);
}
if (missingRpc.length) {
  fail(`missing per-network RPC env; set one of the named variables for each: ${missingRpc.join(", ")}`);
}
const broadcast = argv.includes("--broadcast") || process.env.BROADCAST === "true";
const confirm = argv.includes("--confirm") || process.env.CONFIRM === "true";
const skipVerify = argv.includes("--skip-verify") || process.env.SKIP_VERIFY === "true";
const requireVerify = argv.includes("--require-verify") || process.env.REQUIRE_VERIFY === "true";

function preflight(name) {
  const result = spawnSync(process.execPath, [SCRIPT, "--network", name, ...baseArgs, "--plan-json"], {
    cwd: ROOT,
    env: process.env,
    encoding: "utf8",
  });
  const combined = `${result.stdout || ""}${result.stderr || ""}`;
  const line = (result.stdout || "").split(/\r?\n/).find((entry) => entry.startsWith("__PLAN__"));
  if (result.error) fail(`preflight of ${name} could not run: ${result.error.message}`);
  if (result.status !== 0 || !line) {
    const tail = combined.trim().split(/\r?\n/).slice(-8).join("\n");
    fail(`preflight failed for ${name} (exit ${result.status}):\n${tail}`);
  }
  try {
    return JSON.parse(line.slice("__PLAN__".length));
  } catch (error) {
    fail(`preflight of ${name} returned bad plan JSON: ${error.message}`);
  }
}

const plans = networks.map((name) => {
  console.log(`preflight: ${name}...`);
  return preflight(name);
});

const factoryAddresses = new Map(plans.map((plan) => [plan.network, plan.factory]));
if (new Set([...factoryAddresses.values()].map((value) => value.toLowerCase())).size !== 1) {
  fail(`factory prediction differs across networks: ${[...factoryAddresses].map(([n, a]) => `${n}=${a}`).join(", ")}`);
}
const newRegistries = plans.filter((plan) => plan.registryNew);
if (newRegistries.length) {
  if (newRegistries.length !== plans.length) fail("--deploy-registry must apply to every selected network or none");
  if (new Set(newRegistries.map((plan) => plan.registry.toLowerCase())).size !== 1) {
    fail(`new registry prediction differs across networks: ${newRegistries.map((plan) => `${plan.network}=${plan.registry}`).join(", ")}`);
  }
}

const columns = [
  ["network", 18],
  ["chain", 8],
  ["balance", 22],
  ["est.cost", 22],
  ["required", 22],
  ["shortfall", 16],
  ["factory", 44],
  ["registry", 44],
];
console.log("");
console.log(columns.map(([label, width]) => label.padEnd(width)).join(" "));
for (const plan of plans) {
  console.log([
    plan.network.padEnd(18),
    String(plan.chainId).padEnd(8),
    plan.balanceHuman.padEnd(22),
    plan.estimatedCostHuman.padEnd(22),
    plan.requiredHuman.padEnd(22),
    plan.shortfallHuman.padEnd(16),
    plan.factory.padEnd(44),
    `${plan.registry}${plan.registryNew ? " (new)" : " (reused)"}`.padEnd(44),
  ].join(" "));
}

const short = plans.filter((plan) => plan.shortfall !== "0");
if (short.length) {
  fail(
    "shortfall; nothing was sent:\n"
    + short.map((plan) => `  ${plan.network}: need ${plan.requiredHuman}, have ${plan.balanceHuman}, missing ${plan.shortfallHuman}`).join("\n")
  );
}
if (requireVerify) {
  const notReady = plans.filter((plan) => skipVerify || !plan.verifyConfigured || !plan.verifyKeyReady);
  if (notReady.length) {
    fail(`verification required but not ready for: ${notReady.map((plan) => plan.network).join(", ")}; nothing was sent`);
  }
}

if (!broadcast) {
  console.log("");
  console.log("dry run: nothing was sent. Re-run with --broadcast --confirm to deploy every listed network.");
  process.exit(0);
}
if (!confirm) fail("--broadcast requires --confirm");
if (!valueAfter(argv, "--tag") && !process.env.TAG) fail("no tag: pass --tag or set TAG for the manifest release.tag");

for (const plan of plans) {
  console.log("");
  console.log(`=== broadcast: ${plan.network} ===`);
  const result = spawnSync(
    process.execPath,
    [SCRIPT, "--network", plan.network, ...baseArgs, "--broadcast", "--confirm"],
    { cwd: ROOT, env: process.env, stdio: "inherit" },
  );
  if (result.error) fail(`broadcast of ${plan.network} could not run: ${result.error.message}`);
  if (result.status !== 0) {
    fail(
      `broadcast of ${plan.network} failed with exit ${result.status}; earlier networks may already be deployed. `
      + "Do not rerun this multi-network command. Finish each already-deployed network with "
      + "`node tools/deploy-createx.mjs --network <name> ... --resume` (or `--verify-only` after its manifest exists), "
      + "and run each remaining network with the same single-network command and --broadcast --confirm."
    );
  }
}
console.log("");
console.log(`deployed ${plans.length} network(s) with release tag ${valueAfter(argv, "--tag") || process.env.TAG}`);
