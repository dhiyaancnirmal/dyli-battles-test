# DYLI Battles: how it works

Test contract for review. It isn't deployed and has had no outside audit.

One contract, [`DyliBattles`](src/DyliBattles.sol), is the DYLI customer. It buys one pack per seat from your gacha in one buy, receives the items, and sends them to the winner. It has no owner, fee, upgrade, pause or sweep.

```
players ──join: exact USDC──▶ DyliBattles ──buy: the whole pot──▶ DYLIGacha
                                   ▲                                  │
                                   └────────finalize: items───────────┘
                                   │
                                   ├─ one highest pull ─▶ every item to the winner
                                   ├─ tie for highest ──▶ each player's own items
                                   └─ battle failed ────▶ each player's own USDC
```

It's built against your verified Base contracts: gacha `0x2f28a653fFfFe4698838BC695c1354023C7b46D2` and items `0xc9376Fc32bFdbDb039Cc86542F0974d61D127a2A`.

## Each seat's pack is fixed: seat `i` gets outcome `i`

One wallet buys all the packs, so which pack belongs to which player can't be left to anyone's judgement. It's decided by position, on-chain:

```
players[0]  ──▶  outcomes[0]
players[1]  ──▶  outcomes[1]
   ...              ...
players[N-1] ─▶  outcomes[N-1]
```

1. **Seats lock before the draw.** Seats fill in the order players pay. Once the last seat is paid, no function can add, remove or move a player, and only then can the packs be bought. Your gacha draws from a block two after the purchase, so nobody knows any result while seats can still change.
2. **Your signature fixes the order.** You sign the whole `outcomes` list, in order, and your gacha checks that signature on-chain. The same outcomes in any other order are refused, whoever sends them.
3. **The contract pairs them by position.** `finalizePurchase` gives `outcomes[i]` to `players[i]`. It takes no seat numbers, so neither we nor a player has anything to choose.

Nobody can reorder, swap or pick outcomes after the draw, as long as you sign one list per buy (question 3). What our operator could still do is not submit a draw at all, which refunds every player in full once you cancel the buy. If you publish the signed outcomes, any player can submit them instead, within the window below.

**The window is about 51 seconds.** Your gacha accepts a finalize up to 256 blocks after the draw block, and Base makes a block every 0.2 seconds. After that it reverts with `BlockHashExpired`, and the battle can only be cancelled and refunded. Your signed outcomes have to reach us and land on-chain inside that window (question 4).

This is tested with random join orders and draws, with every pair of differing outcomes swapped by the operator, a player and a stranger, and against your live gacha on a Base fork. The TLA+ model checks every join order for 2 and 4 seats.

## Payments

- A battle has 2 to 4 seats and fixes its machine, pack price and deadline up front. Its id is the hash of those terms.
- Each player pays exactly one pack's price in USDC. This version is one pack per seat; several packs per seat waits until the rule for adding them up is decided.
- Once every seat is paid, our operator submits the buy you signed. In that one transaction the contract approves your gacha for the exact pot and calls `buy`. All the packs are one buy with `pullCount = seats`.
- The buy is refused unless it is in USDC, for this contract, this machine and this pull count, with `permissioned = false`, and `onchainCost` equals the pot.
- `onchainFee` must be 0, because `cancelExpiredBuy` returns only `onchainCost`. A partner fee has to sit inside `onchainCost`.
- The contract tracks the USDC it owes and checks its balance against that after every join, purchase, finalize and refund, so one battle can't spend another's money.

## Signing

- **Players** sign one wallet batch: approve the exact stake, then `join(battleId)`. Signing the id agrees to all the terms.
- **DYLI** signs `buy` and `finalize` as it does today, with `permissioned = false`. Our operator passes your signed `BuyParams` to `purchase`. Anyone holding your signed outcomes can pass them to `finalizePurchase`. The contract calls the gacha itself, so `msg.sender` is the buyer.
- **Delivery** has to go through our contract. Items sent on their own don't say which seat drew them, so it accepts a battle's items only inside `finalizePurchase`. **If your relayer calls `finalize` on the gacha directly, that call reverts whenever it carries an item.** The buy stays pending, and the same signed outcomes still work through `finalizePurchase`.
- **Wallet registration** works through EIP-1271. The contract accepts one `personal_sign` message at a time, and only with our operator's own signature of it. The operator can replace the message until the first purchase, which ends signing for good. USDC also accepts EIP-1271 signatures, so the contract adds the message prefix itself and can never approve a USDC permit, a USDC transfer authorization or a Permit2 transfer.

## Winner distribution

