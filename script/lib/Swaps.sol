// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {IV4Router} from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import {IV4Quoter} from "@uniswap/v4-periphery/src/interfaces/IV4Quoter.sol";
import {Networks} from "./Uniswap.sol";

/// @notice What the dev buy needs: the Universal Router call for one swap of a set amount in, a quote for it (the
///         quoter runs the real swap, the hook's fee included, and undoes it), and AN0N's market value now.
library Swaps {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    uint256 internal constant SUPPLY = 1_000_000e18;

    /// @notice Universal Router `commands` and `inputs` for `amountIn` of one currency in, at least `minOut` of the
    ///         other out, both to and from the caller. `zeroForOne`: HYPE in (a buy); otherwise AN0N in (a sale).
    function exactIn(PoolKey memory key, bool zeroForOne, uint128 amountIn, uint128 minOut)
        internal
        pure
        returns (bytes memory commands, bytes[] memory inputs)
    {
        (Currency payIn, Currency takeOut) =
            zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: key,
                zeroForOne: zeroForOne,
                amountIn: amountIn,
                amountOutMinimum: minOut,
                minHopPriceX36: 0,
                hookData: ""
            })
        );
        params[1] = abi.encode(payIn, uint256(amountIn)); // pay at most what goes in
        params[2] = abi.encode(takeOut, uint256(minOut)); // take at least the minimum
        commands = abi.encodePacked(Networks.V4_SWAP);
        inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
    }

    /// @notice What `amountIn` would get right now, after the hook's fee. Not a view: run it outside a broadcast.
    function quote(IV4Quoter quoter, PoolKey memory key, bool zeroForOne, uint128 amountIn)
        internal
        returns (uint256 out)
    {
        (out,) = quoter.quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams({
                poolKey: key, zeroForOne: zeroForOne, exactAmount: amountIn, hookData: ""
            })
        );
    }

    /// @notice All 1,000,000 AN0N at the pool's price now, in HYPE (wei): the market cap.
    function fdvHype(IPoolManager poolManager, PoolKey memory key) internal view returns (uint256) {
        (uint160 sp,,,) = poolManager.getSlot0(key.toId()); // √(AN0N per HYPE) × 2⁹⁶
        require(sp > 0, "pool not open");
        return Math.mulDiv(Math.mulDiv(SUPPLY, 1 << 96, sp), 1 << 96, sp);
    }
}
