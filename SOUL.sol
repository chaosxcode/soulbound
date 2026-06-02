// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";

/// @notice Minimal view into the launch hook: the pool counterparty and the LP-live timestamp.
///         Both are read trustlessly at transfer time — the token keeps no owner and no toggle.
interface ILaunchHook {
    function poolManager() external view returns (address);
    function lpAddedAt() external view returns (uint64);
}

/// @title  SOUL — fixed-supply ERC-20 with permit + burnable + launch-window max-wallet
/// @notice Minted once in constructor to the precomputed hook address. No owner, no mint, no pause.
///         For the first `MAX_WALLET_DURATION` after the LP goes live, buys (tokens leaving the
///         pool) cannot push a non-exempt wallet above `MAX_WALLET` (1% of supply). The cap is
///         fully trustless: the window and pool address are read from the hook, and the check
///         self-disables permanently once the window closes.
contract SOUL is ERC20, ERC20Permit, ERC20Burnable {
    error MaxWalletExceeded();

    /// @notice 1% of the 1,000,000 fixed supply.
    uint256 internal constant MAX_WALLET          = 10_000 ether;
    /// @notice Anti-snipe window length after the LP goes live. Mirrors the hook's launch tax.
    uint256 internal constant MAX_WALLET_DURATION = 5 minutes;

    /// @notice The launch hook — holds the mint + insurance and borrows from the pool on every
    ///         leveraged open, so it is permanently exempt from the cap.
    address public immutable hook;

    /// @notice Latches true once the window has closed, after which `_update` is a pure no-op.
    bool private maxWalletLifted;

    constructor(address _hook) ERC20("SOULBOUND", "SOUL") ERC20Permit("SOULBOUND") {
        hook = _hook;
        _mint(_hook, 1_000_000 ether);
    }

    /// @dev During the launch window, cap non-exempt balances at 1% of supply on buys (tokens
    ///      flowing out of the pool, i.e. `from == poolManager`). Exemptions: the hook (recipient)
    ///      and mints/burns (`to == address(0)`). Sells (`to == poolManager`), claims (`from ==
    ///      hook`) and wallet-to-wallet transfers are never capped.
    function _update(address from, address to, uint256 value) internal override {
        if (!maxWalletLifted && to != hook && to != address(0)) {
            uint64 addedAt = ILaunchHook(hook).lpAddedAt();
            // addedAt == 0 → LP not live yet (pre-start seeding); nothing to cap.
            if (addedAt != 0) {
                if (block.timestamp >= uint256(addedAt) + MAX_WALLET_DURATION) {
                    maxWalletLifted = true; // window over — never check again
                } else if (
                    from == ILaunchHook(hook).poolManager() &&
                    balanceOf(to) + value > MAX_WALLET
                ) {
                    revert MaxWalletExceeded();
                }
            }
        }
        super._update(from, to, value);
    }
}
