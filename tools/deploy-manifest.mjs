// Record a deployed release as a reviewable manifest.
//
// The input is Foundry's broadcast file, not the log text: it carries the chain id, the transaction hashes and every
// top-level CREATE. The implementation is read from the factory after deployment because it is created inside the
// factory's constructor and does not appear as a top-level transaction.
//
// Usage:
//   node tools/deploy-manifest.mjs --run broadcast/Deploy.s.sol/421614/run-latest.json \
//     --network arbitrum-sepolia --tag contracts-testnet-2026.10.21 --commit <sha> --compiler 0.8.38 \
//     --implementation 0x... --codehash 0x... --cashier 0x... --out deployments/421614.json

import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";

function arg(name) {
  const index = process.argv.indexOf(`--${name}`);
  if (index === -1 || index === process.argv.length - 1) {
    throw new Error(`missing --${name}`);
  }
  return process.argv[index + 1];
}

const addressPattern = /^0x[0-9a-fA-F]{40}$/;
const hashPattern = /^0x[0-9a-fA-F]{64}$/;

const runFile = arg("run");
const network = arg("network");
const tag = arg("tag");
const commit = arg("commit");
const compiler = arg("compiler");
const implementation = arg("implementation");
const codehash = arg("codehash");
// The factory deploys its fee vault inside the constructor, so the vault is not a top-level CREATE in the
// broadcast. The deploy workflow reads `cashier()` from the factory and passes it here.
const cashierArg = process.argv.includes("--cashier") ? arg("cashier") : null;
const out = arg("out");

if (!addressPattern.test(implementation)) throw new Error(`not an address: ${implementation}`);
if (!hashPattern.test(codehash)) throw new Error(`not a code hash: ${codehash}`);
if (!/^[0-9a-f]{7,40}$/.test(commit)) throw new Error(`not a commit: ${commit}`);

const run = JSON.parse(readFileSync(runFile, "utf8"));
const created = (run.transactions || []).filter(
  (entry) => entry.transactionType === "CREATE" && entry.contractAddress,
);

const byName = new Map(created.map((entry) => [entry.contractName, entry]));
const factory = byName.get("NinseiEscrowFactory");
const nestedCashier = byName.get("NinseiFeeVault");
const registry = byName.get("NinseiMakerRegistry");

if (!factory) throw new Error("the broadcast file has no NinseiEscrowFactory");
if (!addressPattern.test(factory.contractAddress)) throw new Error(`not an address: ${factory.contractAddress}`);
if (cashierArg !== null && !addressPattern.test(cashierArg)) throw new Error(`not an address: ${cashierArg}`);
if (cashierArg === null && !nestedCashier) throw new Error("the broadcast file has no NinseiFeeVault");
const cashierAddress = cashierArg === null ? nestedCashier.contractAddress : cashierArg;

const manifest = {
  schema: 1,
  network,
  chainId: Number(run.chain),
  tag,
  commit,
  compiler,
  deployedAt: new Date(Number(run.timestamp)).toISOString(),
  factory: { address: factory.contractAddress, transaction: factory.hash },
  cashier: { address: cashierAddress, transaction: factory.hash },
  registry: registry ? { address: registry.contractAddress, transaction: registry.hash } : null,
  implementation: { address: implementation, codehash },
  transactions: created.map((entry) => ({
    contract: entry.contractName,
    address: entry.contractAddress,
    transaction: entry.hash,
  })),
};

mkdirSync(dirname(out), { recursive: true });
writeFileSync(out, `${JSON.stringify(manifest, null, 2)}\n`);
console.log(`manifest written: ${out}`);
