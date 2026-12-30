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
// The broadcast file must be from this release and this network: its `chain` must equal the network's chain id in
// `tools/evm-networks.json` and its `commit` must match `--commit`. A stale file from an earlier run is refused
// before anything is written, so a testnet or mainnet record can never name another release's addresses.
//
// Usage:
//   node tools/deploy-manifest.mjs --run broadcast/Deploy.s.sol/421614/run-latest.json \
//     --network arbitrum-sepolia --tag contracts-testnet-2026.10.21 --commit <sha> --compiler 0.8.39 \
//     --implementation 0x... --codehash 0x... --cashier 0x... --factory-codehash 0x... --block 123 \
//     --out deployments/evm/arbitrum-sepolia.json
//
// A release that keeps the network's existing maker registry passes --registry-from <previous manifest>. The
// registry artifact then carries the previous address and its ORIGINAL deployment transaction, so a factory-only
// release does not make makers recreate their records. A registry CREATE in the current broadcast wins: that is
// the explicit replacement path.

import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { readReusableRegistry } from "./manifest-registry.mjs";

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
const registryFrom = optionalArg("registry-from");
const factoryArg = optionalArg("factory");
const factoryTxArg = optionalArg("factory-tx");
const registryArg = optionalArg("registry");
const registryTxArg = optionalArg("registry-tx");
const createxAddressArg = optionalArg("createx-address");
const createxDeployerArg = optionalArg("createx-deployer");
const factoryRawSaltArg = optionalArg("factory-raw-salt");
const factoryGuardedSaltArg = optionalArg("factory-guarded-salt");
const registryRawSaltArg = optionalArg("registry-raw-salt");
const registryGuardedSaltArg = optionalArg("registry-guarded-salt");
const out = arg("out");

const hashValue = (value, field) => hash(value, field);

if (!networkPattern.test(network)) throw new Error(`not a network slug: ${network}`);
if (!/^[0-9a-f]{7,40}$/.test(commit)) throw new Error(`not a commit: ${commit}`);
if (!tag.trim()) throw new Error("empty --tag");

const run = JSON.parse(readFileSync(runFile, "utf8"));
const networks = JSON.parse(readFileSync(new URL("./evm-networks.json", import.meta.url), "utf8"));
const expectedChain = Number(networks[network] && networks[network].chainId);
if (!Number.isSafeInteger(expectedChain) || expectedChain <= 0) {
  throw new Error(`network ${network} is not in tools/evm-networks.json`);
}
const runChain = Number(run.chain);
if (!Number.isSafeInteger(runChain) || runChain <= 0) throw new Error(`not a chain id: ${run.chain}`);
if (runChain !== expectedChain) {
  throw new Error(`broadcast file chain ${run.chain} does not match network ${network} (expected chain ${expectedChain})`);
}
const runCommit = String(run.commit || "").toLowerCase();
if (!/^[0-9a-f]{7,40}$/.test(runCommit)) {
  throw new Error(`broadcast file has no commit: ${JSON.stringify(run.commit)}`);
}
const wantedCommit = commit.toLowerCase();
if (!(runCommit.startsWith(wantedCommit) || wantedCommit.startsWith(runCommit))) {
  throw new Error(`broadcast file commit ${runCommit} does not match --commit ${commit}`);
}
const chainId = runChain;
const caip2 = `eip155:${chainId}`;
const chainRef = String(chainId);

const created = (run.transactions || []).filter(
  (entry) => entry.transactionType === "CREATE" && entry.contractAddress,
);

const byName = new Map(created.map((entry) => [entry.contractName, entry]));
let factoryAddress;
let factoryTx;
let nestedCashier = byName.get("NinseiFeeVault");
let createdRegistry = byName.get("NinseiMakerRegistry");

if (factoryArg !== null) {
  // CREATE2 through CreateX: the factory and registry are not top-level CREATE entries in the broadcast file.
  // The operator script passes the verified addresses, CreateX transaction hashes and salts explicitly.
  factoryAddress = address(factoryArg, "factory");
  if (factoryTxArg === null) throw new Error("--factory-tx is required with --factory");
  factoryTx = tx(factoryTxArg);
} else {
  const factory = byName.get("NinseiEscrowFactory");
  if (!factory) throw new Error("the broadcast file has no NinseiEscrowFactory");
  factoryAddress = address(factory.contractAddress, "factory");
  factoryTx = tx(factory.hash);
}
if (cashierArg === null && !nestedCashier) throw new Error("the broadcast file has no NinseiFeeVault");

