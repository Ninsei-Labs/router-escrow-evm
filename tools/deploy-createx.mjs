#!/usr/bin/env node
// Local, cross-platform deployment of the Ninsei factory (and optional registry) through CreateX.
//
// The script only orchestrates: signing stays in Foundry (`forge script --account`) or, for a local test chain,
// in an environment variable whose name is passed explicitly. No private key or explorer key is stored in the
// repository or printed. It preflights one network, refuses to send when the deployer cannot pay, broadcasts
// through the canonical CreateX contract, verifies the CreateX events and on-chain artifacts, writes the manifest
// and optionally verifies the sources on the network's explorer.

import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  CREATEX_ADDRESS,
  CREATEX_RUNTIME_CODEHASH,
  creationCode,
  encodeDeployCreate2,
  eventTopics,
  foundryBin,
  keccakHex,
  predictCreateX,
} from "./createx.mjs";
import { readReusableRegistry } from "./manifest-registry.mjs";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const NETWORKS = JSON.parse(readFileSync(join(ROOT, "tools", "evm-networks.json"), "utf8"));

// A multi-network invocation is handled by a coordinator that preflights every network before sending anything.
// The dispatch is synchronous and happens before any RPC handle exists, so process.exit is safe on Windows too.
function requestedNetworks(argv) {
  const values = [];
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--network" && argv[i + 1] !== undefined && !argv[i + 1].startsWith("--")) {
      values.push(...argv[i + 1].split(",").map((item) => item.trim()).filter(Boolean));
      i += 1;
    }
  }
  return values;
}
const rawNetworks = requestedNetworks(process.argv.slice(2));
const uniqueRawNetworks = [...new Set(rawNetworks)];
if (!process.argv.includes("--help") && !process.argv.includes("-h")
  && (uniqueRawNetworks.length > 1 || rawNetworks.includes("all"))) {
  const multi = spawnSync(
    process.execPath,
    [join(dirname(fileURLToPath(import.meta.url)), "deploy-createx-multi.mjs"), ...process.argv.slice(2)],
    { stdio: "inherit" },
  );
  process.exit(multi.status ?? 1);
}
const SELECTOR = {
  cashier: "0xed740e97",
  implementation: "0x5c60da1b",
  implementationCodeHash: "0xbc0a3981",
};

function fail(message) {
  console.error(`::error::${message}`);
  process.exit(1);
}

function parseArgs(argv) {
  const options = { flags: new Set() };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (!arg.startsWith("--")) fail(`unexpected argument: ${arg}`);
    const key = arg.slice(2);
    const next = argv[i + 1];
    if (next !== undefined && !next.startsWith("--")) {
      if (key === "network" && next.includes(",")) {
        const names = next.split(",").map((item) => item.trim()).filter(Boolean);
        if (new Set(names).size > 1) fail("multiple networks are handled by the coordinator; pass them once");
        options.network = names[0] || "";
      } else {
        options[key] = next;
      }
      i += 1;
    } else {
      options.flags.add(key);
    }
  }
  return options;
}

const opts = parseArgs(process.argv.slice(2));
if (opts.flags.has("help") || opts.flags.has("h")) {
  console.log(
    "usage: node tools/deploy-createx.mjs --network <slug> --deployer <address> --release-id <id> --rpc-url <url> [options]\n"
    + "options: --tag <tag> --account <foundry-account> --private-key-env <ENV> --deploy-registry\n"
    + "         --replace-registry (with --deploy-registry) replace an existing recorded registry deliberately\n"
    + "         --reserve-releases <n> --gas-buffer-bps <n> --broadcast --confirm --skip-verify --require-verify\n"
    + "         --plan-json       internal preflight-only handoff; returns before broadcast, never combine with --broadcast\n"
    + "         --resume          resume after a broadcast using the existing broadcast file\n"
    + "         --verify-only     verify the sources in the existing manifest (no RPC, no broadcast)\n"
    + "         --verify-manifest-signature\n"
    + "                           verify the detached .asc signature of an existing manifest (no RPC, no broadcast)",
  );
  process.exit(0);
}

