# Security audit before a release

This is the manual audit process for a release candidate. It is **not** a pull-request gate and does not replace the
deterministic checks in `.github/workflows/ci.yml` and `.github/workflows/security.yml`. Those checks are the
blocking layer; this pass is the review that looks for bugs the tools cannot name. People or AI agents may do it.

Run it for every mainnet release and after any change to a money path. For a testnet release, the release owner may
scope it down, but a change to claim, refund, decline, fee, tip or initialization makes the full pass the default.

## Roles

| Role | Responsibility |
|---|---|
| Map owner | Freezes the commit and writes the system map; does not alone decide that a finding is false |
| Reviewer A | Hunts a subset of lanes independently |
| Reviewer B | Hunts a different subset independently; must not see A's findings until both lists are frozen |
| Skeptic | Tries to break every candidate finding, including the ones A and B agree on |
| Release owner | Accepts or rejects the residual risk and records the decision |

One person may hold several roles only when the repository has no second reviewer available. That exception is
written in the report; it is never implied, and it applies to people only.

An AI agent may be the map owner, a reviewer or the skeptic. When AI agents fill these roles, each agent fills one
role, starts without the others' context and gets only what this document gives that role. Reviewer A and Reviewer B
are different agents, and no agent both proposes and confirms a finding. The report names the actor for each role and
the model and version of each agent. The release owner is always a person.

## Inputs and outputs

Inputs:

- the exact commit SHA and a clean tree;
- `deployments/evm/<network>.json` for the release being considered;
- prior reports and accepted-risk notes for the same code;
- the current CI result for that commit.

Outputs, kept **outside** the repository:

- one system map;
- one findings table;
- one audit record: the actor for every role (person or agent), the model and version of each agent, and confirmation
  that each agent had a separate context;
- one Foundry PoC per Medium or higher finding;
- the release-owner decision.

Do not commit audit work directories, generated PoCs or raw reports to this repository.

## 1. Freeze the tree and run the deterministic gates

Record the commit. Run and record:

```bash
forge test
forge lint --severity high
forge fmt --check
node tools/check-fingerprint.mjs --teeth
node tools/check-deploy-manifest.mjs --teeth
node tools/evm-network.mjs check
```

The CI run for the same commit must also be green, including Slither, Semgrep, Solhint and the bounded Echidna/Medusa
campaign. If a gate is red, stop: the manual pass would be reading an unknown tree.

Say what each tool actually read. A green Slither job does not mean the fuzz harness was analysed; a green
Foundry suite does not mean the deploy manifest is complete.

## 2. Build the system map

Write one map before opening a lane. It must be specific enough that a reviewer can point to a missing entry.

| Section | Contents |
|---|---|
| Components | Every contract, its role, who deploys it and who owns it (or `ownerless`) |
| Entry points | Every external/public state-changing function and its caller class |
| State | State variables, where each is written, and which entry point writes it |
| Value flow | Every ETH or token movement, the sender, the recipient and the condition |
| External calls | Every call to another contract, including token calls and low-level calls |
| Trust boundaries | Factory → clone, cashier, registry, implementation code hash, signed quote fields |
| Invariants | What must remain true after every action; include conservation and one-shot rules |
| Audit units | Stable IDs such as `ESCROW-CLAIM-01` for each path a lane must inspect |
| Out of scope | Files or behaviours deliberately excluded, with a reason |

The map is a claim about the code, not a copy of the README. If a comment and the code disagree, record the
disagreement as a candidate finding.

## 3. Hunt in independent lanes

Each lane reads the map and the source; it does not read another lane's candidate list. Split the lanes between
reviewers so the same reviewer or agent does not both propose and confirm a finding.

| Lane | What it looks for in Ninsei |
|---|---|
| State machine | claim/refund/decline/rescue ordering, double close, replay after restart, one-shot initialization |
| Deadlines | `readyBy`, `t1`, the dead zone, chain time versus local time, a boundary exactly at the deadline |
| Accounting | deposit, fee, claim tip, cashier credit, ETH conservation, surplus rescue, rounding |
| Signatures | every quote field in the digest, chain/factory/registry binding, `v`/low-s, delegation, revocation |
| Trust boundaries | factory/clone shape, implementation code hash, cashier and registry substitution, signed versus read values |
| External calls | ETH recipients that revert or re-enter, token rescue, short return data, failed transfers |
| Economic | fee/tip splits in both directions, forced ETH, gas griefing, an action the maker can make unprofitable |
| Adversarial cross-contract | paths where the factory, cashier, registry, a token or a second order enables the attack |

Adapt the lanes to the actual change. A token/oracle lane is relevant when a token or price source is in scope; it
must not be invented just to fill the table.

A candidate finding must carry:

- `lane`, `audit_unit`, `severity`, `confidence`;
- `file:line` for every step of the claimed path;
- the guards and state writes that the path crosses;
- the concrete attack sequence and the broken invariant;
- what would make the finding false.

Do not use an external precedent as the starting point. First establish a local anchor in this code, then use prior
art only to corroborate or weaken it.

