# DYLI Battles

Players each pay for the same DYLI pack, and the highest pull takes every item. Read [OVERVIEW.md](OVERVIEW.md) first.

```
forge test                                  # everything
forge test --no-match-contract ForkTest     # offline
```

Foundry 1.9.0, with no dependencies. The fork tests read Base at a pinned block through `BASE_RPC_URL`, or a public node when it is unset. They send nothing.

| File | What it is |
| --- | --- |
| `src/DyliBattles.sol` | The contract |
| `src/IDyli.sol` | The parts of DYLI's gacha it calls |
| `test/Battles.t.sol` | Every way a battle can go |
| `test/Adversarial.t.sol` | Hostile wallets, wrong callers, tampered buys and outcomes, replays, crossed battles, DYLI finalizing directly, unrelated packs, and tokens or a gacha that misbehave in ways the real ones don't. `testFuzz_seatGetsItsOwnOutcome` proves seat `i` always gets outcome `i` |
| `test/Invariants.t.sol` | Random side-by-side battles. After each run everything must reach its owner with the operator gone |
| `test/Fork.t.sol` | Whole battles on DYLI's live gacha and items, Circle's USDC and Calibur wallets |
| `test/vendor/DYLIGacha.sol` | DYLI's verified source from Sourcify, unchanged, so the offline tests run its real code |

What is real in each kind of test:

- **Offline:** DYLI's gacha source, deployed fresh with our own test owner and signer. USDC and DYLI's items are small mocks. A few tests also fake a single gacha or USDC reply, to show that a guard holds when the other contract doesn't do its part.
- **Base fork:** DYLI's live gacha and items, Circle's USDC and Calibur. The only part of DYLI or Circle replaced is DYLI's signer key, since the real one is DYLI's. The tests also create and fund the players' wallets, set the draw block's hash, and act as DYLI's owner or Circle's blocklister where a step needs them.
