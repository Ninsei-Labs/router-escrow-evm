# Source fingerprint

`fingerprint/` pins the exact bytes of the ported sources.

| file | what it lists | canonical digest |
|---|---|---|
| `sources.txt` | every `.sol` file | `ddfc918fb4dca7ce...` (16 entries) |
| `support.txt` | `foundry.toml`, `README.md`, `.gitignore` | `68ed2d0c6ac7058c...` (3 entries) |

One entry per line: `<path> <git blob id>`, sorted by path. The canonical digest is the sha256 of
those lines joined with `\n` and no trailing newline, so `sources.txt`'s own bytes are exactly what
is hashed. `tools/check-fingerprint.mjs` verifies every entry (`git hash-object` equality, computed
here without git) and recomputes both digests; CI runs it on every push and pull request with
`--teeth`, which also proves the guard reddens on a flipped byte, a deleted file and an unlisted
source.

## Why the paths say `mvp/contracts/`

The sources are a byte-for-byte copy of `mvp/contracts/**` in the source repository, where they still
live as a mirror; that repository is not named here. The entries carry the path the source has THERE,
because that is the identity the initial transfer recorded (`a8437b2cce574825...` was the digest
computed over `mvp/contracts/**` by this same rule at that point). This repository holds the same files
with the `mvp/contracts/` wrapper removed, so the guard resolves an entry by stripping that prefix.
The digest pinned in `tools/check-fingerprint.mjs` follows this tree's own `sources.txt`.

## What it protects

The escrow bytecode derives from these files, and every predicted order address and every `termsHash`
commitment derives from that bytecode. A single changed byte moves all of them. Changing a source is
therefore allowed only together with a conscious update of `sources.txt`/`support.txt` and the two
digests in `tools/check-fingerprint.mjs` - which is the point: the change has to be seen and stated.
