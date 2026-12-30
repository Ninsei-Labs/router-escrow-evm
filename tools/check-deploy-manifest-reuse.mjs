// Prove a factory-only release keeps the network's maker registry.
//
// record-deploy-manifest.sh passes the previous manifest to deploy-manifest.mjs when the broadcast has no registry
// CREATE. This check builds both broadcast shapes and reads the manifest the tool wrote: a reuse must keep the old
// address and its original transaction, a missing prior registry must fail closed, and a registry CREATE must win
// over the prior manifest because that is the explicit replacement path.

import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const TOOL = join(ROOT, "tools", "deploy-manifest.mjs");
const PREFLIGHT = join(ROOT, "tools", "check-reusable-registry.mjs");
const WORK = mkdtempSync(join(tmpdir(), "deploy-registry-reuse-"));

const address = (digit) => `0x${digit.repeat(40)}`;
const hash = (digit) => `0x${digit.repeat(64)}`;
const FACTORY = address("1");
const CASHIER = address("2");
const IMPLEMENTATION = address("3");
const OLD_REGISTRY = address("4");
const NEW_REGISTRY = address("5");
const OLD_REGISTRY_TX = hash("a");
const NEW_REGISTRY_TX = hash("b");
const FACTORY_TX = hash("c");

const failures = [];
const results = [];

function check(name, condition, detail = "") {
  results.push(`${condition ? "ok  " : "FAIL"}  ${name}${detail ? `\n        ${detail}` : ""}`);
  if (!condition) failures.push(name);
}

function broadcast(withRegistry) {
  const transactions = [
    { transactionType: "CREATE", contractName: "NinseiEscrowFactory", contractAddress: FACTORY, hash: FACTORY_TX },
    { transactionType: "CREATE", contractName: "NinseiFeeVault", contractAddress: CASHIER, hash: FACTORY_TX },
  ];
  if (withRegistry) {
    transactions.push({
      transactionType: "CREATE",
      contractName: "NinseiMakerRegistry",
      contractAddress: NEW_REGISTRY,
      hash: NEW_REGISTRY_TX,
    });
  }
  return {
    chain: 421614,
    commit: "a".repeat(40),
    timestamp: 1760000000000,
    transactions,
    receipts: [{ transactionHash: FACTORY_TX, blockNumber: 326005419 }],
  };
}

function writeJson(name, value) {
  const path = join(WORK, name);
  writeFileSync(path, `${JSON.stringify(value, null, 2)}\n`);
  return path;
}

function baseArgs(runPath, outPath) {
  return [
    "--run", runPath,
    "--network", "arbitrum-sepolia",
    "--tag", "contracts-testnet-2026.11.04",
    "--commit", "a".repeat(40),
    "--compiler", "0.8.39",
    "--implementation", IMPLEMENTATION,
    "--codehash", hash("d"),
    "--cashier", CASHIER,
    "--factory-codehash", hash("e"),
    "--block", "326005419",
    "--out", outPath,
  ];
}

function invokeTool(tool, args) {
  return spawnSync(process.execPath, [tool, ...args], { cwd: ROOT, encoding: "utf8" });
}

function invoke(args) {
  return invokeTool(TOOL, args);
}

function manifestAt(path) {
  return JSON.parse(readFileSync(path, "utf8"));
}

function firstLine(text) {
  return (text || "").trim().split(/\r?\n/).find((line) => line.trim()) || "";
}

const priorPath = writeJson("prior.json", {
  schema: 2,
  vm: "evm",
  network: "arbitrum-sepolia",
  caip2: "eip155:421614",
  chainRef: "421614",
  artifacts: {
    registry: {
      role: "registry",
      kind: "contract",
      address: OLD_REGISTRY,
      addressFormat: "hex-20",
      tx: { kind: "hash", value: OLD_REGISTRY_TX },
    },
  },
});

const foreignPriorPath = writeJson("foreign-prior.json", {
  schema: 2,
  vm: "evm",
  network: "arbitrum",
  caip2: "eip155:42161",
  chainRef: "42161",
  artifacts: {
    registry: {
      role: "registry",
      kind: "contract",
      address: OLD_REGISTRY,
      addressFormat: "hex-20",
      tx: { kind: "hash", value: OLD_REGISTRY_TX },
    },
  },
});

const reuseRun = writeJson("reuse-run.json", broadcast(false));
const reuseOut = join(WORK, "reuse-out.json");
const reuse = invoke([...baseArgs(reuseRun, reuseOut), "--registry-from", priorPath]);
check("a factory-only release reuses the previous registry", reuse.status === 0, reuse.stderr.trim());
if (reuse.status === 0) {
  const manifest = manifestAt(reuseOut);
  check(
    "the reused registry keeps its address",
    manifest.artifacts.registry.address === OLD_REGISTRY,
    manifest.artifacts.registry.address,
  );
  check(
    "the reused registry keeps its original transaction",
    manifest.artifacts.registry.tx.value === OLD_REGISTRY_TX,
    manifest.artifacts.registry.tx.value,
  );
  check(
    "a reused registry is not a current transaction",
    !manifest.transactions.some((entry) => entry.contract === "NinseiMakerRegistry"),
    JSON.stringify(manifest.transactions.map((entry) => entry.contract)),
  );
}

