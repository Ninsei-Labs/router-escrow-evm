#!/usr/bin/env node
// End-to-end check of tools/deploy-createx.mjs on a local anvil chain with the canonical CreateX runtime.
// It exercises preflight, broadcast (factory + registry), --resume, registry reuse, --verify-only readiness and the
// manifest checker. The repository manifest and archive are restored in finally; nothing is sent to a real network.
//
// Run: node tools/check-deploy-createx.mjs
// Optional env: ANVIL_BIN, FORGE_BIN, CAST_BIN (usually only needed on a Windows host where Foundry is not on PATH).

import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import net from "node:net";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { CREATEX_RUNTIME_CODEHASH, foundryBin, keccakHex } from "./createx.mjs";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const DEPLOYER = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";
const ANVIL_PK = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80";
const manifestPath = join(ROOT, "deployments", "evm", "arbitrum-sepolia.json");
const arbitrumManifestPath = join(ROOT, "deployments", "evm", "arbitrum.json");
const archiveDir = join(ROOT, "deployments", "archive");
const broadcastDir = join(ROOT, "broadcast", "DeployCreateX.s.sol", "421614");
const arbitrumBroadcastDir = join(ROOT, "broadcast", "DeployCreateX.s.sol", "42161");
const createxCode = readFileSync(join(ROOT, "tools", "fixtures", "createx-runtime.hex"), "utf8").trim();
const originalManifest = existsSync(manifestPath) ? readFileSync(manifestPath) : null;
const originalArbitrumManifest = existsSync(arbitrumManifestPath) ? readFileSync(arbitrumManifestPath) : null;

function snapshotDir(dir) {
  if (!existsSync(dir)) return null;
  const files = new Map();
  const walk = (relative = "") => {
    for (const entry of readdirSync(join(dir, relative), { withFileTypes: true })) {
      const next = relative ? join(relative, entry.name) : entry.name;
      if (entry.isDirectory()) walk(next);
      else files.set(next, readFileSync(join(dir, next)));
    }
  };
  walk();
  return files;
}
function restoreDir(dir, snapshot) {
  if (existsSync(dir)) rmSync(dir, { recursive: true, force: true });
  if (!snapshot) return;
  mkdirSync(dir, { recursive: true });
  for (const [relative, content] of snapshot) {
    mkdirSync(dirname(join(dir, relative)), { recursive: true });
    writeFileSync(join(dir, relative), content);
  }
}
const archiveSnapshot = existsSync(archiveDir)
  ? new Map(readdirSync(archiveDir).map((name) => [name, readFileSync(join(archiveDir, name))]))
  : null;
const broadcastSnapshots = new Map([broadcastDir, arbitrumBroadcastDir].map((dir) => [dir, snapshotDir(dir)]));
const baseEnv = { ...process.env, ANVIL_PK };
for (const key of Object.keys(baseEnv)) {
  if (key.startsWith("RPC_URL_") || [
    "ARBISCAN_API_KEY", "ETHERSCAN_API_KEY", "VERIFIER_API_KEY",
    "BROADCAST", "CONFIRM", "DEPLOY_REGISTRY", "REPLACE_REGISTRY", "RELEASE_ID", "TAG",
    "RPC_URL", "SKIP_VERIFY", "REQUIRE_VERIFY", "NETWORK", "NETWORKS",
    "RESERVE_RELEASES", "GAS_BUFFER_BPS", "DEPLOYER",
  ].includes(key)) delete baseEnv[key];
}

const children = [];
let child;
let rpcUrl;
let rpcId = 1;

function fail(message) {
  throw new Error(message);
}

async function rpcAt(url, method, params = []) {
  const response = await fetch(url, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: rpcId++, method, params }),
  });
  if (!response.ok) fail(`${method}: HTTP ${response.status}`);
  const body = await response.json();
  if (body.error) fail(`${method}: ${body.error.message || JSON.stringify(body.error)}`);
  return body.result;
}

async function rpc(method, params = []) {
  return await rpcAt(rpcUrl, method, params);
}

