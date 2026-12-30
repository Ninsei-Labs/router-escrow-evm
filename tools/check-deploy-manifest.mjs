// Check the deployment manifests before a release changes what every client trusts.
//
// The manifest is VM-neutral: the envelope carries `vm`, `caip2`, `chainRef`, `anchor` and `artifacts`. Only the EVM
// variant exists today; this check refuses an unknown VM instead of guessing what its fields mean. A future VM adds
// its own validator and artifacts, not a second top-level schema.
//
// Run:  node tools/check-deploy-manifest.mjs
//       node tools/check-deploy-manifest.mjs --teeth
import { readFileSync, readdirSync, statSync } from "node:fs";
import { join, dirname, relative } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const DEPLOYMENTS = join(ROOT, "deployments");

const addressPattern = /^0x[0-9a-fA-F]{40}$/;
const hashPattern = /^0x[0-9a-fA-F]{64}$/;
const networkPattern = /^[a-z0-9][a-z0-9-]*$/;
const commitPattern = /^[0-9a-f]{7,40}$/;
const positiveInteger = /^[1-9][0-9]*$/;

const REQUIRED_ARTIFACTS = ["factory", "cashier", "registry", "implementation"];
const REPORT = [];

function note(ok, name, detail = "") {
  REPORT.push({ ok, name, detail });
}