## 4. Challenge every candidate

Every candidate goes through the same challenge before it reaches the report. Answer each dimension with evidence,
not a feeling:

1. **Guards.** Which `require`, custom error, modifier or branch blocks the sequence?
2. **Reentrancy.** Is there a state write before an external call? Does a recipient callback reach a second close?
3. **Access.** Can the claimed attacker actually call each step? A privileged role is not a free dismissal: an
   honest admin action can still enable an unprivileged exploit.
4. **By design.** Is the behaviour documented? Is it a safe design, a documented risky tradeoff, or undocumented?
5. **Economics.** What capital and gas does the attack need, and what does it gain? A cost above the yield may
   lower confidence, but it does not erase a correctness bug.
6. **Dry run.** Execute the path with concrete values: arithmetic, rounding, overflow and the exact payout.

A partial mitigation **degrades** confidence; it does not dismiss the finding by itself. A full guard can invalidate
it, but the report must still name the guard and its code reference.

## 5. Independent challenge pass

The skeptic receives the candidate and the first challenge, not the author's conclusion. The skeptic's task is
inversion: find the concrete reason the attack cannot work, or confirm that it can.

- A dismissal needs code references, not "looks safe".
- A confirmation needs the same evidence standard as the original finding.
- If the first challenge says "invalid" and the skeptic says "valid", the conflict is resolved by a PoC, not by
  seniority or by counting opinions.
- If neither side can produce a PoC, the finding stays `confirmed_unproven` or `candidate`; it does not become
  `fixed`.

## 6. Prove Medium and higher

For every Medium or higher finding, write a minimal Foundry test outside the repository:

- `setUp()` deploys the real contracts or a pinned fork and records the baseline;
- one `test_` performs the attack and asserts the impact with `assertEq`/`assertGt`;
- the header states the claim, the attack steps and the expected result;
- the test is run with the exact commit and the output is kept.

Run it with:

```bash
forge test --match-path <path-to-poc> -vvv
```

A passing test confirms the finding. A reverting test is recorded as a failed PoC and the finding is downgraded or
closed with the revert as evidence. "Not expressible in Foundry" is a named limitation, not a confirmation.

A PoC is never merged into the main test tree as a regression before the fix. After the fix, the same scenario
becomes a regression test that fails on the old code and passes on the fixed code.

## 7. Deduplicate and classify

Deduplicate by the cause, not by wording:

```text
(contract, function, state variables, invariant, fix shape)
```

Two findings with the same root cause and the same fix shape are one row. Two findings with the same root cause but
different fixes are separate, because the fix must be reviewed twice.

Every row has one status:

| Status | Meaning |
|---|---|
| `proved` | Confirmed with a passing PoC |
| `confirmed_unproven` | Strong code evidence, but no executable PoC |
| `candidate` | Plausible, not yet challenged to a conclusion |
| `design_tradeoff` | Intentional behaviour with accepted risk; documented, not hidden |
| `discarded` | Rejected, with the exact guard or reason and code references |

The report has five sections in this order:

1. proved findings;
2. confirmed but unproven;
3. candidates;
4. design tradeoffs;
5. discarded findings and why.

Add a static-analysis and fuzz-coverage summary at the end: what each tool read, what it skipped, and which money
paths were not exercised. Do not reduce the report to "no failures".

The audit record accompanies the report. It names the actor for every role, the model and version of each agent, and
how the separate contexts were maintained.

## 8. Checkpoints for a long pass

After each phase, write a small JSON or Markdown checkpoint outside the repository:

- commit SHA and phase;
- map version;
- candidate IDs and statuses;
- PoC paths and run results;
- open questions.

A resumed pass reloads the checkpoint instead of starting over. Checkpoints never contain private keys, wallet
seeds, recovery phrases or production RPC credentials.

## Boundaries

- The deterministic CI gates remain the only automatic release gate. This process is not a substitute for them.
- An AI agent may review; it never deploys, signs, publishes a release or accepts a risk. Do not add an MCP server or a
  third-party audit orchestrator to the release process.
- Do not copy third-party audit prompts or checklists without a compatible licence and attribution; this document
  is written for this repository.
- Do not send private source, keys or findings to an external service without an explicit owner decision. A hosted AI
  model is an external service: the release owner records the chosen provider and environment and the data the agent
  may receive before it starts. Agents never receive keys, wallet seeds or production RPC credentials.
- A green CI result is evidence about the checks that ran, not evidence that the code has no security bug.

## Release-owner checklist

- [ ] commit frozen and tree clean;
- [ ] deterministic gates green and their scope recorded;
- [ ] system map complete;
- [ ] every lane covered by a named reviewer;
- [ ] audit record names the actor for every role, the model and version of each agent, and confirms separate contexts;
- [ ] every candidate challenged on the six dimensions;
- [ ] independent skeptic pass completed;
- [ ] Medium+ findings have a PoC or are explicitly `confirmed_unproven`;
- [ ] design tradeoffs documented;
- [ ] report and PoCs stored outside the repository;
- [ ] residual risk accepted in writing by the release owner.
