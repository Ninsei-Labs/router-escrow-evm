# Working on the Ninsei escrow contracts

Rules for every agent and every person who changes this repository.

## House rules

The organisation's rules, in full in
[CONTRIBUTING.md](https://github.com/Ninsei-Labs/.github/blob/main/CONTRIBUTING.md). The `house-rules`
workflow checks the commit form and the attribution lines on every pull request and push to `main`; the rest
is kept by whoever writes and reviews a change.

- Commit subject and pull request title: `type(scope): summary`, at most 72 characters. Type: feat, fix,
  docs, test, refactor, perf, build, ci, style, chore or revert. Scope: the contract or tool changed
  (`escrow`, `factory`, `quote`, `registry`, `vault`, `fingerprint`), or none when the change spans many.
  The summary says what the change does, starts lowercase and has no full stop. The body says why and how it
  was checked.
- One commit is one logical change; work-in-progress and fixup commits are squashed into it before merging.
- No tool attribution lines (`Co-authored-by:`, "Generated with") in commits or pull requests.
- No secrets and no real wallet or account addresses, keys or tokens. Tests use made-up values.
- Code, commits and pull requests describe the change, not the conversation behind it.

## Tests

Tests follow docs/TESTING.md, the organisation's test standard, kept in sync from Ninsei-Labs/.github. Read
it before writing or changing a test.

@docs/TESTING.md

## Source fingerprint

- **Always refresh `sources` in the same change.** Any edit to a `.sol` file, or to a support file
  (`README.md`, `foundry.toml`, `.gitignore`), must update the matching entries in
  `fingerprint/sources.txt` or `fingerprint/support.txt` **and** the two digests in
  `tools/check-fingerprint.mjs` in the same commit. A green `forge test` without a refreshed
  fingerprint is not a complete change.
- A new, renamed or deleted `.sol` must be added to or removed from `sources.txt`; never leave the
  listing to the next pull request.
- Do not edit a digest by hand and leave blob ids stale. Run
  `node tools/check-fingerprint.mjs --teeth`: it prints the exact recorded and on-disk blob ids and
  proves the guard reddens on a flipped byte, a missing file and an unlisted source.
- `fingerprint/README.md` records the current digest prefixes and entry counts; update it with the
  listings so the document cannot describe an older tree.

## Release audit

Before a mainnet release, and after any change to a money path, run the manual process in
[`SECURITY-AUDIT.md`](SECURITY-AUDIT.md). The CI gates remain the blocking layer; the audit is the
independent human pass, and its report and PoCs stay outside the repository.