function validate(manifest, label, file) {
  const problems = [];
  const fail = (message) => problems.push(message);

  if (!manifest || typeof manifest !== "object" || Array.isArray(manifest)) {
    return ["manifest is not an object"];
  }
  if (manifest.schema !== 2) fail(`schema is ${JSON.stringify(manifest.schema)}, expected 2`);
  if (manifest.vm !== "evm") fail(`vm is ${JSON.stringify(manifest.vm)}, this checker supports evm only`);
  if (typeof manifest.network !== "string" || !networkPattern.test(manifest.network)) {
    fail(`network is not a slug: ${JSON.stringify(manifest.network)}`);
  }
  if (typeof manifest.chainRef !== "string" || !positiveInteger.test(manifest.chainRef)) {
    fail(`chainRef is not a positive decimal string: ${JSON.stringify(manifest.chainRef)}`);
  }
  if (manifest.caip2 !== `eip155:${manifest.chainRef}`) {
    fail(`caip2 ${JSON.stringify(manifest.caip2)} does not match chainRef ${JSON.stringify(manifest.chainRef)}`);
  }
  if (!["live", "simulated", "retired"].includes(manifest.status)) {
    fail(`status is ${JSON.stringify(manifest.status)}`);
  }

  const release = manifest.release;
  if (!release || typeof release !== "object" || Array.isArray(release)) {
    fail("release is missing");
  } else {
    if (typeof release.tag !== "string" || !release.tag.trim()) fail("release.tag is empty");
    if (typeof release.commit !== "string" || !commitPattern.test(release.commit)) {
      fail(`release.commit is not a commit: ${JSON.stringify(release.commit)}`);
    }
    if (typeof release.toolchain !== "string" || !release.toolchain.trim()) fail("release.toolchain is empty");
    if (typeof release.deployedAt !== "string" || Number.isNaN(Date.parse(release.deployedAt))) {
      fail(`release.deployedAt is not a date: ${JSON.stringify(release.deployedAt)}`);
    }
  }

  const anchor = manifest.anchor;
  if (!anchor || typeof anchor !== "object" || Array.isArray(anchor)) {
    fail("anchor is missing");
  } else {
    if (anchor.kind !== "block") fail(`anchor.kind is ${JSON.stringify(anchor.kind)}, expected block for evm`);
    if (typeof anchor.value !== "string" || !positiveInteger.test(anchor.value)) {
      fail(`anchor.value is not a positive decimal string: ${JSON.stringify(anchor.value)}`);
    }
  }

  const artifacts = manifest.artifacts;
  if (!artifacts || typeof artifacts !== "object" || Array.isArray(artifacts)) {
    fail("artifacts is missing");
  } else {
    const roles = Object.keys(artifacts).sort();
    const missing = REQUIRED_ARTIFACTS.filter((role) => !roles.includes(role));
    const unknown = roles.filter((role) => !REQUIRED_ARTIFACTS.includes(role));
    if (missing.length) fail(`artifacts missing: ${missing.join(", ")}`);
    if (unknown.length) fail(`artifacts unknown roles: ${unknown.join(", ")}`);

    for (const role of REQUIRED_ARTIFACTS) {
      const artifact = artifacts[role];
      if (!artifact || typeof artifact !== "object" || Array.isArray(artifact)) {
        fail(`artifacts.${role} is missing`);
        continue;
      }
      if (artifact.role !== role) fail(`artifacts.${role}.role is ${JSON.stringify(artifact.role)}`);
      if (artifact.kind !== "contract") fail(`artifacts.${role}.kind is ${JSON.stringify(artifact.kind)}`);
      if (artifact.addressFormat !== "hex-20") {
        fail(`artifacts.${role}.addressFormat is ${JSON.stringify(artifact.addressFormat)}`);
      }
      if (typeof artifact.address !== "string" || !addressPattern.test(artifact.address)) {
        fail(`artifacts.${role}.address is not a 20-byte EVM address: ${JSON.stringify(artifact.address)}`);
      }
      if (!artifact.tx || artifact.tx.kind !== "hash" || typeof artifact.tx.value !== "string" ||
          !hashPattern.test(artifact.tx.value)) {
        fail(`artifacts.${role}.tx is not a typed hash reference`);
      }
      if (role === "factory" || role === "implementation") {
        if (typeof artifact.codeHash !== "string" || !hashPattern.test(artifact.codeHash)) {
          fail(`artifacts.${role}.codeHash is not a 32-byte hash: ${JSON.stringify(artifact.codeHash)}`);
        }
        if (artifact.hashKind !== "keccak256") {
          fail(`artifacts.${role}.hashKind is ${JSON.stringify(artifact.hashKind)}`);
        }
      }
    }
  }

  if (!Array.isArray(manifest.transactions) || manifest.transactions.length === 0) {
    fail("transactions is empty");
  } else {
    for (const [index, entry] of manifest.transactions.entries()) {
      if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
        fail(`transactions[${index}] is not an object`);
        continue;
      }
      if (typeof entry.contract !== "string" || !entry.contract.trim()) fail(`transactions[${index}].contract is empty`);
      if (typeof entry.address !== "string" || !addressPattern.test(entry.address)) {
        fail(`transactions[${index}].address is not a 20-byte EVM address`);
      }
      if (!entry.tx || entry.tx.kind !== "hash" || typeof entry.tx.value !== "string" ||
          !hashPattern.test(entry.tx.value)) {
        fail(`transactions[${index}].tx is not a typed hash reference`);
      }
    }
    const factoryTx = artifacts && artifacts.factory && artifacts.factory.tx && artifacts.factory.tx.value;
    if (factoryTx && !manifest.transactions.some((entry) => entry.tx && entry.tx.value === factoryTx)) {
      fail("artifacts.factory.tx is not present in transactions");
    }
  }

  if (manifest.network && manifest.vm) {
    const expected = `deployments/${manifest.vm}/${manifest.network}.json`;
    if (relative(ROOT, file).replaceAll("\\", "/") !== expected) {
      fail(`path is ${relative(ROOT, file).replaceAll("\\", "/")}, expected ${expected}`);
    }
  }

  if (manifest.createx !== undefined) {
    const createx = manifest.createx;
    if (!createx || typeof createx !== "object" || Array.isArray(createx)) {
      fail("createx is not an object");
    } else {
      for (const field of ["address", "deployer"]) {
        if (typeof createx[field] !== "string" || !addressPattern.test(createx[field])) {
          fail(`createx.${field} is not a 20-byte EVM address: ${JSON.stringify(createx[field])}`);
        }
      }
      const contracts = createx.contracts;
      if (!contracts || typeof contracts !== "object" || Array.isArray(contracts)) {
        fail("createx.contracts is missing");
      } else {
        const allowed = ["factory", "registry"];
        const unknown = Object.keys(contracts).filter((name) => !allowed.includes(name));
        if (unknown.length) fail(`createx.contracts unknown names: ${unknown.join(", ")}`);
        if (!contracts.factory) fail("createx.contracts.factory is missing");
        for (const name of Object.keys(contracts)) {
          const entry = contracts[name];
          if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
            fail(`createx.contracts.${name} is not an object`);
            continue;
          }
          for (const salt of ["rawSalt", "guardedSalt"]) {
            if (typeof entry[salt] !== "string" || !hashPattern.test(entry[salt])) {
              fail(`createx.contracts.${name}.${salt} is not a 32-byte hash: ${JSON.stringify(entry[salt])}`);
            }
          }
        }
      }
    }
  }

  if (manifest.status === "live" && artifacts && Object.values(artifacts).some((a) => !a || !a.address)) {
    fail("a live manifest has an artifact without an address");
  }

  return problems.map((problem) => `${label}: ${problem}`);
}

