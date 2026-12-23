// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/*
 * Decentralized Bora · BoraWallet v4 (07/12/2026)
 *
 * Implementation for EIP-1167 clones. It is deployed ONCE; each wallet is a clone
 * created by BoraFactory.createWallet() and initialized with initialize(owner).
 * Clones of this implementation share the same bytecode, which is how they recognize each other.
 * The implementation itself is locked (initialized = true in the constructor).
 *
 * Deploying in Remix: 1) BoraWallet (no arguments)  2) BoraFactory(address of 1).
 * Everything in native ETH. Invariants every wallet must keep:
 *   1. address(this).balance == B + Bp           (backing)
 *   2. n_A[C] == -n_C[A]                           (link symmetry)
 *   3. ΣV only changes with deposits, withdrawals and external payments
 *
 * Rules in this version (see "Bora descentralizado: modelo vigente"):
 *   - An emitter's weight in a distribution = Li · credited rate (rcred). The credited rate
 *     only grows with the part of the emitter's fee that OTHER emitters collected.
 *     If nobody has credit, the distribution bootstraps with the paid rate (rin).
 *   - The distributing wallet takes no part in its own distribution (no self-share).
 *   - On receiving a share: if the emitter has no incoming links, all of it goes to B;
 *     otherwise min(share · rin, V − B) goes to B when B < V, and the rest to B'.
 *   - The relay takes no cut on transit. The externals cut (2 × public rate) stays.
 *   - Transit moves the relay's public rate with the transaction rate, uncapped.
 *
 * Link rate (rin): the transaction rate, fee / amount. In BVT it is
 *   min(sender's rate, receiver's public rate), not fee / overrecorded link.
 *   With a relay, every leg is recorded with that same rate.
 * NOT compiled or audited. Gas constants: test placeholders.
 * Changing a constant requires a new implementation: its clones form a separate network.
 *
 * Identifiers keep the protocol's original names (emisor = emitter, the wallet holding Li
 * towards this one), so the ABI matches the Spanish version.
 */

interface IBoraWallet {
    function owner() external view returns (address);
    function V() external view returns (int256);
    function consentBVT() external view returns (bool);
    function rateAcum() external view returns (uint256);
    function onFree(uint256 amt) external payable;
    function onIn(address src, uint256 amount, uint256 fee, uint256 inn, address payer) external payable;
    function onRelayIn(address src, address to, uint256 amount, uint256 fee, uint256 inn, address payer) external payable;
    function onExternalIn(address src, address payable to, uint256 amount, uint256 fee, uint256 gasSur) external payable;
    function onDistribution(uint256 share, uint256 rate, uint256 depth, address payer) external payable;
}