const missingRun = writeJson("missing-run.json", broadcast(false));
const missingOut = join(WORK, "missing-out.json");
const missing = invoke(baseArgs(missingRun, missingOut));
check(
  "a release without a registry or a previous manifest fails closed",
  missing.status !== 0 && missing.stderr.includes("NinseiMakerRegistry"),
  firstLine(missing.stderr),
);

const foreignReuse = invoke([
  ...baseArgs(reuseRun, join(WORK, "foreign-out.json")),
  "--registry-from", foreignPriorPath,
]);
check(
  "a previous manifest from another network is refused",
  foreignReuse.status !== 0 && foreignReuse.stderr.includes("network"),
  firstLine(foreignReuse.stderr),
);

const wrongChainPriorPath = writeJson("wrong-chain-prior.json", {
  schema: 2,
  vm: "evm",
  network: "arbitrum-sepolia",
  caip2: "eip155:42161",
  chainRef: "42161",
  artifacts: {
    registry: {
      role: "registry",
      kind: "contract",
      address: OLD_REGISTRY,
      addressFormat: "hex-20",
      tx: { kind: "hash", value: OLD_REGISTRY_TX },
    },
  },
});
const wrongChain = invoke([
  ...baseArgs(reuseRun, join(WORK, "wrong-chain-out.json")),
  "--registry-from", wrongChainPriorPath,
]);
check(
  "a previous manifest from another chain is refused",
  wrongChain.status !== 0 && wrongChain.stderr.includes("chain"),
  firstLine(wrongChain.stderr),
);

const preflight = invokeTool(PREFLIGHT, [priorPath, "arbitrum-sepolia", "421614"]);
check("the release preflight accepts the reusable registry", preflight.status === 0, firstLine(preflight.stderr));
const foreignPreflight = invokeTool(PREFLIGHT, [foreignPriorPath, "arbitrum-sepolia", "421614"]);
check(
  "the release preflight refuses another network",
  foreignPreflight.status !== 0 && foreignPreflight.stderr.includes("network"),
  firstLine(foreignPreflight.stderr),
);
const wrongChainPreflight = invokeTool(PREFLIGHT, [wrongChainPriorPath, "arbitrum-sepolia", "421614"]);
check(
  "the release preflight refuses another chain",
  wrongChainPreflight.status !== 0 && wrongChainPreflight.stderr.includes("chain"),
  firstLine(wrongChainPreflight.stderr),
);

const badPriorPath = writeJson("bad-prior.json", { artifacts: {} });
const badPrior = invoke([...baseArgs(missingRun, join(WORK, "bad-prior-out.json")), "--registry-from", badPriorPath]);
check("a previous manifest without a registry fails closed", badPrior.status !== 0, firstLine(badPrior.stderr));

const wrongCommitRun = writeJson("wrong-commit-run.json", { ...broadcast(false), commit: "b".repeat(40) });
const wrongCommitOut = join(WORK, "wrong-commit-out.json");
const wrongCommit = invoke(baseArgs(wrongCommitRun, wrongCommitOut));
check(
  "a broadcast file from another commit is refused",
  wrongCommit.status !== 0 && wrongCommit.stderr.includes("commit") && !existsSync(wrongCommitOut),
  firstLine(wrongCommit.stderr),
);

const wrongChainRun = writeJson("wrong-chain-run.json", { ...broadcast(false), chain: 42161 });
const wrongChainOut = join(WORK, "wrong-chain-run-out.json");
const wrongChainRunResult = invoke(baseArgs(wrongChainRun, wrongChainOut));
check(
  "a broadcast file from another chain is refused",
  wrongChainRunResult.status !== 0 && wrongChainRunResult.stderr.includes("chain") && !existsSync(wrongChainOut),
  firstLine(wrongChainRunResult.stderr),
);

const missingCommitRun = writeJson("missing-commit-run.json", { ...broadcast(false), commit: undefined });
const missingCommitOut = join(WORK, "missing-commit-out.json");
const missingCommit = invoke(baseArgs(missingCommitRun, missingCommitOut));
check(
  "a broadcast file without a commit is refused",
  missingCommit.status !== 0 && missingCommit.stderr.includes("commit") && !existsSync(missingCommitOut),
  firstLine(missingCommit.stderr),
);

const newRun = writeJson("new-run.json", broadcast(true));
const newOut = join(WORK, "new-out.json");
const replacement = invoke([...baseArgs(newRun, newOut), "--registry-from", priorPath]);
check("an explicit registry CREATE replaces the previous registry", replacement.status === 0, replacement.stderr.trim());
if (replacement.status === 0) {
  const manifest = manifestAt(newOut);
  check(
    "the replacement registry is the one in the broadcast",
    manifest.artifacts.registry.address === NEW_REGISTRY &&
      manifest.artifacts.registry.tx.value === NEW_REGISTRY_TX,
    `${manifest.artifacts.registry.address} ${manifest.artifacts.registry.tx.value}`,
  );
}

for (const line of results) console.log(line);
rmSync(WORK, { recursive: true, force: true });
console.log("");
if (failures.length) {
  console.log(`FAILED: ${failures.length} registry reuse check(s)`);
  process.exit(1);
}
console.log(`deployment registry reuse: ${results.length} checks passed.`);