async function startAnvil(chainId) {
  const port = await freePort();
  const url = `http://127.0.0.1:${port}`;
  const anvil = spawn(foundryBin("anvil"), ["--chain-id", String(chainId), "--port", String(port), "--silent"], {
    cwd: ROOT,
    stdio: "ignore",
  });
  children.push(anvil);
  await waitForRpc(url);
  assert(Number(BigInt(await rpcAt(url, "eth_chainId"))) === chainId, `anvil chain id is not ${chainId}`);
  await rpcAt(url, "anvil_setCode", ["0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed", createxCode]);
  return { anvil, url };
}

async function freePort() {
  return await new Promise((resolvePort, reject) => {
    const server = net.createServer();
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address();
      server.close(() => resolvePort(port));
    });
  });
}

async function waitForRpc(url) {
  for (let i = 0; i < 100; i += 1) {
    try {
      await rpcAt(url, "eth_chainId");
      return;
    } catch {
      await new Promise((resolveWait) => setTimeout(resolveWait, 100));
    }
  }
  fail("anvil did not open JSON-RPC");
}

function runDeploy(args, env = {}) {
  const result = spawnSync(process.execPath, [join(ROOT, "tools", "deploy-createx.mjs"), ...args], {
    cwd: ROOT,
    env: { ...baseEnv, ...env },
    encoding: "utf8",
    timeout: 240000,
  });
  if (result.error) fail(`deploy-createx could not run: ${result.error.message}`);
  if (result.status !== 0) {
    fail(`deploy-createx failed (${result.status}):\n${(result.stdout + result.stderr).trim().slice(-2500)}`);
  }
  return result.stdout || "";
}

function assert(condition, message) {
  if (!condition) fail(message);
}