/// @title BoraWallet · Bora cooperative wallet (implementation for clones)
/// @notice Each wallet holds its ETH (B + B'), its links with other wallets and its public rate.
///         The fee of every payment returns, through distributions, to those who paid that receiver before.
contract BoraWallet {
    // ---------- protocol constants ----------
    uint256 public constant BPS = 10_000;
    uint256 public constant ONE = 1e18;                   // scale of rin and rcred
    uint256 public constant MAX_EMISORES = 50;            // provisional; measure gas
    uint256 public constant MAX_CASCADE_DEPTH = 1;        // one cascade level inside the transaction
    uint256 public constant MIN_GAS_CASCADE = 300_000;    // below this, the cascade stays pending
    uint256 public constant DEFAULT_PUBLIC_RATE = 1000;   // 10%

    // protocol gas parameters: test placeholders (wei), replace after measuring
    uint256 public constant GAS_BASE = 5;
    uint256 public constant GAS_PER_EMISOR = 1;
    uint256 public constant GAS_MULTIPLIER = 3;

    // ---------- state ----------
    address public owner;              // in storage: all wallets share the runtime bytecode
    bool public initialized;

    uint256 public B;                  // spendable ETH
    uint256 public Bp;                 // B': fees waiting to be distributed (not spendable)
    uint256 public cursor;

    uint256 public rateAcum;           // public rate (bps): BVT cap and externals cut; 10% at start
    uint256 public sumLo;
    uint256 public sumLi;

    bool public consentBVT;
    bool public acceptRelay;           // accepts transit; transit adjusts rateAcum
    bool public acceptExternal;        // accepts external payments through this relay; cut = 2 × public rate

    bool public _distributing;         // distribution lock
    bool private _entered;             // lock for entry functions

    mapping(address => int256) public n;          // net me → C (Lo > 0, Li < 0)
    mapping(address => uint256) public rin;       // rate paid by C on its link to me (ONE scale)
    mapping(address => uint256) public rcred;     // credited rate of C (ONE scale)
    mapping(address => uint256) public contrib;   // C's fee in the pool since the last distribution
    address[] public emisores;                    // emitters: counterparties with Li > 0
    mapping(address => uint256) public emisorIdx; // 1-based

    struct Round {
        uint256 pool;
        uint256 W;
        uint256 cnt;
        uint256 len;
        uint256 paid;
        bool byCredit;
        address[] win;
        uint256[] li;
        uint256[] w;
        uint256[] got;
    }

    // ---------- events ----------
    event Deposited(uint256 amount);
    event Withdrawn(uint256 amount);
    event Sent(address indexed to, uint256 amount, uint256 rate, uint256 fee, uint256 inn, bool bvt, address via);
    event ExternalSent(address indexed relay, address indexed to, uint256 amount, uint256 rate, uint256 fee);
    event ExternalPaid(address indexed src, address indexed to, uint256 amount, uint256 cut);
    event Relayed(address indexed src, address indexed to, uint256 amount, uint256 fee);
    event ShareSent(address indexed emisor, uint256 share, bool byCredit);
    event ShareReceived(address indexed from, uint256 share, uint256 toB, uint256 toBp);
    event Credited(address indexed emisor, uint256 credit, uint256 newRate);
    event Distributed(uint256 pool, uint256 processed, uint256 reward, bool byCredit);
    event FlagsChanged(bool consentBVT, bool acceptRelay, bool acceptExternal);

    modifier onlyOwner() { require(msg.sender == owner, "owner"); _; }
    modifier onlyBora() { require(_isBora(msg.sender), "not Bora"); _; }
    modifier nonReentrant() {
        require(!_entered, "reentrancy");
        _entered = true;
        _;
        _entered = false;
    }

    /// @dev Locks the implementation: only clones can be initialized.
    constructor() {
        initialized = true;
    }

    /// @notice Initializes a freshly created clone. The factory calls it in the same transaction.
    /// @param o Account that owns the wallet.
    function initialize(address o) external {
        require(!initialized && o != address(0), "init");
        initialized = true;
        owner = o;
        rateAcum = DEFAULT_PUBLIC_RATE;
    }

    // ---------- Bora check: same runtime bytecode ----------
    function _isBora(address a) internal view returns (bool) {
        return a.code.length > 0 && a.codehash == address(this).codehash;
    }

    // a Bora wallet with an owner (an uninitialized clone does not receive payments)
    function _isLive(address a) internal view returns (bool) {
        return _isBora(a) && IBoraWallet(a).owner() != address(0);
    }

    // ---------- views ----------
    /// @notice V = B + B' + Lo − Li. A convergence target, not a balance; it can be negative.
    function V() public view returns (int256) {
        return int256(B) + int256(Bp) + int256(sumLo) - int256(sumLi);
    }

    /// @notice B' level at which the wallet distributes.
    function threshold() public view returns (uint256) {
        uint256 cnt = emisores.length < MAX_EMISORES ? emisores.length : MAX_EMISORES;
        if (cnt == 0) return 1;                           // no emitters: any B' goes back to B
        return GAS_MULTIPLIER * (GAS_BASE + GAS_PER_EMISOR * cnt);
    }

    /// @notice Number of wallets with Li towards this one (those that collect from its B').
    function emisoresCount() external view returns (uint256) { return emisores.length; }

    // ---------- owner ----------
    /// @notice Deposits ETH into B. Owner only.
    function deposit() external payable onlyOwner {
        B += msg.value;
        emit Deposited(msg.value);
    }

    /// @notice Withdraws ETH from B to the owner's account.
    /// @param amt Amount in wei.
    function withdraw(uint256 amt) external onlyOwner nonReentrant {
        _spend(amt);
        (bool ok, ) = payable(owner).call{value: amt}("");
        require(ok, "transfer");
        emit Withdrawn(amt);
    }

    /// @notice Accepts that its sends and receipts can be BVT.
    function setConsentBVT(bool c) external onlyOwner { consentBVT = c; _flags(); }
    /// @notice Accepts acting as a transit relay; transit moves its public rate.
    function setAcceptRelay(bool a) external onlyOwner { acceptRelay = a; _flags(); }
    /// @notice Accepts acting as a relay for external payments, with a cut of 2 × its public rate on the fee.
    function setAcceptExternal(bool a) external onlyOwner { acceptExternal = a; _flags(); }

    function _flags() internal { emit FlagsChanged(consentBVT, acceptRelay, acceptExternal); }

    // ---------- internal send: me → to; via = relay or address(0) ----------
    /// @notice Pays another Bora wallet. The contract decides whether it is FVT or BVT.
    /// @param to Destination wallet.
    /// @param amount Amount in wei.
    /// @param feeBps0 Voluntary rate in bps (1000 = 10%). 0 = free transfer, no link.
    /// @param via Relay wallet, or address(0) for a direct payment.
    /// @param gasSur Gas surcharge in wei for the relay or the receiver (optional).
    function send(
        address to,
        uint256 amount,
        uint256 feeBps0,
        address via,
        uint256 gasSur
    ) external onlyOwner nonReentrant {
        require(amount > 0 && feeBps0 <= BPS, "params");
        require(to != address(this) && _isLive(to), "destination");
        if (via != address(0)) {
            require(via != address(this) && via != to && _isLive(via), "relay");
        }

        if (feeBps0 == 0) {                               // free transfer: moves B and ETH
            require(via == address(0), "fee 0 without relay");
            _spend(amount + gasSur);
            IBoraWallet(to).onFree{value: amount}(amount);
            if (gasSur > 0) IBoraWallet(to).onFree{value: gasSur}(gasSur);
            emit Sent(to, amount, 0, 0, 0, false, address(0));
            return;
        }
        _sendPaid(to, amount, feeBps0, via, gasSur);
    }

    function _sendPaid(address to, uint256 amount, uint256 feeBps0, address via, uint256 gasSur) internal {
        IBoraWallet T = IBoraWallet(to);
        bool bvt = consentBVT && T.consentBVT() && V() < T.V() && T.rateAcum() > 0;

        uint256 rate = feeBps0;
        if (bvt) {
            uint256 tr = T.rateAcum();
            if (rate > tr) rate = tr;                     // BVT cap: receiver's public rate
        }
        uint256 fee = (amount * rate) / BPS;
        require(fee > 0, "fee");
        uint256 inn = bvt ? amount + 2 * fee : amount;    // overrecording only in BVT (accounting)

        _spend(amount + fee + gasSur);                    // amount + fee (+ gas) leave in ETH

        address first = via != address(0) ? via : to;
        _addLink(first, int256(inn), rate, true);         // my Lo; updates my public rate

        if (gasSur > 0) IBoraWallet(first).onFree{value: gasSur}(gasSur);

        // payer = me: the gas reward from distributions goes back to the originating emitter
        if (via == address(0)) {
            T.onIn{value: amount + fee}(address(this), amount, fee, inn, address(this));
        } else {
            IBoraWallet(via).onRelayIn{value: amount + fee}(address(this), to, amount, fee, inn, address(this));
        }
        emit Sent(to, amount, rate, fee, inn, bvt, via);
    }

    // ---------- external payment through a relay: one transaction, signed by the sender ----------
    /// @notice Pays an address outside Bora through a relay that accepts externals.
    /// @param relay Relay wallet with acceptExternal.
    /// @param to External address that receives the amount.
    /// @param amount Amount in wei.
    /// @param feeBps0 Voluntary rate in bps.
    /// @param gasSur Gas surcharge in wei for the relay (optional).
    function sendExternal(
        address relay,
        address payable to,
        uint256 amount,
        uint256 feeBps0,
        uint256 gasSur
    ) external onlyOwner nonReentrant {
        require(amount > 0 && feeBps0 <= BPS, "params");
        require(relay != address(this) && _isLive(relay), "relay");

        uint256 fee = (amount * feeBps0) / BPS;
        require(fee > 0, "fee");

        _spend(amount + fee + gasSur);
        _addLink(relay, int256(amount), feeBps0, true);   // my Lo towards the relay

        IBoraWallet(relay).onExternalIn{value: amount + fee + gasSur}(address(this), to, amount, fee, gasSur);
        emit ExternalSent(relay, to, amount, feeBps0, fee);
    }

    // ---------- direct receiver ----------
    function onIn(address src, uint256 amount, uint256 fee, uint256 inn, address payer)
        external payable onlyBora
    {
        require(msg.sender == src, "src");
        require(msg.value == amount + fee, "value");
        _receiveLink(src, inn, fee, (fee * ONE) / amount);
        B += amount;
        Bp += fee;
        if (Bp >= threshold()) _distribute(payer, 0);
    }

    // ---------- relay: src → (me) → to, no direct cut ----------
    function onRelayIn(address src, address to, uint256 amount, uint256 fee, uint256 inn, address payer)
        external payable onlyBora
    {
        require(acceptRelay && msg.sender == src && _isBora(to) && to != address(this), "relay");
        require(msg.value == amount + fee, "value");

        _receiveLink(src, inn, fee, (fee * ONE) / amount); // Li from src, at the transaction rate

        uint256 routeRate = (fee * BPS) / amount;         // transaction rate (already capped in BVT)
        _addLink(to, int256(inn), routeRate, true);       // transit moves the public rate, uncapped

        IBoraWallet(to).onIn{value: amount + fee}(address(this), amount, fee, inn, payer);
        emit Relayed(src, to, amount, fee);
    }

    // ---------- relay: external payment; double cut with no B < V condition ----------
    function onExternalIn(address src, address payable to, uint256 amount, uint256 fee, uint256 gasSur)
        external payable onlyBora
    {
        require(acceptExternal && msg.sender == src, "external");
        require(msg.value == amount + fee + gasSur, "value");

        uint256 cutRate = 2 * rateAcum;
        if (cutRate > BPS) cutRate = BPS;
        uint256 cut = (fee * cutRate) / BPS;

        _receiveLink(src, amount, fee - cut, (fee * ONE) / amount); // the relay takes the amount as Li
        B += amount + cut + gasSur;
        Bp += fee - cut;

        // distribute before paying out: the external recipient cannot reenter a distribution
        if (Bp >= threshold()) _distribute(src, 0);

        _spend(amount);
        (bool ok, ) = to.call{value: amount}("");
        require(ok, "transfer");
        emit ExternalPaid(src, to, amount, cut);
    }

    // ---------- incoming gas or free transfer ----------
    function onFree(uint256 amt) external payable onlyBora {
        require(msg.value == amt, "value");
        B += amt;
    }

    // ---------- permissionless distribution (pending cascades) ----------
    /// @notice Triggers a pending distribution. Anyone can call it.
    /// @param payee Bora wallet that receives the gas reward.
    function distribute(address payee) external nonReentrant {
        require(!_distributing && Bp >= threshold(), "not available");
        _distribute(payee, 0);
    }

    // ---------- emitter side: receives its share of a distribution ----------
    function onDistribution(uint256 share, uint256 rate, uint256 depth, address payer)
        external payable onlyBora
    {
        address R = msg.sender;
        require(msg.value == share, "value");
        require(n[R] >= int256(share), "link");           // my Lo towards R covers the share
        _addLink(R, -int256(share), 0, false);            // E→R weakens

        uint256 toB;
        if (emisores.length == 0) {
            toB = share;                                  // no incoming links: all to B
        } else {
            int256 gap = V() - int256(B);
            if (gap > 0) {
                toB = (share * rate) / ONE;               // my link's rate, to B
                if (toB > uint256(gap)) toB = uint256(gap);
            }
        }
        B += toB;
        Bp += share - toB;
        emit ShareReceived(R, share, toB, share - toB);

        // one cascade level; if gas or depth is not enough, it stays pending
        if (!_distributing && depth <= MAX_CASCADE_DEPTH && Bp >= threshold() && gasleft() > MIN_GAS_CASCADE) {
            _distribute(payer, depth);
        }
    }

    // ---------- distribution ----------
    function _distribute(address payer, uint256 depth) internal {
        _distributing = true;

        Round memory r;
        r.len = emisores.length;
        r.cnt = r.len < MAX_EMISORES ? r.len : MAX_EMISORES;

        uint256 reward = _payReward(payer, r.cnt);
        r.pool = Bp;
        _snapshot(r);

        if (r.W > 0) {
            _applyShares(r, depth, payer);
            _credit(r);
        } else if (r.pool > 0) {
            // no weights (no emitters or residue): the pool goes to B
            Bp -= r.pool;
            B += r.pool;
        }

        _distributing = false;
        emit Distributed(r.pool, r.cnt, reward, r.byCredit);
    }

    // gas reward to the originating emitter, paid from B'
    function _payReward(address payer, uint256 cnt) internal returns (uint256 reward) {
        reward = GAS_BASE + GAS_PER_EMISOR * cnt;
        if (reward > Bp) reward = Bp;
        if (reward > 0 && payer != address(0) && payer != address(this) && _isBora(payer)) {
            Bp -= reward;
            IBoraWallet(payer).onFree{value: reward}(reward);
        } else {
            reward = 0;
        }
    }

    // weights by credit; if nobody has credit, bootstrap by paid rate
    function _snapshot(Round memory r) internal view {
        r.win = new address[](r.cnt);
        r.li = new uint256[](r.cnt);
        r.w = new uint256[](r.cnt);
        r.got = new uint256[](r.cnt);
        for (uint256 i = 0; i < r.cnt; i++) {
            address E = emisores[(cursor + i) % r.len];
            r.win[i] = E;
            r.li[i] = uint256(-n[E]);
            r.w[i] = r.li[i] * rcred[E];
            r.W += r.w[i];
        }
        r.byCredit = r.W > 0;
        if (!r.byCredit) {
            for (uint256 i = 0; i < r.cnt; i++) {
                r.w[i] = r.li[i] * rin[r.win[i]];
                r.W += r.w[i];
            }
        }
    }

    // shares to emitters, with ETH; the distributing wallet takes no share
    function _applyShares(Round memory r, uint256 depth, address payer) internal {
        for (uint256 i = 0; i < r.cnt; i++) {
            uint256 share = (r.pool * r.w[i]) / r.W;
            if (share > r.li[i]) share = r.li[i];          // capped by Li
            if (share == 0) continue;
            address E = r.win[i];
            uint256 rate = rin[E];                         // before _addLink: if Li reaches 0 it is deleted
            Bp -= share;
            r.got[i] = share;
            r.paid += share;
            _addLink(E, int256(share), 0, false);          // E→me weakens
            emit ShareSent(E, share, r.byCredit);
            IBoraWallet(E).onDistribution{value: share}(share, rate, depth + 1, payer);
        }
        r.len = emisores.length;                          // the list may have changed (swap-and-pop)
        cursor = r.len > r.cnt ? (cursor + r.cnt) % r.len : 0;
    }

    // credit: the part of each emitter's contribution that the others collected
    function _credit(Round memory r) internal {
        if (r.pool == 0 || r.paid == 0) return;
        for (uint256 i = 0; i < r.cnt; i++) {
            address E = r.win[i];
            uint256 c = contrib[E];
            if (c == 0) continue;
            contrib[E] = 0;
            uint256 cred = (c * (r.paid - r.got[i])) / r.pool;
            uint256 lnow = n[E] < 0 ? uint256(-n[E]) : 0;
            if (cred > 0 && lnow > 0) {
                rcred[E] += (cred * ONE) / lnow;
                emit Credited(E, cred, rcred[E]);
            }
        }
    }

    // ---------- internal ----------
    function _spend(uint256 x) internal {
        require(B >= x, "balance");
        B -= x;
    }

    // records an incoming Li: transaction rate, credit dilution and contribution to the pool
    function _receiveLink(address src, uint256 inn, uint256 feeIn, uint256 r) internal {
        uint256 liOld = n[src] < 0 ? uint256(-n[src]) : 0;
        _addLink(src, -int256(inn), 0, false);
        uint256 liNew = n[src] < 0 ? uint256(-n[src]) : 0;
        if (liNew > liOld) {
            rin[src] = ((liNew - liOld) * r + liOld * rin[src]) / liNew;
            rcred[src] = (rcred[src] * liOld) / liNew;    // the new Li has no credit yet
        }
        contrib[src] += feeIn;
    }

    function _addLink(address t, int256 d, uint256 rate, bool updateRate) internal {
        int256 oldN = n[t];
        int256 newN = oldN + d;
        n[t] = newN;

        uint256 oldPos = oldN > 0 ? uint256(oldN) : 0;
        uint256 newPos = newN > 0 ? uint256(newN) : 0;
        uint256 oldNeg = oldN < 0 ? uint256(-oldN) : 0;
        uint256 newNeg = newN < 0 ? uint256(-newN) : 0;

        if (newPos > oldPos) {
            uint256 delta = newPos - oldPos;               // only the excess that remains as Lo
            if (updateRate) {
                rateAcum = (delta * rate + sumLo * rateAcum) / (sumLo + delta);
            }
            sumLo += delta;
        } else if (oldPos > newPos) {
            sumLo -= oldPos - newPos;
        }

        if (newNeg > oldNeg) {
            sumLi += newNeg - oldNeg;
        } else if (oldNeg > newNeg) {
            sumLi -= oldNeg - newNeg;
        }

        _syncEmisor(t, oldN, newN);
    }

    function _syncEmisor(address t, int256 oldN, int256 newN) internal {
        bool wasIn = oldN < 0;
        bool isIn = newN < 0;
        if (!wasIn && isIn) {
            emisores.push(t);
            emisorIdx[t] = emisores.length;
        } else if (wasIn && !isIn) {
            uint256 idx = emisorIdx[t] - 1;
            address last = emisores[emisores.length - 1];
            emisores[idx] = last;
            emisorIdx[last] = idx + 1;
            emisores.pop();
            delete emisorIdx[t];
            delete rin[t];
            delete rcred[t];
            delete contrib[t];
        }
    }

    // ETH without a function call: rejected
    receive() external payable {
        revert("use deposit");
    }
}
