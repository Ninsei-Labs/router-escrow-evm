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
const archiveDir = join(ROOT, "deployments", "archive");
const broadcastDir = join(ROOT, "broadcast", "DeployCreateX.s.sol", "421614");
const createxCode = readFileSync(join(ROOT, "tools", "fixtures", "createx-runtime.hex"), "utf8").trim();
const originalManifest = existsSync(manifestPath) ? readFileSync(manifestPath) : null;
const archiveBefore = existsSync(archiveDir) ? new Set(readdirSync(archiveDir)) : new Set();
const broadcastExisted = existsSync(broadcastDir);
const baseEnv = { ...process.env, ANVIL_PK };
delete baseEnv.ARBISCAN_API_KEY;
delete baseEnv.ETHERSCAN_API_KEY;
delete baseEnv.VERIFIER_API_KEY;

let child;
let rpcUrl;
let rpcId = 1;

function fail(message) {
  throw new Error(message);
}

async function rpc(method, params = []) {
  const response = await fetch(rpcUrl, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: rpcId++, method, params }),
  });
  if (!response.ok) fail(`${method}: HTTP ${response.status}`);
  const body = await response.json();
  if (body.error) fail(`${method}: ${body.error.message || JSON.stringify(body.error)}`);
  return body.result;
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

async function waitForRpc() {
  for (let i = 0; i < 100; i += 1) {
    try {
      await rpc("eth_chainId");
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
  const port = await freePort();
  rpcUrl = `http://127.0.0.1:${port}`;
  child = spawn(foundryBin("anvil"), ["--chain-id", "421614", "--port", String(port), "--silent"], {
    cwd: ROOT,
    stdio: "ignore",
  });
  await waitForRpc();
  assert(Number(BigInt(await rpc("eth_chainId"))) === 421614, "anvil chain id is not 421614");
  await rpc("anvil_setCode", ["0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed", createxCode]);

  const base = [
    "--network", "arbitrum-sepolia",
    "--rpc-url", rpcUrl,
    "--deployer", DEPLOYER,
    "--release-id", "anvil-ci-release-1",
    "--tag", "contracts-testnet-anvil-ci-1",
    "--private-key-env", "ANVIL_PK",
    "--skip-verify",
  ];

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
  console.log("createx deploy: all checks passed");
}

try {
  await main();
} catch (error) {
  console.error(`::error::${error.message || error}`);
  process.exitCode = 1;
} finally {
  if (child) {
    try { child.kill(); } catch { /* best effort */ }
  }
  if (originalManifest) writeFileSync(manifestPath, originalManifest);
  else if (existsSync(manifestPath)) rmSync(manifestPath, { force: true });
  if (existsSync(archiveDir)) {
    for (const name of readdirSync(archiveDir)) {
      if (!archiveBefore.has(name)) rmSync(join(archiveDir, name), { force: true });
    }
  }
  if (!broadcastExisted && existsSync(broadcastDir)) rmSync(broadcastDir, { recursive: true, force: true });
}
