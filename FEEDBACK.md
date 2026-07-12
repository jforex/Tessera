# KeeperHub — Onboarding Friction Log

Written while building **Tessera**, a multi-oracle parametric payout protocol, for the
Agents Onchain Hackathon. Everything below happened during a single session going from
zero to a live settlement transaction on Base mainnet.

Settlement tx: `0x580d5bb5cbb8b56f329b46f79d8a98e720e9d6fabdf7e9fc9542773e57c47f2f`

The build succeeded. These are the places it slowed down.

---

## 1. Workflow builder loses state on page refresh — no warning

**Severity:** high
**Category:** reproducible bug / UX

**Repro:**
1. Create a new workflow, add a Trigger and an Action node
2. Configure the Action (network, contract, ABI, function args)
3. Refresh the page *without* clicking the save icon

**Expected:** a "you have unsaved changes" prompt, or autosave.
**Actual:** silent loss of the node configuration.

I refreshed mid-build and got lucky — the workflow had been saved a moment earlier. If it
hadn't been, I would have lost a hand-pasted ABI and four configured fields.

**Suggested fix:** either autosave on node config change, or a `beforeunload` guard when
the graph is dirty. The save icon is visually quiet and easy to miss; nothing signals that
unsaved state exists.

---

## 2. "Select an action" reveals nothing until clicked

**Severity:** medium
**Category:** UX friction

A new Action node shows the placeholder text *"Select an action"* with no indication of
what is available. You have to click into it, then pick a Service, then discover what that
Service exposes.

For a first-time builder this is a guessing game. I did not know whether KeeperHub could
write arbitrary contract calls until I had clicked through `Web3` and read the list. That
capability — `Write Contract` — is the single most important thing the platform does for an
agent developer, and it is three clicks deep behind an unlabelled dropdown.

**Suggested fix:** show the Service categories inline on the node, or surface the top few
actions (`Read Contract`, `Write Contract`, `Transfer Native Token`) as quick-picks. The
generic `Web3` category is easy to skim past, because every other entry in that list is a
named protocol (Aave, Morpho, Pendle…) and `Web3` reads like a header rather than an option.

---

## 3. Templates in the gallery are read-only — none of them write onchain

**Severity:** medium
**Category:** documentation gap / onboarding

The starter templates (Aave Health Factor Monitor, Large Withdrawal Alert, Aave Governance
Proposal Alert) all follow the same shape: read state → condition → send a Discord/email
alert. None of them execute a transaction.

For a hackathon whose stated criterion is *"working transactions, not mockups"*, the
templates model the wrong thing. A new builder who starts from a template and adapts it will
produce a notifier, not an executor.

**Suggested fix:** ship one template that closes the loop — read → condition → **write** →
notify. Even something trivial (wrap a dust amount of ETH on a schedule) would teach the
shape of the thing. This would also make an excellent "your first onchain execution"
onboarding flow.

---

## 4. Gas sponsorship is a headline feature and it is not mentioned during setup

**Severity:** low
**Category:** documentation gap (positive surprise)

My first write-test workflow came back with `"sponsored": true`. I had funded the KeeperHub
wallet with Base ETH expecting to pay for it. I did not need to.

This is genuinely excellent and it is buried. Nothing in the workflow builder tells you that
execution may be sponsored, and nothing tells you when it will or won't be. I funded a wallet
unnecessarily because I could not tell.

**Suggested fix:** surface sponsorship eligibility in the Action node config, before the run,
not only in the run output. Something as small as a "gas sponsored on this network" badge next
to the Network selector would do it.

---

## 5. Run output field paths are only discoverable by running

**Severity:** low
**Category:** UX friction

To wire a Condition node to a Read Contract result, you need to know the shape of the result.
The only way to learn it is to run the workflow first, inspect the JSON, then go back and
build the Condition against what you saw.

In my case `canSettleFromChain` returns a 4-tuple, and KeeperHub helpfully named the fields
from the ABI outputs (`result.ok`, `result.reason`, …). That is good behaviour — but I could
not have known it without executing first.

**Suggested fix:** derive the output schema from the ABI at config time and show it in the
`@ref` picker before the first run. The information is already there; the ABI declares the
output names.

---

## 6. `soft equals` is the default comparator and it is undefined

**Severity:** low
**Category:** documentation gap

The Condition node defaults to `soft equals`. I could not find documentation for what
"soft" means here — presumably some type coercion, but the semantics matter a great deal
when the thing you are gating is *whether to move money*.

I switched to strict `equals` on instinct rather than knowledge.

**Suggested fix:** one line of hover text. `soft equals` performs type coercion (`"true"` ==
`true`); `equals` does not. Given the consequences of a mis-evaluated condition in a write
workflow, strict should arguably be the default.

---

## Non-KeeperHub friction, logged for completeness

These are not KeeperHub's fault but they cost time in the same session, and a
"zero to first transaction" guide could pre-empt them:

- **MetaMask exports private keys without a `0x` prefix.** Foundry's `vm.envUint` requires
  one. The error (`missing hex prefix`) is clear once you read it, but the failure happens
  at the very last step, after a successful compile.

- **`this.canSettle(...)` — an external self-call in a Solidity `view` function — passed
  every Foundry test and then returned garbage against a real Base RPC.** Forge's in-memory
  EVM tolerates it; `eth_call` does not. This cost a redeploy. Worth a line in any guide that
  tells builders to test contracts before wiring them to KeeperHub: *test against a fork or a
  real RPC, not only the in-memory EVM.*

- **Piping several `cast send` calls back-to-back causes nonce collisions.** The second
  transaction is submitted before the first has propagated, and fails with `nonce too low`.
  Then the third fails for an unrelated-looking reason (in my case `InsufficientReserve`,
  because the deposit that should have preceded it never landed). The cascade is confusing to
  debug. Any quickstart that gives builders a block of shell commands to paste should either
  add `--confirmations 1` or tell them to run the commands one at a time.

---

## What worked well

Worth saying, because the above is a list of complaints and the overall experience was good:

- **`Write Contract` with a manual ABI worked first time.** Pasted the ABI, it parsed the
  functions, computed the selector, and rendered typed argument fields. No fighting.
- **Gas sponsorship on Base**, as above. Six settlement transactions cost me nothing.
- **The run trace is genuinely readable.** Per-step timing, expandable outputs, the
  transaction hash and a Basescan link right there in the result.
- **From signup to a real Base mainnet transaction took under ten minutes.** That is a
  legitimately fast path, and the four items above are all things that would make it faster
  still.