const networkName = opts.network;
if (!networkName) fail("--network is required");
const network = NETWORKS[networkName];
if (!network) fail(`unknown network: ${networkName} (see tools/evm-networks.json)`);
const chainId = Number(network.chainId);
const verifyOnly = opts.flags.has("verify-only");
const resume = opts.flags.has("resume");
const verifyManifestSignature = opts.flags.has("verify-manifest-signature");
const rpcUrl = opts["rpc-url"] || process.env.RPC_URL || process.env[`RPC_URL_${chainId}`] || process.env[`RPC_URL_${networkName.toUpperCase().replace(/[^A-Z0-9]/g, "_")}`] || "";
const deployer = (opts.deployer || process.env.DEPLOYER || "").toLowerCase();
const releaseId = opts["release-id"] || process.env.RELEASE_ID || "";
const deployRegistry = opts.flags.has("deploy-registry") || String(process.env.DEPLOY_REGISTRY || "").toLowerCase() === "true";
const reserveReleases = Number(opts["reserve-releases"] || process.env.RESERVE_RELEASES || 1);
const gasBufferBps = Number(opts["gas-buffer-bps"] || process.env.GAS_BUFFER_BPS || 2500);
const broadcast = opts.flags.has("broadcast") || process.env.BROADCAST === "true";
const confirm = opts.flags.has("confirm") || process.env.CONFIRM === "true";
const skipVerify = opts.flags.has("skip-verify") || process.env.SKIP_VERIFY === "true";
const requireVerify = opts.flags.has("require-verify") || process.env.REQUIRE_VERIFY === "true";
const replaceRegistry = opts.flags.has("replace-registry") || process.env.REPLACE_REGISTRY === "true";
if (verifyManifestSignature) {
  const manifestRel = `deployments/evm/${networkName}.json`;
  const signatureRel = manifestRel + ".asc";
  if (!existsSync(join(ROOT, manifestRel))) fail(`no manifest at ${manifestRel} to verify`);
  if (!existsSync(join(ROOT, signatureRel))) {
    fail(`missing detached signature ${signatureRel}: sign the exact manifest bytes before opening the pull request`);
  }
  const verified = spawnSync("gpg", ["--batch", "--no-tty", "--verify", signatureRel, manifestRel],
    { cwd: ROOT, encoding: "utf8" });
  if (verified.error) fail(`cannot run gpg to verify ${signatureRel}: ${verified.error.message}`);
  if (verified.status !== 0) {
    const detail = `${verified.stdout || ""}\n${verified.stderr || ""}`.trim().split(/\r?\n/).slice(-3).join(" ");
    fail(`manifest signature does not verify for ${manifestRel}: ${detail.slice(0, 400)}`);
  }
  console.log(`manifest signature verified: ${signatureRel} over ${manifestRel}`);
  process.exit(0);
}
if (!verifyOnly) {
  if (!rpcUrl) fail("no RPC URL: pass --rpc-url or set RPC_URL");
  if (!/^0x[0-9a-f]{40}$/.test(deployer)) fail("no deployer: pass --deployer or set DEPLOYER");
  if (!releaseId) fail("no release id: pass --release-id or set RELEASE_ID");
  if (!Number.isSafeInteger(reserveReleases) || reserveReleases < 1) fail("--reserve-releases must be a positive integer");
  if (!Number.isSafeInteger(gasBufferBps) || gasBufferBps < 0) fail("--gas-buffer-bps must be a non-negative integer");
  if (replaceRegistry && !deployRegistry) fail("--replace-registry requires --deploy-registry");
  if (opts.flags.has("plan-json") && (broadcast || confirm)) {
    fail("--plan-json is a preflight-only internal option and cannot be combined with --broadcast/--confirm");
  }
}

let rpcId = 1;
async function rpc(method, params = []) {
  const response = await fetch(rpcUrl, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: rpcId++, method, params }),
  });
  if (!response.ok) throw new Error(`${method}: HTTP ${response.status}`);
  const body = await response.json();
  if (body.error) throw new Error(`${method}: ${body.error.message || JSON.stringify(body.error)}`);
  return body.result;
}

const strip = (value) => String(value || "").toLowerCase().replace(/^0x/, "");
const addressFromWord = (word) => `0x${strip(word).padStart(64, "0").slice(-40)}`;
const hexQuantity = (value) => `0x${BigInt(value).toString(16)}`;
const formatNative = (wei, token) => `${Number(wei) / 1e18} ${token}`;

