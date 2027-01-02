# Manifest integrity checks

## Release signing

Every pull request that adds or changes a manifest under `deployments/evm/` must include its detached OpenPGP
signature: `deployments/evm/<network>.json.asc`. CI verifies every changed manifest against
[`release-key.asc`](../release-key.asc) and fails on a missing signature, a changed manifest byte, another key or
another subkey. The public key is the Ninsei Labs release key:

- primary key (certifies only): `4D24 EF9E 532B 003F A206  8AFC CE0C 637F E3AE F375`
- signing subkey: `1AF5 6ADE B1FE 01A3 772D  1ED3 E73A 48C7 5B9D 6AC4`

Check the key file directly with GnuPG:

    gpg --show-keys --with-subkey-fingerprints release-key.asc

After reviewing a manifest, sign its exact bytes with the signing subkey:

    gpg --import release-key.asc
    gpg --local-user 1AF56ADEB1FE01A3772D1ED3E73A48C75B9D6AC4! --detach-sign --armor \
      --output deployments/evm/arbitrum-sepolia.json.asc deployments/evm/arbitrum-sepolia.json

Verify it before opening the pull request:

    gpg --verify deployments/evm/arbitrum-sepolia.json.asc deployments/evm/arbitrum-sepolia.json

`gpg --verify` must report a good signature from the signing subkey. Any change to the manifest after signing
invalidates the signature; re-sign the exact file that is committed. A signature-only change is also verified
against the existing manifest. Every current manifest carries its detached signature.

A key rotation replaces `release-key.asc`, the two fingerprints in `tools/check-manifest-signature.mjs` and this
section in one reviewed pull request. The key file and verifier paths are listed in `.github/CODEOWNERS`.

See [the address record](manifests.md) and [releasing](releases.md#releasing).