let registryAddress;
let registryTx;
let registryDeployed = false;
if (registryArg !== null) {
  registryAddress = address(registryArg, "registry");
  if (registryTxArg === null) throw new Error("--registry-tx is required with --registry");
  registryTx = tx(registryTxArg);
  registryDeployed = true;
} else if (createdRegistry) {
  registryAddress = address(createdRegistry.contractAddress, "registry");
  registryTx = tx(createdRegistry.hash);
  registryDeployed = true;
} else if (registryFrom !== null) {
  const reused = readReusableRegistry(registryFrom, { network, chainId });
  registryAddress = reused.address;
  registryTx = reused.tx;
} else {
  throw new Error("the broadcast file has no NinseiMakerRegistry; pass --registry-from an existing manifest");
}

const receipts = Array.isArray(run.receipts) ? run.receipts : [];
const receipt = receipts.find(
  (entry) => String(entry.transactionHash || "").toLowerCase() === String(factoryTx.value || "").toLowerCase(),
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
    address: factoryAddress,
    addressFormat: "hex-20",
    codeHash: factoryCodeHash,
    hashKind: "keccak256",
    tx: factoryTx,
  },
  cashier: {
    role: "cashier",
    kind: "contract",
    address: cashierAddress,
    addressFormat: "hex-20",
    tx: factoryTx,
  },
  registry: {
    role: "registry",
    kind: "contract",
    address: registryAddress,
    addressFormat: "hex-20",
    tx: registryTx,
  },
  implementation: {
    role: "implementation",
    kind: "contract",
    address: implementation,
    addressFormat: "hex-20",
    codeHash: implementationCodeHash,
    hashKind: "keccak256",
    tx: factoryTx,
  },
};

let createx;
if (
  createxAddressArg !== null || createxDeployerArg !== null || factoryRawSaltArg !== null
  || factoryGuardedSaltArg !== null || registryRawSaltArg !== null || registryGuardedSaltArg !== null
) {
  if (
    createxAddressArg === null || createxDeployerArg === null || factoryRawSaltArg === null
    || factoryGuardedSaltArg === null
  ) {
    throw new Error("createx block needs --createx-address, --createx-deployer, --factory-raw-salt and --factory-guarded-salt");
  }
  const contracts = {
    factory: {
      rawSalt: hashValue(factoryRawSaltArg, "createx.factory.rawSalt"),
      guardedSalt: hashValue(factoryGuardedSaltArg, "createx.factory.guardedSalt"),
    },
  };
  if (registryDeployed) {
    if (registryRawSaltArg === null || registryGuardedSaltArg === null) {
      throw new Error("createx block needs --registry-raw-salt and --registry-guarded-salt for a deployed registry");
    }
    contracts.registry = {
      rawSalt: hashValue(registryRawSaltArg, "createx.registry.rawSalt"),
      guardedSalt: hashValue(registryGuardedSaltArg, "createx.registry.guardedSalt"),
    };
  }
  createx = {
    address: address(createxAddressArg, "createx.address"),
    deployer: address(createxDeployerArg, "createx.deployer"),
    contracts,
  };
}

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
  ...(createx ? { createx } : {}),
  transactions: factoryArg !== null
    ? [
      { contract: "NinseiEscrowFactory", address: factoryAddress, tx: factoryTx },
      ...(registryDeployed ? [{ contract: "NinseiMakerRegistry", address: registryAddress, tx: registryTx }] : []),
    ]
    : created.map((entry) => ({
      contract: entry.contractName,
      address: entry.contractAddress,
      tx: tx(entry.hash),
    })),
};

mkdirSync(dirname(out), { recursive: true });
writeFileSync(out, `${JSON.stringify(manifest, null, 2)}\n`);
console.log(`manifest written: ${out}`);
