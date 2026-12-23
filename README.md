# Bora · decentralized test (Base Sepolia)

Bora is a cooperative transaction network. Every payment carries a voluntary fee. That fee does not leave the network: it is shared out among the wallets that paid the same receiver before, so each wallet slowly recovers the fees it paid.

This bundle runs Bora on **Base Sepolia (testnet), in native ETH**. Each user has their own wallet contract, created as a clone from a factory. A single HTML page is both the user interface and the test console.

> **Status:** test version, not audited. The gas constants are placeholders. Do not deploy to mainnet.

---

## 1. What's in the bundle

| File | What it is |
|---|---|
| `BoraWallet.sol` | The wallet logic (v4). It is deployed **once** as the implementation; every user wallet is a clone of it. |
| `BoraFactory.sol` | Creates one wallet per account (EIP-1167 clones via OpenZeppelin 5.0.2 `Clones`). It can also predict an account's wallet address before the wallet exists. |
| `bora-app.html` | A single-page app: connect, create a wallet, deposit, pay, relay, external payment, withdraw, trigger distributions, and see state, links and a gas log. |

## 2. Before you start

- **A browser wallet:** Rabby or MetaMask.
- **At least 3 test accounts** in that wallet. 4 is better. Suggested roles:
  - **Admin:** deploys the contracts. It can also be a user.
  - **A:** a payer.
  - **B:** a receiver.
  - **R:** a relay.
- **Base Sepolia ETH** in each account. About 0.02 ETH per user account is plenty. Use a Base Sepolia faucet, or bridge Sepolia ETH.
- **Base Sepolia network:** chainId `84532`, RPC `https://sepolia.base.org`, explorer `https://sepolia.basescan.org`. The page can add or switch to it for you.

Never paste a private key or seed phrase anywhere: not in the page, not in Remix, not in chat. Everything here works with addresses and wallet signatures only.

## 3. Deploy the contracts (Remix, one time)

1. Open https://remix.ethereum.org and create `BoraWallet.sol` and `BoraFactory.sol` with the contents of the bundle files.
2. **Compile** (Solidity compiler tab):
   - Compiler `0.8.20` or newer.
   - Enable the optimizer (200 runs).
   - Remix downloads the OpenZeppelin import (`@openzeppelin/contracts@5.0.2`) automatically.
3. **Deploy and run** tab:
   - Environment: *Injected Provider* (your wallet), connected to Base Sepolia, using the **Admin** account.
4. Deploy **`BoraWallet`** with no arguments. This is the implementation. Copy its address.
5. Deploy **`BoraFactory`** and pass the implementation address from step 4. Copy the factory address. This is the only address the page needs.
6. *(Optional)* Verify both contracts on Basescan with Remix's *Contract Verification* plugin. They can then be read on the explorer.

The implementation locks itself in its constructor, so nobody can initialize it or use it as a wallet. Only clones made by the factory are live wallets.

## 4. Open the page

Wallet extensions don't connect to pages opened as `file://`, so serve the page over http(s). Any one of these works:

- **Netlify Drop:** drag `bora-app.html` onto https://app.netlify.com/drop and open the link it gives.
- **VS Code:** use the *Live Server* extension.
- **Terminal:** run `python3 -m http.server 8000` in the folder, then open `http://localhost:8000/bora-app.html`.
- **Mobile:** open the hosted link in the in-app browser of MetaMask or Rabby.

Then:

1. Open **Settings**.
2. Paste the **factory address**.
3. *(Optional)* Set a default relay. Leave the unit as **ETH**; switch to **wei** to see the small gas amounts.
4. Click **Save**.
5. Click **Connect wallet**. If you are on another network, click **Switch to Base Sepolia**.

Settings are saved only in that browser. The page stores no balances: everything is read from the chain.

## 5. Test run, step by step

Switch accounts in your wallet between steps. The page reloads by itself. After every step, check the line under the stats: **"Contract ETH = B + B'"** must be green.

### 5.1 Create wallets
For each of A, B and R, connect and click **Create my wallet**. The address shown before creation must match the wallet you get.

### 5.2 Deposit
For A, open **Deposit** and deposit `0.01`. B goes up by 0.01 and so does V.

### 5.3 Direct payment (FVT)
For A, open **Pay** and enter:
- Destination: B's wallet, or B's account address (the page resolves it).
- Amount: `0.001`.
- Voluntary rate: `10`.

Before you sign, the preview shows the payment type, the fee and how your Lo and V change.

What to expect:
- B receives the amount in its B.
- The 0.0001 fee lands in B's B' and is distributed in the same transaction. A is B's only emitter, so the whole fee goes back to A: about 6 wei as the gas reward, and the rest as A's share.
- A ends with **0.009 ETH** in B.
- A has a Lo towards B, now reduced by the share A got back.
- In B's **emitters** table, A appears with a paid rate of 10%.