function readBuildSettings() {
  const text = readFileSync(join(ROOT, "foundry.toml"), "utf8");
  const solcMatch = /solc_version\s*=\s*"([^"]+)"/.exec(text);
  if (!solcMatch) throw new Error("foundry.toml has no solc_version");
  const runsMatch = /optimizer_runs\s*=\s*(\d+)/.exec(text);
  const viaIrMatch = /via_ir\s*=\s*(true|false)/.exec(text);
  return {
    solc: solcMatch[1],
    optimizerRuns: runsMatch ? Number(runsMatch[1]) : 200,
    viaIr: viaIrMatch ? viaIrMatch[1] === "true" : false,
  };
}

function redactRpc(url) {
  try {
    const parsed = new URL(url);
    const path = parsed.pathname && parsed.pathname !== "/" ? "/<redacted>" : "";
    return `${parsed.protocol}//${parsed.host}${path}`;
  } catch {
    return "<redacted RPC URL>";
  }
}

function gitHead() {
  const result = spawnSync("git", ["rev-parse", "HEAD"], { cwd: ROOT, encoding: "utf8" });
  if (result.status !== 0) throw new Error("git rev-parse HEAD failed");
  return result.stdout.trim();
}

async function callView(address, data) {
  const result = await rpc("eth_call", [{ to: address, data }, "latest"]);
  return result;
}

async function codeAt(address) {
  const code = await rpc("eth_getCode", [address, "latest"]);
  return code === "0x" ? "" : code;
}

async function estimateCreate2(salt, initCode) {
  const data = encodeDeployCreate2(salt, initCode);
  const result = await rpc("eth_estimateGas", [{ from: deployer, to: CREATEX_ADDRESS, data }]);
  return BigInt(result);
}

function predictBoth() {
  const factoryCode = creationCode("NinseiEscrowFactory", ROOT);
  const factory = predictCreateX({
    deployer,
    releaseId,
    contractName: "NinseiEscrowFactory",
    initCode: factoryCode,
  });
  const registry = deployRegistry
    ? predictCreateX({
      deployer,
      releaseId,
      contractName: "NinseiMakerRegistry",
      initCode: creationCode("NinseiMakerRegistry", ROOT),
    })
    : null;
  return { factory, registry, factoryCode, registryCode: deployRegistry ? creationCode("NinseiMakerRegistry", ROOT) : null };
}

function parseEvent(log, topics) {
  if (!log || String(log.address || "").toLowerCase() !== CREATEX_ADDRESS.toLowerCase()) return null;
  const list = Array.isArray(log.topics) ? log.topics : [];
  if (!list.length) return null;
  const topic = String(list[0]).toLowerCase();
  if (topic !== topics.withSalt && topic !== topics.legacy) return null;
  if (!list[1]) return null;
  return {
    address: `0x${strip(list[1]).padStart(64, "0").slice(-40)}`.toLowerCase(),
    txHash: log.transactionHash,
    blockNumber: log.blockNumber,
    guardedSalt: list[2] ? String(list[2]).toLowerCase() : null,
  };
}

function txHashesFromBroadcast(run) {
  const hashes = new Set();
  for (const entry of run.transactions || []) {
    const hash = entry.hash || entry.transactionHash || (entry.transaction && entry.transaction.hash);
    if (hash) hashes.add(String(hash).toLowerCase());
  }
  for (const entry of run.receipts || []) {
    const hash = entry.transactionHash || entry.hash;
    if (hash) hashes.add(String(hash).toLowerCase());
  }
  return [...hashes];
}

