// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ArcVault} from "../ArcVault.sol";
import {Usdc6, CctpTransmitterMock} from "../test-helpers/ArcMocks.sol";

/// @dev Drives bounded vault actions and tracks ghost accounting.
contract ArcVaultHandler is Test {
    ArcVault public vault;
    Usdc6 public usdc;
    address[3] public users;

    uint256 public ghostPrincipal; // Σ principal of non-withdrawn positions
    uint256 public ghostFunded;
    uint256 public ghostPenalties;
    uint256 public ghostRewardsPaid;
    bool public overpaid; // a withdrawal paid more than principal + promised reward
    bool public principalShort; // a mature withdrawal paid less than full principal
    uint256[] public ids;

    constructor(ArcVault v, Usdc6 t) {
        vault = v;
        usdc = t;
        users[0] = address(0xA11CE);
        users[1] = address(0xB0B);
        users[2] = address(0xCA201);
        for (uint256 i; i < 3; ++i) {
            vm.prank(users[i]);
            usdc.approve(address(v), type(uint256).max);
        }
    }

    function idsLength() external view returns (uint256) {
        return ids.length;
    }

    function deposit(uint256 u, uint256 amount, uint256 tier) external {
        address user = users[u % 3];
        amount = bound(amount, 1e6, 1_000_000e6);
        uint32 d = tier % 3 == 0 ? 7 : (tier % 3 == 1 ? 30 : 90);
        usdc.mint(user, amount);
        vm.prank(user);
        ids.push(vault.deposit(amount, d));
        ghostPrincipal += amount;
    }

    function fund(uint256 amount) external {
        amount = bound(amount, 0, 50_000e6);
        usdc.mint(address(this), amount);
        usdc.approve(address(vault), amount);
        vault.fundRewards(amount);
        ghostFunded += amount;
    }

    function requestEarly(uint256 idx) external {
        if (ids.length == 0) return;
        uint256 id = ids[idx % ids.length];
        (address o,,,,,,,,) = vault.positions(id);
        vm.prank(o);
        try vault.requestEarlyUnlock(id) {} catch {}
    }

    function warp(uint256 secs) external {
        skip(bound(secs, 0, 40 days));
    }

    function withdraw(uint256 idx) external {
        if (ids.length == 0) return;
        uint256 id = ids[idx % ids.length];
        (address o, uint128 p, uint128 r,, uint64 unlock,,,, bool w) = vault.positions(id);
        if (w) return;
        uint256 b = usdc.balanceOf(o);
        vm.prank(o);
        try vault.withdraw(id) {} catch {
            return;
        }
        uint256 paid = usdc.balanceOf(o) - b;
        ghostPrincipal -= p;
        if (paid > uint256(p) + r) overpaid = true;
        if (block.timestamp >= unlock) {
            if (paid < p) principalShort = true;
            ghostRewardsPaid += paid - p;
        } else {
            ghostPenalties += uint256(p) - paid;
            if (paid != p - (uint256(p) * 500 / 10_000)) principalShort = true;
        }
    }
}

contract ArcVaultInvariantTest is Test {
    Usdc6 internal usdc;
    ArcVault internal vault;
    ArcVaultHandler internal handler;

    function setUp() public {
        vm.warp(1_700_000_000);
        usdc = new Usdc6();
        CctpTransmitterMock tx_ = new CctpTransmitterMock(address(usdc));
        vault = new ArcVault(address(usdc), address(tx_));
        handler = new ArcVaultHandler(vault, usdc);
        targetContract(address(handler));
    }

    /// totalPrincipal is exactly the sum of live positions' principal.
    function invariant_TotalPrincipalMatchesGhost() public view {
        assertEq(vault.totalPrincipal(), handler.ghostPrincipal());
    }

    /// The vault always holds at least all outstanding principal (rewards can never eat principal).
    function invariant_VaultBalanceCoversPrincipal() public view {
        assertGe(usdc.balanceOf(address(vault)), vault.totalPrincipal());
    }

    /// Token conservation: balance = principal outstanding + funded + penalties - rewards paid.
    function invariant_BalanceConservation() public view {
        assertEq(
            usdc.balanceOf(address(vault)),
            handler.ghostPrincipal() + handler.ghostFunded() + handler.ghostPenalties() - handler.ghostRewardsPaid()
        );
    }

    function invariant_NeverOverpaysOrShortsPrincipal() public view {
        assertFalse(handler.overpaid());
        assertFalse(handler.principalShort());
    }
}