- Our operator reports a value for each pull, because values aren't on-chain. The contract picks the winner: the highest single pull takes every item.
- Items go straight to the winner's wallet in that same transaction.
- If a wallet refuses an item, that item waits in the contract and only its owner can claim it, to any other address. The other transfers still go through.

### What our operator is trusted with

The operator can't send anything to someone who isn't in the battle, take a fee, or stop a refund. These things are left on trust:

- **Values.** It could report wrong values. Nothing stops it taking a seat like any player and reporting itself the winner, so while we report the values, players trust us with the result. If it reports none, each player gets their own items. Reported values are emitted in an event anyone can check.
- **Outcomes.** It sees your signed outcomes before the players do. It could withhold a draw it doesn't like, so the buy expires and everyone is refunded in full once you cancel. If you publish the signed outcomes, any player can finalize within the window instead.
- **Starting.** It could refund a battle instead of purchasing.
- **Registration message.** Before the first purchase, it could make the contract sign any `personal_sign` text, not only yours. That can't move USDC, as above.

## Draws

If two or more players tie for the highest pull, every player gets their own items, including players below the tie.

## Failed battles

| What happens | Result | Who can trigger it |
| --- | --- | --- |
| Seats don't fill, or we never purchase | Full stake back | Anyone after the deadline (24 hours at most), or our operator sooner |
| Your gacha rejects the buy | It reverts and the stakes never leave, then as above | |
| The buy expires undrawn | Full stake back | Anyone, once you call `cancelExpiredBuy` |
| Some packs come back as a full `Refund` | No winner. Those seats get their USDC and the others keep their own items | Anyone with your signed outcomes |
| You sign `BuyBack`, `DiamondOverride` or a partial `Refund` | `finalizePurchase` refuses it, so the buy expires. Full stake back once you cancel | Anyone, once you call `cancelExpiredBuy` |
| Your relayer finalizes directly with no items, only those outcomes | We can't refuse it. No winner, and the USDC you sent is split equally between the seats, whichever seat it was for. That can be less than a stake, and for `DiamondOverride` alone it is nothing | Anyone |
| We never report values | Each player gets their own items | Anyone, 1 hour after the reveal |

A refund that can't be delivered, such as to an address Circle blocks, is credited to that player to claim. It never holds up the others.

**One step depends on you.** After `buy`, the USDC is in your gacha, and only your owner key can cancel an expired buy. Until then those players can't get it back, and the contract can't start another purchase.

## Edge cases

- **A pack sold to our address outside a battle.** The gacha allows one pending buy per address, so our next purchase waits until you finalize or cancel that pack. Its items are accepted while no battle is purchasing. They belong to nobody and stay in the contract for good.
- **USDC sent to the contract by mistake.** It can't be returned to the sender. The next battle that ends after a cancelled or cash-only buy shares it between its players. Any remainder too small to split equally, at most 3 millionths of a dollar, carries forward the same way.
- **Circle blocks the contract.** Your `cancelExpiredBuy` reverts until Circle unblocks it, and nobody can join or purchase. Stakes already here are credited to their players, to claim once it's unblocked. A battle already revealed can still send its items.

## What we need from DYLI

1. **Finalizing.** Will you sign only `permissioned = false` for us, and send us the signed outcomes instead of finalizing from your relayer? If `claim_before_reveal` does the latter, it has to be off for this customer.
2. **Unrelated buys.** Will you refuse to sign third-party buys for this address? One would hold up our next purchase.
3. **Outcomes.** Will you sign exactly one `outcomes` list per buy, in the order the packs were drawn, and let players read it as soon as it's signed?
4. **Speed.** How quickly do you return signed outcomes after the draw block? They have to be on-chain within about 51 seconds, or the battle is refunded.
5. **Contract customer.** Can registration check `isValidSignature` for a contract wallet? If you would rather whitelist the address by hand, we'll delete that code.
6. **Receipts.** Will `/pack-plays/{id}/results` accept a transaction sent to our contract, with your `Bought` event inside it?
7. **Expired buys.** How quickly do you call `cancelExpiredBuy`? Could anyone be allowed to call it? It only ever pays the buyer.
8. **Fees.** Can you guarantee `onchainFee = 0` for this customer?
9. **Values.** Which value should decide a battle? If you signed it, the contract could check that and our operator would no longer be trusted with the result.
10. **Winner's account.** Items reach the winner by a normal ERC-1155 transfer. Will they show in the winner's DYLI account without a gift call?
11. **Transfer policy.** Your items use ERC1155C, and today's settings let smart wallets send items directly. If you turned that off, this contract couldn't send items to winners and they couldn't claim them, so items already here would be stuck until you turned it back on. Do you plan to change it?
12. **Volume.** The gacha allows one pending buy per address, so one contract runs one purchase at a time. Can we register several?