async function main() {
  assert(keccakHex(createxCode) === CREATEX_RUNTIME_CODEHASH, "CreateX fixture hash differs from the pinned runtime code hash");
  const firstAnvil = await startAnvil(421614);
  child = firstAnvil.anvil;
  rpcUrl = firstAnvil.url;

  const base = [
    "--network", "arbitrum-sepolia",
    "--rpc-url", rpcUrl,
    "--deployer", DEPLOYER,
    "--release-id", "anvil-ci-release-1",
    "--tag", "contracts-testnet-anvil-ci-1",
    "--private-key-env", "ANVIL_PK",
    "--skip-verify",
  ];
  const multiScript = join(ROOT, "tools", "deploy-createx-multi.mjs");
  const multiPresent = existsSync(multiScript);
  if (multiPresent) {
    console.log("guard: registry replacement requires --replace-registry");
    const before = readFileSync(manifestPath);
    const refused = spawnSync(
      process.execPath,
      [join(ROOT, "tools", "deploy-createx.mjs"), ...base, "--deploy-registry"],
      { cwd: ROOT, env: baseEnv, encoding: "utf8", timeout: 240000 },
    );
    const refusedOutput = `${refused.stdout}${refused.stderr}`;
    assert(refused.status !== 0 && refusedOutput.includes("replace-registry"), "deploy-registry without replace-registry is refused");
    assert(readFileSync(manifestPath).equals(before), "refused registry replacement leaves the manifest untouched");
  }

  console.log("deploy: factory + registry");
  runDeploy([...base, "--deploy-registry", "--replace-registry", "--broadcast", "--confirm"]);
  const first = JSON.parse(readFileSync(manifestPath, "utf8"));
  assert(first.release.tag === "contracts-testnet-anvil-ci-1", "first manifest tag");
  assert(first.createx && first.createx.contracts.factory && first.createx.contracts.registry, "createx salts");
  assert(first.transactions.some((entry) => entry.contract === "NinseiMakerRegistry"), "registry transaction");
  const firstFactory = first.artifacts.factory.address;
  const firstRegistry = first.artifacts.registry.address;
  const blockAfterFirst = BigInt(await rpc("eth_blockNumber"));

  console.log("resume: no second transaction");
  runDeploy([...base, "--deploy-registry", "--replace-registry", "--resume"]);
  const blockAfterResume = BigInt(await rpc("eth_blockNumber"));
  assert(blockAfterResume === blockAfterFirst, "resume must not send a transaction");
  const resumed = JSON.parse(readFileSync(manifestPath, "utf8"));
  assert(resumed.artifacts.factory.address === firstFactory, "resume changes no factory");

  console.log("deploy: factory only reuses the registry");
  const second = runDeploy([
    "--network", "arbitrum-sepolia",
    "--rpc-url", rpcUrl,
    "--deployer", DEPLOYER,
    "--release-id", "anvil-ci-release-2",
    "--tag", "contracts-testnet-anvil-ci-2",
    "--private-key-env", "ANVIL_PK",
    "--skip-verify",
    "--broadcast", "--confirm",
  ]);
  assert(second.includes("deployment complete"), "second deploy completes");
  const reused = JSON.parse(readFileSync(manifestPath, "utf8"));
  assert(reused.artifacts.registry.address === firstRegistry, "second deploy keeps the registry");
  assert(reused.artifacts.factory.address !== firstFactory, "second deploy has a new factory");
  assert(!reused.createx.contracts.registry, "a reused registry has no createx salts");
  assert(!reused.transactions.some((entry) => entry.contract === "NinseiMakerRegistry"), "no registry transaction");

  console.log("verify-only: readiness without a key");
  const skipped = runDeploy(["--network", "arbitrum-sepolia", "--verify-only"]);
  assert(skipped.includes("verify: skipped"), "verify-only skips without an API key");
  const blocked = spawnSync(
    process.execPath,
    [join(ROOT, "tools", "deploy-createx.mjs"), "--network", "arbitrum-sepolia", "--verify-only", "--require-verify"],
    { cwd: ROOT, env: baseEnv, encoding: "utf8" },
  );
  assert(blocked.status !== 0 && `${blocked.stdout}${blocked.stderr}`.includes("verification required"), "--require-verify refuses");

  const manifestCheck = spawnSync(process.execPath, [join(ROOT, "tools", "check-deploy-manifest.mjs"), "--teeth"], {
    cwd: ROOT,
    env: { ...process.env },
    encoding: "utf8",
  });
  assert(manifestCheck.status === 0, `manifest check failed: ${(manifestCheck.stdout + manifestCheck.stderr).slice(-1500)}`);

  if (multiPresent) {
    console.log("multi: preflight, shortfall refusal, two-network broadcast");
    const secondAnvil = await startAnvil(42161);
    const multiEnv = { RPC_URL_421614: rpcUrl, RPC_URL_42161: secondAnvil.url };
    const multiBase = [
      "--network", "arbitrum-sepolia,arbitrum",
      "--deployer", DEPLOYER,
      "--release-id", "anvil-ci-multi-1",
      "--tag", "contracts-mainnet-anvil-ci",
      "--private-key-env", "ANVIL_PK",
      "--deploy-registry", "--replace-registry",
      "--skip-verify",
    ];
    const firstNonceBefore = BigInt(await rpc("eth_getTransactionCount", [DEPLOYER, "latest"]));
    const preflight = runDeploy(multiBase, multiEnv);
    assert(preflight.includes("dry run: nothing was sent"), "multi dry run reports no send");
    assert(preflight.includes("arbitrum-sepolia") && preflight.includes("arbitrum"), "multi table lists both networks");
    const secondRpc = secondAnvil.url;
    assert(BigInt(await rpc("eth_getTransactionCount", [DEPLOYER, "latest"])) === firstNonceBefore, "multi dry run sends nothing on the first network");
    assert(BigInt(await rpcAt(secondRpc, "eth_getTransactionCount", [DEPLOYER, "latest"])) === 0n, "multi dry run sends nothing on the second network");

    const allLimited = spawnSync(
      process.execPath,
      [
        join(ROOT, "tools", "deploy-createx.mjs"),
        "--network", "all",
        "--deployer", DEPLOYER,
        "--release-id", "anvil-ci-all",
        "--tag", "contracts-mainnet-anvil-ci",
        "--deploy-registry", "--replace-registry",
        "--skip-verify",
      ],
      { cwd: ROOT, env: { ...baseEnv, ...multiEnv }, encoding: "utf8", timeout: 120000 },
    );
    const allOutput = `${allLimited.stdout}${allLimited.stderr}`;
    assert(allLimited.status !== 0 && allOutput.includes("ethereum") && allOutput.includes("monad") && !allOutput.includes("arbitrum-sepolia"), "all expands to mainnet networks and excludes the testnet");

    await rpcAt(secondRpc, "anvil_setBalance", [DEPLOYER, "0x0"]);
    const short = spawnSync(
      process.execPath,
      [join(ROOT, "tools", "deploy-createx.mjs"), ...multiBase],
      { cwd: ROOT, env: { ...baseEnv, ...multiEnv }, encoding: "utf8", timeout: 240000 },
    );
    const shortOutput = `${short.stdout}${short.stderr}`;
    assert(short.status !== 0 && shortOutput.includes("shortfall") && shortOutput.includes("arbitrum"), "multi refuses a short network");
    assert(BigInt(await rpc("eth_getTransactionCount", [DEPLOYER, "latest"])) === firstNonceBefore, "shortfall sends nothing on the first network");
    assert(BigInt(await rpcAt(secondRpc, "eth_getTransactionCount", [DEPLOYER, "latest"])) === 0n, "shortfall sends nothing on the second network");
    await rpcAt(secondRpc, "anvil_setBalance", [DEPLOYER, "0x21e19e0c9bab2400000"]);

    const broadcastOutput = runDeploy([...multiBase, "--broadcast", "--confirm"], multiEnv);
    assert(broadcastOutput.includes("deployed 2 network(s)"), "multi broadcast completes both networks");
    const sepoliaManifest = JSON.parse(readFileSync(manifestPath, "utf8"));
    const arbitrumManifest = JSON.parse(readFileSync(arbitrumManifestPath, "utf8"));
    assert(sepoliaManifest.release.tag === "contracts-mainnet-anvil-ci", "multi sepolia tag");
    assert(arbitrumManifest.release.tag === "contracts-mainnet-anvil-ci", "multi arbitrum tag");
    assert(
      sepoliaManifest.artifacts.factory.address.toLowerCase() === arbitrumManifest.artifacts.factory.address.toLowerCase(),
      "multi factory address is identical across networks",
    );
    assert(
      sepoliaManifest.artifacts.registry.address.toLowerCase() === arbitrumManifest.artifacts.registry.address.toLowerCase(),
      "multi registry address is identical across networks",
    );
    assert(
      sepoliaManifest.transactions.some((entry) => entry.contract === "NinseiMakerRegistry")
        && arbitrumManifest.transactions.some((entry) => entry.contract === "NinseiMakerRegistry"),
      "multi broadcast deployed the registry on both networks",
    );
    console.log("multi-network: all checks passed");
  } else {
    console.log("multi-network: coordinator is not in this base; skipped (merge the multi-network PR first)");
  }
  console.log("createx deploy: all checks passed");
}

try {
  await main();
} catch (error) {
  console.error(`::error::${error.message || error}`);
  process.exitCode = 1;
} finally {
  for (const anvil of children) {
    try { anvil.kill(); } catch { /* best effort */ }
  }
  if (originalManifest) writeFileSync(manifestPath, originalManifest);
  else if (existsSync(manifestPath)) rmSync(manifestPath, { force: true });
  if (originalArbitrumManifest) writeFileSync(arbitrumManifestPath, originalArbitrumManifest);
  else if (existsSync(arbitrumManifestPath)) rmSync(arbitrumManifestPath, { force: true });
  if (archiveSnapshot) {
    mkdirSync(archiveDir, { recursive: true });
    for (const [name, content] of archiveSnapshot) writeFileSync(join(archiveDir, name), content);
    for (const name of readdirSync(archiveDir)) {
      if (!archiveSnapshot.has(name)) rmSync(join(archiveDir, name), { force: true });
    }
  } else if (existsSync(archiveDir)) {
    rmSync(archiveDir, { recursive: true, force: true });
  }
  for (const [dir, snapshot] of broadcastSnapshots) restoreDir(dir, snapshot);
}
