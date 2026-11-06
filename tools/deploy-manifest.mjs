// Record a deployed release as a reviewable manifest.
//
// The input is Foundry's broadcast file, not the log text: it carries the chain id, the transaction hashes and every
// top-level CREATE. The implementation is read from the factory after deployment because it is created inside the
// factory's constructor and does not appear as a top-level transaction. The factory block and factory code hash are
// read after deployment too: the block cannot be guessed from the current head, and the code hash is the value the
// clients check before trusting the factory.
//
// The manifest is VM-neutral at the envelope: `vm`, `caip2`, `chainRef`, `anchor` and `artifacts`. This tool writes
// the EVM variant; a future Tron, Solana or Bitcoin tool writes the same envelope with its own artifacts. The
// numeric EVM chain id is derived from `caip2` by the SDK; it is not the primary key.
//
// Usage:
//   node tools/deploy-manifest.mjs --run broadcast/Deploy.s.sol/421614/run-latest.json \
//     --network arbitrum-sepolia --tag contracts-testnet-2026.10.21 --commit <sha> --compiler 0.8.38 \
//     --implementation 0x... --codehash 0x... --cashier 0x... --factory-codehash 0x... --block 123 \
//     --out deployments/evm/arbitrum-sepolia.json

import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";

function arg(name) {
  const index = process.argv.indexOf(`--${name}`);
  if (index === -1 || index === process.argv.length - 1) {
    throw new Error(`missing --${name}`);
  }
  return process.argv[index + 1];
}

function optionalArg(name) {
  const index = process.argv.indexOf(`--${name}`);
  return index === -1 ? null : process.argv[index + 1];
}

const addressPattern = /^0x[0-9a-fA-F]{40}$/;
const hashPattern = /^0x[0-9a-fA-F]{64}$/;
const networkPattern = /^[a-z0-9][a-z0-9-]*$/;

function address(value, field) {
  if (!addressPattern.test(value)) throw new Error(`not an address: ${field}=${value}`);
  return value;
}

function hash(value, field) {
  if (!hashPattern.test(value)) throw new Error(`not a hash: ${field}=${value}`);
  return value;
}

function tx(value) {
  return { kind: "hash", value: hash(value, "transaction") };
}

const runFile = arg("run");
const network = arg("network");
const tag = arg("tag");
const commit = arg("commit");
const compiler = arg("compiler");
const implementation = address(arg("implementation"), "implementation");
const implementationCodeHash = hash(arg("codehash"), "codehash");
const cashierArg = process.argv.includes("--cashier") ? address(arg("cashier"), "cashier") : null;
const factoryCodeHash = hash(arg("factory-codehash"), "factory-codehash");
const blockArg = optionalArg("block");
const out = arg("out");

if (!networkPattern.test(network)) throw new Error(`not a network slug: ${network}`);
if (!/^[0-9a-f]{7,40}$/.test(commit)) throw new Error(`not a commit: ${commit}`);
if (!tag.trim()) throw new Error("empty --tag");

const run = JSON.parse(readFileSync(runFile, "utf8"));
const chainId = Number(run.chain);
if (!Number.isSafeInteger(chainId) || chainId <= 0) throw new Error(`not a chain id: ${run.chain}`);
const caip2 = `eip155:${chainId}`;
const chainRef = String(chainId);

const created = (run.transactions || []).filter(
  (entry) => entry.transactionType === "CREATE" && entry.contractAddress,
);

const byName = new Map(created.map((entry) => [entry.contractName, entry]));
const factory = byName.get("NinseiEscrowFactory");
const nestedCashier = byName.get("NinseiFeeVault");
const registry = byName.get("NinseiMakerRegistry");

if (!factory) throw new Error("the broadcast file has no NinseiEscrowFactory");
address(factory.contractAddress, "factory");
if (cashierArg === null && !nestedCashier) throw new Error("the broadcast file has no NinseiFeeVault");
if (!registry) throw new Error("schema 2 requires NinseiMakerRegistry; deploy with DEPLOY_REGISTRY=true");
address(registry.contractAddress, "registry");

const receipts = Array.isArray(run.receipts) ? run.receipts : [];
const receipt = receipts.find(
  (entry) => String(entry.transactionHash || "").toLowerCase() === String(factory.hash || "").toLowerCase(),
);
const block = blockArg === null ? receipt?.blockNumber : blockArg;
if (block === undefined || block === null || block === "") {
  throw new Error("no factory block: pass --block or keep the receipt in the broadcast file");
}
const blockNumber = Number(block);
if (!Number.isSafeInteger(blockNumber) || blockNumber <= 0) {
  throw new Error(`not a block number: ${block}`);
}

const timestamp = Number(run.timestamp);
if (!Number.isFinite(timestamp)) throw new Error(`not a timestamp: ${run.timestamp}`);
const deployedAt = new Date(timestamp).toISOString();

const cashierAddress = cashierArg === null ? nestedCashier.contractAddress : cashierArg;
address(cashierAddress, "cashier");

const artifacts = {
  factory: {
    role: "factory",
    kind: "contract",
    address: factory.contractAddress,
    addressFormat: "hex-20",
    codeHash: factoryCodeHash,
    hashKind: "keccak256",
    tx: tx(factory.hash),
  },
  cashier: {
    role: "cashier",
    kind: "contract",
    address: cashierAddress,
    addressFormat: "hex-20",
    tx: tx(factory.hash),
  },
  registry: {
    role: "registry",
    kind: "contract",
    address: registry.contractAddress,
    addressFormat: "hex-20",
    tx: tx(registry.hash),
  },
  implementation: {
    role: "implementation",
    kind: "contract",
    address: implementation,
    addressFormat: "hex-20",
    codeHash: implementationCodeHash,
    hashKind: "keccak256",
    tx: tx(factory.hash),
  },
};

const manifest = {
  schema: 2,
  vm: "evm",
  network,
  caip2,
  chainRef,
  status: "live",
  release: {
    tag,
    commit,
    toolchain: compiler,
    deployedAt,
  },
  anchor: {
    kind: "block",
    value: String(blockNumber),
  },
  artifacts,
  transactions: created.map((entry) => ({
    contract: entry.contractName,
    address: entry.contractAddress,
    tx: tx(entry.hash),
  })),
};

mkdirSync(dirname(out), { recursive: true });
writeFileSync(out, `${JSON.stringify(manifest, null, 2)}\n`);
console.log(`manifest written: ${out}`);