async function verifySources({ addresses, build }) {
  if (skipVerify) {
    console.log("verify: skipped (--skip-verify)");
    return;
  }
  const config = network.verify;
  if (!config) {
    console.log(`verify: skipped: no explorer verifier configured for ${networkName}`);
    if (requireVerify) throw new Error(`verification required but ${networkName} has no verify config`);
    return;
  }
  const key = config.apiKeyEnv ? process.env[config.apiKeyEnv] : "";
  if (config.apiKeyEnv && !key) {
    console.log(`verify: skipped: ${config.apiKeyEnv} is not set`);
    if (requireVerify) throw new Error(`verification required but ${config.apiKeyEnv} is not set`);
    return;
  }
  const targets = [
    ["NinseiEscrowFactory.sol:NinseiEscrowFactory", addresses.factory],
    ["NinseiEscrow.sol:NinseiEscrow", addresses.implementation],
    ["NinseiFeeVault.sol:NinseiFeeVault", addresses.cashier],
  ];
  if (addresses.registry && !addresses.registryReused) {
    targets.push(["NinseiMakerRegistry.sol:NinseiMakerRegistry", addresses.registry]);
  }
  if (addresses.includeReusedRegistry && addresses.registry) {
    targets.push(["NinseiMakerRegistry.sol:NinseiMakerRegistry", addresses.registry]);
  }
  const timeoutMs = Number(opts["verify-timeout-ms"] || process.env.VERIFY_TIMEOUT_MS || 1900000);
  let failed = 0;
  for (const [contract, address] of targets) {
    const args = [
      "verify-contract",
      address,
      contract,
      "--chain",
      String(chainId),
      "--verifier",
      config.verifier,
      "--compiler-version",
      build.solc,
      "--num-of-optimizations",
      String(build.optimizerRuns),
      "--watch",
      "--retries",
      "120",
      "--delay",
      "15",
    ];
    if (build.viaIr) args.push("--via-ir");
    if (config.verifierUrl) args.push("--verifier-url", config.verifierUrl);
    const env = { ...process.env };
    if (config.apiKeyEnv) env[config.apiKeyEnv] = key;
    if (config.verifier === "etherscan" && key) env.ETHERSCAN_API_KEY = key;
    if (config.verifier !== "etherscan" && key) env.VERIFIER_API_KEY = key;
    console.log(`verify: ${contract} at ${address} (retries 120, delay 15s, timeout ${Math.round(timeoutMs / 1000)}s)`);
    const result = spawnSync(foundryBin("forge"), args, { cwd: ROOT, env, encoding: "utf8", timeout: timeoutMs });
    if (result.error) {
      failed += 1;
      console.log(`  verify failed: ${result.error.message}`);
    } else if (result.status !== 0) {
      failed += 1;
      console.log(`  verify failed (${result.status}): ${(result.stdout + result.stderr).trim().slice(-1200)}`);
    } else {
      console.log("  verify ok");
    }
  }
  if (failed) {
    throw new Error(
      `source verification failed for ${failed} contract(s); manifest was written. Re-run: `
      + `node tools/deploy-createx.mjs --network ${networkName} --verify-only --require-verify`
    );
  }
}