function filesUnder(dir, out = []) {
  for (const name of readdirSync(dir)) {
    const p = join(dir, name);
    if (statSync(p).isDirectory()) {
      if (name !== "archive") filesUnder(p, out);
    } else if (name.endsWith(".json")) {
      out.push(p);
    }
  }
  return out;
}

const files = filesUnder(DEPLOYMENTS).sort();
if (files.length === 0) {
  note(false, "deployments", "no manifest found");
} else {
  for (const file of files) {
    let manifest;
    try {
      manifest = JSON.parse(readFileSync(file, "utf8"));
    } catch (error) {
      note(false, relative(ROOT, file), `invalid JSON: ${error.message}`);
      continue;
    }
    const problems = validate(manifest, relative(ROOT, file).replaceAll("\\", "/"), file);
    note(problems.length === 0, relative(ROOT, file).replaceAll("\\", "/"), problems.join(" | "));
  }
}

if (process.argv.includes("--teeth")) {
  const sampleFile = files[0];
  if (!sampleFile) {
    note(false, "teeth", "no manifest to mutate");
  } else {
    const sample = JSON.parse(readFileSync(sampleFile, "utf8"));
    const cases = [
      ["missing anchor", (m) => { delete m.anchor; }, "anchor is missing"],
      ["wrong caip2", (m) => { m.caip2 = "eip155:1"; }, "caip2"],
      ["missing factory code hash", (m) => { delete m.artifacts.factory.codeHash; },
        "artifacts.factory.codeHash is not a 32-byte hash"],
      ["untyped transaction", (m) => { m.artifacts.factory.tx = "0xdeadbeef"; },
        "artifacts.factory.tx is not a typed hash reference"],
      ["wrong path network", (m) => { m.network = "other-network"; }, "expected deployments/evm/other-network.json"],
      ["bad createx salt", (m) => {
        m.createx = { address: m.artifacts.factory.address, deployer: m.artifacts.factory.address,
          contracts: { factory: { rawSalt: "0xdeadbeef", guardedSalt: m.artifacts.factory.codeHash } } };
      }, "createx.contracts.factory.rawSalt"],
    ];
    for (const [name, mutate, expected] of cases) {
      const copy = structuredClone(sample);
      mutate(copy);
      const problems = validate(copy, name, sampleFile);
      const matched = problems.some((problem) => problem.includes(expected));
      note(matched, `teeth: ${name}`, problems.slice(0, 2).join(" | "));
    }
  }
}

for (const row of REPORT) {
  console.log(`  ${row.ok ? "ok  " : "FAIL"}  ${row.name}${row.detail ? `\n        ${row.detail}` : ""}`);
}
const failed = REPORT.filter((row) => !row.ok);
console.log("");
console.log(failed.length ? `FAILED: ${failed.length} (passed ${REPORT.length - failed.length})` : `deployment manifests: ${REPORT.length} checks passed.`);
process.exit(failed.length ? 1 : 0);
