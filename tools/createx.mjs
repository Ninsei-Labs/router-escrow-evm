// CreateX deployment helpers shared by the operator script and the manifest checks.
//
// The canonical CreateX contract is at the same address on every target network. A permissioned salt has:
//   bytes 0..19  the deployer (msg.sender of the CreateX call)
//   byte 20      0x00 (no cross-chain redeploy protection)
//   bytes 21..31 bytes11(keccak256(abi.encodePacked(releaseId, contractName)))
// CreateX guards it as keccak256(abi.encode(deployer, rawSalt)). The CREATE2 address uses that guarded salt,
// the init-code hash and CreateX itself as the deployer.

import { existsSync } from "node:fs";
import { join } from "node:path";
import { spawnSync } from "node:child_process";

export const CREATEX_ADDRESS = "0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed";
export const CREATEX_RUNTIME_CODEHASH = "0xbd8a7ea8cfca7b4e5f5041d7d4b17bc317c5ce42cfbc42066a00cf26b43eb53f";
export const DEPLOY_CREATE2_SELECTOR = "0x26307668";

export function foundryBin(name) {
  const override = process.env[`${name.toUpperCase()}_BIN`];
  if (override && existsSync(override)) return override;
  const exe = process.platform === "win32" ? `${name}.exe` : name;
  const dir = process.env.FOUNDRY_DIR;
  if (dir && existsSync(join(dir, exe))) return join(dir, exe);
  return override || exe;
}

export function runNodeBin(name, args, { input, cwd, env } = {}) {
  const binary = foundryBin(name);
  const result = spawnSync(binary, args, { input, cwd, env: env || process.env, encoding: "utf8" });
  if (result.error) throw new Error(`${binary} could not run: ${result.error.message}`);
  if (result.status !== 0) {
    const detail = `${result.stdout || ""}${result.stderr || ""}`.trim().slice(-2000);
    throw new Error(`${binary} ${args.slice(0, 3).join(" ")} failed (exit ${result.status}): ${detail}`);
  }
  return result.stdout || "";
}

const hex = (bytes) => `0x${Buffer.from(bytes).toString("hex")}`;

export function keccakHex(data) {
  // cast accepts a 0x-prefixed byte string on stdin and hashes the bytes, not the ASCII spelling.
  const text = String(data).trim();
  const out = runNodeBin("cast", ["keccak"], { input: text.startsWith("0x") ? text : `0x${text}` }).trim();
  if (!/^0x[0-9a-f]{64}$/i.test(out)) throw new Error(`cast keccak returned ${out}`);
  return out.toLowerCase();
}

export function keccakUtf8(text) {
  return keccakHex(hex(Buffer.from(String(text), "utf8")));
}

export function padAddress(address) {
  const body = String(address).toLowerCase().replace(/^0x/, "");
  if (!/^[0-9a-f]{40}$/.test(body)) throw new Error(`not an address: ${address}`);
  return body.padStart(64, "0");
}

export function rawSalt(deployer, releaseId, contractName) {
  if (!releaseId) throw new Error("releaseId is empty");
  if (!contractName) throw new Error("contractName is empty");
  const tail = keccakUtf8(`${releaseId}${contractName}`).slice(2, 2 + 22);
  return `0x${String(deployer).toLowerCase().replace(/^0x/, "").padStart(40, "0")}${"00"}${tail}`;
}

export function guardedSalt(deployer, raw) {
  return keccakHex(`0x${padAddress(deployer)}${String(raw).toLowerCase().replace(/^0x/, "")}`);
}

export function create2Address(guard, initCodeHash) {
  const body = `ff${CREATEX_ADDRESS.toLowerCase().replace(/^0x/, "")}${String(guard).toLowerCase().replace(/^0x/, "")}${String(initCodeHash).toLowerCase().replace(/^0x/, "")}`;
  return `0x${keccakHex(`0x${body}`).slice(-40)}`;
}

export function creationCode(contractName, cwd = process.cwd()) {
  const out = runNodeBin("forge", ["inspect", contractName, "bytecode"], { cwd }).trim();
  if (!/^0x[0-9a-fA-F]+$/.test(out) || out === "0x") throw new Error(`forge inspect ${contractName} returned no bytecode`);
  return out;
}

export function predictCreateX({ deployer, releaseId, contractName, initCode }) {
  const raw = rawSalt(deployer, releaseId, contractName);
  const guarded = guardedSalt(deployer, raw);
  const initCodeHash = keccakHex(initCode);
  return { rawSalt: raw, guardedSalt: guarded, initCodeHash, address: create2Address(guarded, initCodeHash) };
}

/// @dev ABI encode `deployCreate2(bytes32,bytes)` for eth_estimateGas and event/tx diagnostics.
export function encodeDeployCreate2(rawSaltValue, initCode) {
  const salt = String(rawSaltValue).replace(/^0x/, "").padStart(64, "0");
  const code = String(initCode).replace(/^0x/, "");
  const length = (code.length / 2).toString(16).padStart(64, "0");
  const padded = code.padEnd(Math.ceil(code.length / 64) * 64, "0");
  return `${DEPLOY_CREATE2_SELECTOR}${salt}${(0x40).toString(16).padStart(64, "0")}${length}${padded}`;
}

export function eventTopics() {
  return {
    withSalt: keccakUtf8("ContractCreation(address,bytes32)"),
    legacy: keccakUtf8("ContractCreation(address)"),
  };
}
