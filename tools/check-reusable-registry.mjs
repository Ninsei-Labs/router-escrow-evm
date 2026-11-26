// Preflight the registry that a factory-only release is about to keep.
//
// Usage: node tools/check-reusable-registry.mjs <manifest> <network> <chain-id>
// It reads the same validator as the manifest writer, so the release cannot spend gas on a manifest that the
// writer would reject after the broadcast.

import { readReusableRegistry } from "./manifest-registry.mjs";

const [manifestPath, network, rawChainId] = process.argv.slice(2);
if (!manifestPath || !network || !rawChainId) {
  console.error("usage: check-reusable-registry.mjs <manifest> <network> <chain-id>");
  process.exit(2);
}

const chainId = Number(rawChainId);
try {
  const registry = readReusableRegistry(manifestPath, { network, chainId });
  console.log(`reusable registry: ${registry.address}`);
} catch (error) {
  console.error(`::error::${error.message}`);
  process.exit(1);
}
