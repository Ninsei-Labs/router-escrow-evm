// Read the maker registry a factory-only release should keep.
//
// One shape validates the registry in every place that can consume it: the release preflight in deploy.yml, the
// manifest writer after the broadcast, and any local replacement run. A manifest from another network or chain is
// refused here instead of being copied into a trusted pin set.

import { readFileSync } from "node:fs";

const ADDRESS = /^0x[0-9a-fA-F]{40}$/;
const HASH = /^0x[0-9a-fA-F]{64}$/;

function fail(message) {
  throw new Error(message);
}

export function readReusableRegistry(manifestPath, expected) {
  const { network, chainId } = expected || {};
  if (typeof network !== "string" || !network) fail("reusable registry: network is required");
  if (!Number.isSafeInteger(chainId) || chainId <= 0) fail("reusable registry: a positive chain id is required");

  let manifest;
  try {
    manifest = JSON.parse(readFileSync(manifestPath, "utf8"));
  } catch (error) {
    fail(`reusable registry: cannot read ${manifestPath}: ${error.message}`);
  }
  if (!manifest || typeof manifest !== "object" || Array.isArray(manifest)) {
    fail(`${manifestPath}: manifest is not an object`);
  }

  if (manifest.schema !== 2) fail(`${manifestPath}: schema is not 2`);
  if (manifest.vm !== "evm") fail(`${manifestPath}: vm is not evm`);
  if (manifest.network !== network) {
    fail(`${manifestPath}: network ${JSON.stringify(manifest.network)} is not ${JSON.stringify(network)}`);
  }
  if (String(manifest.chainRef) !== String(chainId) || manifest.caip2 !== `eip155:${chainId}`) {
    fail(`${manifestPath}: chain ${JSON.stringify(manifest.chainRef)} / ${JSON.stringify(manifest.caip2)} is not ${chainId}`);
  }

  const registry = manifest.artifacts && manifest.artifacts.registry;
  if (!registry || registry.role !== "registry" || registry.kind !== "contract") {
    fail(`${manifestPath}: has no registry artifact`);
  }
  if (registry.addressFormat !== "hex-20" || !ADDRESS.test(registry.address || "")) {
    fail(`${manifestPath}: registry address is not a 20-byte EVM address`);
  }
  if (!registry.tx || registry.tx.kind !== "hash" || !HASH.test(registry.tx.value || "")) {
    fail(`${manifestPath}: registry tx is not a typed hash reference`);
  }

  return { address: registry.address, tx: { kind: "hash", value: registry.tx.value } };
}
