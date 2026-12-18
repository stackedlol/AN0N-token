// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IV4Quoter} from "@uniswap/v4-periphery/src/interfaces/IV4Quoter.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice Where Uniswap v4 lives on Elysium (Hyperliquid's layer 2, by Kinetiq; gas coin HYPE).
/// @dev    Elysium mainnet, chain 99901: from Uniswap's deployment registry (developers.uniswap.org/deployments.json,
///         records v4-poolmanager-elysium and v4-positionmanager-elysium, read 2026-12-01). Checked on chain the same
///         day at https://rpc.elysium.kinetiq.xyz: the PositionManager reports this PoolManager and this Permit2, and
///         the fork test checks it again on every run.
///
///         Elysium testnet, chain 99801: Uniswap's registry has no record for it (none of v2, v3, v4 or the Universal
///         Router), and the mainnet addresses hold no code there. Permit2 and the CREATE2 deployer are there. So a
///         testnet run has to name the Uniswap v4 it should use: V4_POOL_MANAGER and V4_POSITION_MANAGER in the
///         environment.
/// @notice The one call of Uniswap's Universal Router these scripts make.
interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

library Networks {
    /// @dev Universal Router command: run a v4 swap (actions, params), as v4-periphery's V4Router reads them.
    uint8 internal constant V4_SWAP = 0x10;

    int24 internal constant SPACING = 200; // the launch pool's tick spacing, as with v3's 1% tier
    int24 internal constant FULL_LOWER = -887_200; // the widest ticks on that spacing
    int24 internal constant FULL_UPPER = 887_200;

    uint256 internal constant ELYSIUM = 99901;
    uint256 internal constant ELYSIUM_TESTNET = 99801;

    struct Uniswap {
        IPoolManager poolManager;
        IPositionManager positionManager;
        IAllowanceTransfer permit2;
        IUniversalRouter router; // swaps: the dev buy. None on the testnet unless named.
        IV4Quoter quoter;
    }

    /// @dev Reads the environment for the testnet only, through forge's cheatcode address, so it stays usable from
    ///      scripts and tests alike.
    function uniswap(uint256 chainId) internal view returns (Uniswap memory u) {
        u.permit2 = IAllowanceTransfer(0x000000000022D473030F116dDEE9F6B43aC78BA3); // same on every chain
        if (chainId == ELYSIUM) {
            u.poolManager = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
            u.positionManager = IPositionManager(0x1d1C51b9d07fD27d36412A2b66CC23D19Eb3E518);
            // Registry records universal-router-universalrouter-v2-2-elysium and v4-v4quoter-elysium (read
            // 2026-12-15); both report the PoolManager above, and the fork test swaps through them.
            u.router = IUniversalRouter(0x1B341FDD55d56F8E08409A2C25DDFad93Eb03C1a);
            u.quoter = IV4Quoter(0x379F556c5a748BD7Cc9baF0F7A344094Ac1814f5);
        } else if (chainId == ELYSIUM_TESTNET) {
            Vm vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
            u.poolManager = IPoolManager(vm.envOr("V4_POOL_MANAGER", address(0)));
            u.positionManager = IPositionManager(vm.envOr("V4_POSITION_MANAGER", address(0)));
            u.router = IUniversalRouter(vm.envOr("V4_UNIVERSAL_ROUTER", address(0)));
            u.quoter = IV4Quoter(vm.envOr("V4_QUOTER", address(0)));
            require(
                address(u.poolManager).code.length > 0 && address(u.positionManager).code.length > 0,
                "Elysium testnet has no Uniswap v4 of Uniswap's own: set V4_POOL_MANAGER and V4_POSITION_MANAGER"
            );
        } else {
            revert("no Uniswap v4 on this chain");
        }
    }

    function name(uint256 chainId) internal pure returns (string memory) {
        if (chainId == ELYSIUM) return "elysium";
        if (chainId == ELYSIUM_TESTNET) return "elysium-testnet";
        return "local";
    }
}

/// @notice How the 1,000,000 AN0N are handed out at deploy.
/// @dev    HAJ's numbers (60 pool / 10 rewards / 20 locked for later seasons / 10 founder), decided for AN0N on
///         2026-12-15. Change them here and nowhere else in the scripts; the tests assert these same numbers by hand and
///         must be changed with them.
library Split {
    uint256 internal constant SUPPLY = 1_000_000e18;
    uint256 internal constant POOL = 600_000e18; // the sale, all of it into the launch pool
    uint256 internal constant REWARDS = 100_000e18; // Season 1 claims
    uint256 internal constant SEASONS = 200_000e18; // later seasons, locked a year
    uint256 internal constant FOUNDER = 100_000e18; // founder, locked a year then vesting a year
}

library PriceMath {
    /// @notice The pool's starting price for `amount1` of currency1 against `amount0` of currency0, as Uniswap
    ///         stores it.
    function sqrtPriceX96(uint256 amount0, uint256 amount1) internal pure returns (uint160) {
        return uint160(Math.sqrt(Math.mulDiv(amount1, 1 << 192, amount0)));
    }

    /// @notice 1.0001^n in 18-decimal fixed point (n ≤ ~200,000).
    function pow10001(uint256 n) internal pure returns (uint256 r) {
        uint256 base = 1.0001e18;
        r = 1e18;
        while (n > 0) {
            if (n & 1 == 1) r = (r * base) / 1e18;
            base = (base * base) / 1e18;
            n >>= 1;
        }
    }

    /// @notice How many ticks a price moves for a factor of 10,000 / bps (bps < 10,000): the smallest n with
    ///         1.0001^n ≥ 10,000 / bps. A 5% drop (9,500) is 513 ticks, a halving (5,000) is 6,932.
    function ticksFor(uint256 bps) internal pure returns (uint256 lo) {
        require(bps > 0 && bps < 10_000, "bps out of range");
        uint256 target = (10_000e18) / bps;
        uint256 hi = 200_000;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (pow10001(mid) >= target) hi = mid;
            else lo = mid + 1;
        }
    }

    function floorTo(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 q = tick / spacing;
        if (tick < 0 && tick % spacing != 0) q -= 1;
        return q * spacing;
    }

    function ceilTo(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 f = floorTo(tick, spacing);
        return f == tick ? tick : f + spacing;
    }
}