### 5.4 Payment through a relay
1. As R, tick **I accept being a transit relay**.
2. As A, pay B with **Route through a relay** ticked and R as the relay.

What to expect:
- The ETH passes through R in a single transaction.
- R records a Li from A and a Lo towards B, both at the transaction rate.
- R's public rate moves towards that rate.
- R's V does not change.

### 5.5 BVT
1. As A and as B, tick **I accept BVT**.
2. Make sure A's V is lower than B's V. If needed, have B deposit more.
3. As A, pay B. Try a rate **above** B's public rate.

What to expect:
- The preview says **BVT**.
- The rate is capped at B's public rate.
- The link is recorded as amount + 2 × fee.
- A's V goes **up** by the fee instead of down.

### 5.6 External payment
1. As R, tick **I accept being a relay for external payments**. R needs enough B to cover the amount, which arrives and leaves in the same transaction.
2. As A, open **External payment**. Use R as the relay and any non-Bora address as the destination, such as the Admin account.

What to expect:
- The external address receives exactly the amount.
- R keeps a cut of 2 × its public rate on the fee, capped at 100%.
- R's V can go negative. That is expected.

### 5.7 Pending distributions
Distributions run inside payments. If a cascade could not run (not enough gas, or too deep), open **Pending distribution**, enter the wallet (or leave it empty for yours) and click **Distribute**. Anyone can call it, and the gas reward goes to your wallet.

### 5.8 Withdraw
Open **Withdraw** and withdraw part of B. You can only withdraw from B; B' is not spendable.

### 5.9 Things that must fail
Each of these must revert with the reason shown.

| Try | Expected revert |
|---|---|
| Pay at rate `0` through a relay | `fee 0 without relay` |
| Use the destination itself as the relay | `relay` |
| Pay through a wallet that hasn't ticked transit relay | `relay` |
| Pay an amount so small the fee rounds to 0 | `fee` |
| Withdraw more than B | `balance` |
| Create a second wallet from the same account | `wallet exists` |
| Pay a plain address (not a Bora wallet) with **Pay** | `destination` (the page usually catches it first) |

## 6. Measuring gas (main goal of this round)

Every transaction in the page's log shows its **gas used**, price and cost. The cost shown excludes Base's L1 data fee. Note the gas used for each of these cases:

| Case | Gas used |
|---|---|
| Create wallet | |
| Direct payment, receiver with 1 emitter (distributes) | |
| Direct payment, receiver with 5 / 20 / 50 emitters | |
| Payment through a relay | |
| BVT payment | |
| External payment | |
| Payment that triggers a 1-level cascade | |
| `distribute(payee)` | |

These numbers will replace the placeholder constants `GAS_BASE = 5`, `GAS_PER_EMISOR = 1` and `GAS_MULTIPLIER = 3` (wei), and will help set `MAX_EMISORES = 50` and `MIN_GAS_CASCADE = 300000`.

Changing any constant means a new implementation and a new factory. Wallets from different implementations don't recognize each other.

## 7. Glossary

- **B:** spendable ETH.
- **B' (`Bp`):** fees waiting to be distributed. Not spendable.
- **Lo / Li:** what you sent and what you received through links, net per counterparty, kept in `n[counterparty]`. Lo is positive and Li is negative.
- **V = B + B' + Lo − Li:** your convergence target. It is not a balance and can be negative.
- **Emitter (`emisor` in the code):** a wallet with Li towards you. Emitters collect from your B'.
- **Public rate (`rateAcum`):** a weighted average of the rates on your Lo, starting at 10%. It caps BVT payments to you and sets your cut as an external relay.
- **FVT / BVT:** the two payment types. The contract decides which one applies. In BVT, value moves backwards: the receiver's V goes down.
- **Paid rate (`rin`) / credited rate (`rcred`):** an emitter's weight in distributions comes from its credited rate. The credited rate grows only with the part of that emitter's fees that other emitters collected. While nobody has credit, weights use the paid rate.

## 8. Troubleshooting

- **"The BoraFactory address is missing"**: paste it in Settings and click Save.
- **Nothing happens on Connect**: the page is open as `file://`, or no wallet extension is installed. See section 4.
- **Red "Contract ETH differs from B + B'"**: the backing invariant is broken. Stop and report the transaction hash, because this is a bug.
- **The Lo table is incomplete**: it is rebuilt from event logs, and some RPC nodes limit log queries. On-chain state is still correct.
- **A wallet from an older test doesn't work with the new ones**: older versions have different bytecode. Create new wallets from the new factory.
