# Read and verify the address record

## What counts as success

1. A release is deployed from a commit on `main` and recorded in `deployments/evm/<network>.json` (see [deployment manifests](../deployments/README.md)).
2. The manifest carries the tag, commit, compiler, factory, cashier, registry, implementation, implementation
   code hash, factory code hash and the factory block. `factory.cashier()` is read from the chain because the vault is
   created inside the factory's constructor.
3. A deployment is declared successful only after the address manifest is merged and the factory's `cashier()`,
   `implementation()` and `implementationCodeHash()` match the manifest. A client checks the same three values.

## Release identity

The manifest carries the tag, commit, compiler, factory, cashier, registry, implementation, implementation code
hash, factory code hash, factory block and typed transaction references. It is the source of truth for the node and
the clients; addresses are not copied by hand.

See [contract release checks](releases.md) and [manifest integrity checks](manifest-checks.md).

## What is next

Planned work is in [this repository's issues](https://github.com/Ninsei-Labs/router-escrow-evm/issues). The addresses in force
are in `deployments/evm/<network>.json`, those of earlier releases in `deployments/archive`.