async function main() {
  console.log(`network: ${networkName} (chain ${chainId}, gas ${network.gasToken || "native"})`);
  const manifestPath = join(ROOT, "deployments", "evm", `${networkName}.json`);
  const build = readBuildSettings();

  if (verifyOnly) {
    if (!existsSync(manifestPath)) throw new Error(`no manifest at ${manifestPath} for --verify-only`);
    const manifest = JSON.parse(readFileSync(manifestPath, "utf8"));
    if (manifest.network !== networkName || String(manifest.chainRef) !== String(chainId)) {
      throw new Error(`manifest ${manifestPath} is for ${manifest.network}/${manifest.chainRef}, not ${networkName}/${chainId}`);
    }
    const artifacts = manifest.artifacts || {};
    const addresses = {
      factory: artifacts.factory?.address,
      implementation: artifacts.implementation?.address,
      cashier: artifacts.cashier?.address,
      registry: artifacts.registry?.address,
      registryReused: true,
      includeReusedRegistry: true,
    };
    for (const [name, value] of Object.entries(addresses)) {
      if (name !== "registryReused" && name !== "includeReusedRegistry" && !value) throw new Error(`manifest is missing ${name}`);
    }
    console.log(`verify only: ${manifestPath}`);
    await verifySources({ addresses, build: { ...build, solc: manifest.release?.toolchain || build.solc } });
    console.log("verification complete");
    return;
  }

  console.log(`rpc: ${redactRpc(rpcUrl)}`);
  const actualChain = Number(BigInt(await rpc("eth_chainId")));
  if (actualChain !== chainId) throw new Error(`RPC chain id ${actualChain} is not ${chainId}`);
  if (!/^0x[0-9a-f]{40}$/i.test(deployer)) throw new Error(`not a deployer address: ${deployer}`);

  const createxCode = await codeAt(CREATEX_ADDRESS);
  if (!createxCode) throw new Error(`CreateX has no code at ${CREATEX_ADDRESS}`);
  const createxHash = keccakHex(createxCode);
  if (createxHash !== CREATEX_RUNTIME_CODEHASH) {
    throw new Error(`CreateX code hash ${createxHash} is not the pinned ${CREATEX_RUNTIME_CODEHASH}`);
  }
  console.log(`CreateX ${CREATEX_ADDRESS} code hash ok`);

  const predicted = predictBoth();
  for (const [name, item] of [["factory", predicted.factory], ["registry", predicted.registry]]) {
    if (!item) continue;
    const live = await codeAt(item.address);
    if (resume) {
      if (name === "factory" && !live) throw new Error(`resume: no factory code at predicted ${item.address}`);
      if (name === "registry" && !live) {
        throw new Error(
          `resume: no registry code at predicted ${item.address}; if the factory is already live and the old `
          + "registry should be kept, run --resume without --deploy-registry"
        );
      }
      console.log(`${name}: resuming at ${item.address}`);
    } else {
      if (live) throw new Error(`${name} already has code at ${item.address}`);
      console.log(`${name}: rawSalt ${item.rawSalt} guardedSalt ${item.guardedSalt} predicted ${item.address}`);
    }
  }

  const existingManifest = manifestPath;
  let reusedRegistry = null;
  if (!deployRegistry) {
    if (existsSync(existingManifest)) {
      reusedRegistry = readReusableRegistry(existingManifest, { network: networkName, chainId });
      console.log(`registry: reusing ${reusedRegistry.address} from ${networkName} manifest`);
    } else {
      throw new Error(`no existing manifest for ${networkName}: pass --deploy-registry for a first deployment`);
    }
  } else if (!resume && existsSync(existingManifest)) {
    const prior = JSON.parse(readFileSync(existingManifest, "utf8"));
    if (prior.artifacts && prior.artifacts.registry && prior.artifacts.registry.address && !replaceRegistry) {
      throw new Error(
        `${networkName} already records registry ${prior.artifacts.registry.address}; a factory release keeps it. `
        + "Pass --replace-registry together with --deploy-registry only for an explicit registry replacement and "
        + "maker migration"
      );
    }
  }

  const tag = opts.tag || process.env.TAG || "";
  let runPath = join(ROOT, "broadcast", "DeployCreateX.s.sol", String(chainId), "run-latest.json");

  if (!resume) {
    const gasPrice = BigInt(await rpc("eth_gasPrice"));
    const factoryGasEstimate = await estimateCreate2(predicted.factory.rawSalt, predicted.factoryCode);
    const registryGasEstimate = predicted.registry
      ? await estimateCreate2(predicted.registry.rawSalt, predicted.registryCode)
      : 0n;
    const buffer = 10000n + BigInt(gasBufferBps);
    const factoryGas = (factoryGasEstimate * buffer + 9999n) / 10000n;
    const registryGas = predicted.registry ? (registryGasEstimate * buffer + 9999n) / 10000n : 0n;
    const cost = (factoryGas + registryGas) * gasPrice;
    const required = cost * BigInt(reserveReleases);
    const balance = BigInt(await rpc("eth_getBalance", [deployer, "latest"]));
    const token = network.gasToken || "native";
    console.log(`deployer: ${deployer} balance ${formatNative(balance, token)}`);
    console.log(`gas estimate: factory ${factoryGasEstimate} (buffered ${factoryGas})`
      + (predicted.registry ? `, registry ${registryGasEstimate} (buffered ${registryGas})` : "")
      + `; gasPrice ${gasPrice}`);
    console.log(`estimated cost: ${formatNative(cost, token)}; required (${reserveReleases} release(s)): ${formatNative(required, token)}`);
    const shortfall = required > balance ? required - balance : 0n;
    const verifyConfig = network.verify;
    const verifyKeyReady = !verifyConfig?.apiKeyEnv || Boolean(process.env[verifyConfig.apiKeyEnv]);
    if (!skipVerify && network.releasePrefix === "contracts-mainnet" && !verifyConfig) {
      throw new Error(`${networkName} has no verify config; add it to tools/evm-networks.json or pass --skip-verify deliberately`);
    }
    if (opts.flags.has("plan-json")) {
      const plan = {
        network: networkName,
        chainId,
        gasToken: token,
        deployer,
        releaseId,
        tag,
        balance: balance.toString(),
        balanceHuman: formatNative(balance, token),
        estimatedCost: cost.toString(),
        estimatedCostHuman: formatNative(cost, token),
        required: required.toString(),
        requiredHuman: formatNative(required, token),
        shortfall: shortfall.toString(),
        shortfallHuman: formatNative(shortfall, token),
        factory: predicted.factory.address,
        factoryRawSalt: predicted.factory.rawSalt,
        factoryGuardedSalt: predicted.factory.guardedSalt,
        registry: predicted.registry ? predicted.registry.address : reusedRegistry.address,
        registryNew: Boolean(predicted.registry),
        verifyConfigured: Boolean(verifyConfig),
        verifyKeyReady,
      };
      console.log(`__PLAN__${JSON.stringify(plan)}`);
      return;
    }
    if (shortfall > 0n) {
      throw new Error(`shortfall on ${networkName}: need ${formatNative(required, token)}, have ${formatNative(balance, token)}, missing ${formatNative(shortfall, token)}`);
    }
    console.log("shortfall: none");
    if (requireVerify && (skipVerify || !verifyConfig || !verifyKeyReady)) {
      throw new Error(`verification required but not ready for ${networkName}`);
    }

    if (!broadcast) {
      console.log("dry run: nothing was sent. Re-run with --broadcast --confirm to deploy.");
      return;
    }
    if (!confirm) throw new Error("--broadcast requires --confirm");
    if (!tag) throw new Error("no tag: pass --tag or set TAG for the manifest release.tag");
    const account = opts.account || process.env.FOUNDRY_ACCOUNT || "";
    const privateKeyEnv = opts["private-key-env"] || process.env.PRIVATE_KEY_ENV || "";
    if (!account && !privateKeyEnv) throw new Error("--account (or --private-key-env for a local test chain) is required for --broadcast");
    const forgeArgs = [
      "script",
      "script/DeployCreateX.s.sol",
      "--rpc-url",
      rpcUrl,
      "--sender",
      deployer,
      "--broadcast",
    ];
    const env = { ...process.env, RELEASE_ID: releaseId, DEPLOY_REGISTRY: deployRegistry ? "true" : "false" };
    if (account) {
      forgeArgs.push("--account", account);
    } else {
      const key = process.env[privateKeyEnv];
      if (!key) throw new Error(`environment variable ${privateKeyEnv} is empty`);
      forgeArgs.push("--private-key", key);
    }
    console.log(`broadcast: forge script script/DeployCreateX.s.sol (${deployRegistry ? "factory + registry" : "factory"})`);
    const send = spawnSync(foundryBin("forge"), forgeArgs, { cwd: ROOT, env, stdio: "inherit" });
    if (send.status !== 0) throw new Error(`forge script failed with exit ${send.status}`);
    if (!existsSync(runPath)) throw new Error(`no broadcast file at ${runPath}`);
  } else {
    if (!existsSync(runPath)) throw new Error(`resume needs the broadcast file at ${runPath}; nothing was sent`);
    if (!tag) throw new Error("no tag: pass --tag or set TAG for the manifest release.tag");
    console.log("resume: reading the existing broadcast; no transaction is sent");
  }
  const run = JSON.parse(readFileSync(runPath, "utf8"));
  const topics = eventTopics();
  const found = new Map();
  for (const txHash of txHashesFromBroadcast(run)) {
    const receipt = await rpc("eth_getTransactionReceipt", [txHash]);
    if (!receipt) continue;
    for (const log of receipt.logs || []) {
      const event = parseEvent(log, topics);
      if (event) found.set(event.address, event);
    }
  }
  const factoryEvent = found.get(predicted.factory.address.toLowerCase());
  if (!factoryEvent) throw new Error("no CreateX ContractCreation event for the predicted factory");
  if (factoryEvent.guardedSalt && factoryEvent.guardedSalt !== predicted.factory.guardedSalt) {
    throw new Error("factory guarded salt in CreateX event differs from prediction");
  }
  let registryEvent = null;
  if (predicted.registry) {
    registryEvent = found.get(predicted.registry.address.toLowerCase());
    if (!registryEvent) throw new Error("no CreateX ContractCreation event for the predicted registry");
    if (registryEvent.guardedSalt && registryEvent.guardedSalt !== predicted.registry.guardedSalt) {
      throw new Error("registry guarded salt in CreateX event differs from prediction");
    }
  }
  console.log(`factory event: ${factoryEvent.address} tx ${factoryEvent.txHash} block ${BigInt(factoryEvent.blockNumber)}`);
  if (registryEvent) console.log(`registry event: ${registryEvent.address} tx ${registryEvent.txHash} block ${BigInt(registryEvent.blockNumber)}`);

  const factory = predicted.factory.address.toLowerCase();
  const factoryCode = await codeAt(factory);
  if (!factoryCode) throw new Error("no factory code after broadcast");
  const factoryCodeHash = keccakHex(factoryCode);
  const cashier = addressFromWord(await callView(factory, SELECTOR.cashier));
  const implementation = addressFromWord(await callView(factory, SELECTOR.implementation));
  const implementationCodeHash = String(await callView(factory, SELECTOR.implementationCodeHash)).toLowerCase();
  const cashierCode = await codeAt(cashier);
  const implementationCode = await codeAt(implementation);
  if (!cashierCode) throw new Error("cashier has no code");
  if (!implementationCode) throw new Error("implementation has no code");
  const liveImplementationHash = keccakHex(implementationCode);
  if (implementationCodeHash !== liveImplementationHash) {
    throw new Error(`implementationCodeHash mismatch: factory ${implementationCodeHash}, code ${liveImplementationHash}`);
  }
  const registry = predicted.registry
    ? predicted.registry.address.toLowerCase()
    : reusedRegistry.address.toLowerCase();
  if (!(await codeAt(registry))) throw new Error("registry has no code");

  const oldManifest = existsSync(manifestPath) ? JSON.parse(readFileSync(manifestPath, "utf8")) : null;
  const oldTag = oldManifest
    ? String(oldManifest.release?.tag || oldManifest.tag || "previous").replace(/[^A-Za-z0-9._-]/g, "_")
    : null;
  if (oldTag) {
    mkdirSync(join(ROOT, "deployments", "archive"), { recursive: true });
    copyFileSync(manifestPath, join(ROOT, "deployments", "archive", `${chainId}-${oldTag}.json`));
  }
  const manifestArgs = [
    join(ROOT, "tools", "deploy-manifest.mjs"),
    "--run", runPath,
    "--network", networkName,
    "--tag", tag,
    "--commit", gitHead(),
    "--compiler", build.solc,
    "--implementation", implementation,
    "--codehash", implementationCodeHash,
    "--cashier", cashier,
    "--factory-codehash", factoryCodeHash,
    "--factory", factory,
    "--factory-tx", factoryEvent.txHash,
    "--block", String(BigInt(factoryEvent.blockNumber)),
    "--out", manifestPath,
    "--createx-address", CREATEX_ADDRESS,
    "--createx-deployer", deployer,
    "--factory-raw-salt", predicted.factory.rawSalt,
    "--factory-guarded-salt", predicted.factory.guardedSalt,
  ];
  if (predicted.registry) {
    manifestArgs.push(
      "--registry", registry,
      "--registry-tx", registryEvent.txHash,
      "--registry-raw-salt", predicted.registry.rawSalt,
      "--registry-guarded-salt", predicted.registry.guardedSalt,
    );
  } else {
    manifestArgs.push("--registry-from", manifestPath);
  }
  const manifestRun = spawnSync(process.execPath, manifestArgs, { cwd: ROOT, encoding: "utf8" });
  if (manifestRun.status !== 0) {
    throw new Error(`manifest write failed: ${(manifestRun.stdout + manifestRun.stderr).trim().slice(-2000)}`);
  }
  console.log(manifestRun.stdout.trim());
  await verifySources({
    addresses: { factory, implementation, cashier, registry, registryReused: !predicted.registry },
    build,
  });
  const manifestRel = `deployments/evm/${networkName}.json`;
  console.log("chain deployment complete");
  console.log("release is not complete until the signed manifest PR is merged");
  console.log(`manifest: ${manifestRel}`);
  console.log("next: sign the exact manifest bytes with the release signing subkey:");
  console.log(`  gpg --local-user <release-signing-subkey>! --detach-sign --armor --output ${manifestRel}.asc ${manifestRel}`);
  console.log(`  gpg --verify ${manifestRel}.asc ${manifestRel}`);
}

main().catch((error) => {
  console.error(`::error::${String(error && error.message || error)}`);
  process.exitCode = 1;
});
