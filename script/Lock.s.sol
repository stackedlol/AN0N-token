// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {An0nLPLock} from "../src/An0nLPLock.sol";
import {An0nLaunchHook} from "../src/An0nLaunchHook.sol";
import {Networks} from "./lib/Uniswap.sol";

/// @notice Launch step 3, and the step after any top-up: registers the lock's new positions, so each is locked from
///         now (a year, and never before the launch's year is up).
///
///         It runs once the mint has landed, because only then is a position's id known: every mint on Elysium takes
///         the position manager's next id, and while the Ledger signs the launch, other people's mints take some. So
///         this reads the chain: every id from FROM (or the deployments file's `positionsFrom`, which the launch writes
///         before it signs) up to the next one, keeping those the lock holds in AN0N's pool, and registers each that
///         isn't registered yet. Until then nobody can take a position out (withdrawing needs a registration), so
///         nothing is at risk in the gap.
///
///   FOUNDER=0x… forge script script/Lock.s.sol --rpc-url elysium --ledger \
///     --mnemonic-derivation-paths "m/44'/60'/2'/0/0" --sender $FOUNDER --broadcast
contract Lock is Script {
    /// @notice How many ids back it will look: at Elysium's pace of mints, hours of them.
    uint256 internal constant MAX_SCAN = 5000;

    function run() external returns (uint256[] memory ids) {
        string memory path =
            vm.envOr("DEPLOYMENTS", string.concat("deployments/", Networks.name(block.chainid), ".json"));
        string memory json = vm.readFile(path);
        An0nLaunchHook hook = An0nLaunchHook(vm.parseJsonAddress(json, ".hook"));
        An0nLPLock lock = An0nLPLock(vm.parseJsonAddress(json, ".lpLock"));
        uint256 from = vm.envOr("FROM", uint256(0));
        if (from == 0) from = vm.parseJsonUint(json, ".positionsFrom");
        ids = lockAll(vm.envAddress("FOUNDER"), hook, lock, from);
        // The launch's pair, sale then floor (one mint call, in that order): record the ids they really got.
        if (ids.length == 2 && vm.parseJsonUint(json, ".launchPosition") == 0 && vm.envOr("WRITE_DEPLOYMENTS", true)) {
            vm.writeJson(vm.toString(ids[0]), path, ".launchPosition");
            vm.writeJson(vm.toString(ids[1]), path, ".floorPosition");
        }
    }

    /// @notice Finds the lock's positions in AN0N's pool from id `from` on, registers those not yet registered, and
    ///         returns all of them, oldest first.
    function lockAll(address founder, An0nLaunchHook hook, An0nLPLock lock, uint256 from)
        public
        returns (uint256[] memory ids)
    {
        IPositionManager positions = Networks.uniswap(block.chainid).positionManager;
        require(address(lock.positions()) == address(positions), "lock is for another position manager");
        uint256 next = positions.nextTokenId();
        require(from > 0 && from <= next && next - from <= MAX_SCAN, "FROM: the first position id to look at");

        uint256[] memory found = new uint256[](next - from);
        uint256 n;
        for (uint256 id = from; id < next; id++) {
            if (_ours(positions, hook, lock, id)) found[n++] = id;
        }
        require(n > 0, "the lock holds no position of AN0N's pool from FROM on");
        ids = new uint256[](n);
        for (uint256 i; i < n; i++) {
            ids[i] = found[i];
        }

        vm.startBroadcast(founder);
        for (uint256 i; i < n; i++) {
            if (lock.unlockAt(ids[i]) == 0) lock.register(ids[i]);
        }
        vm.stopBroadcast();

        for (uint256 i; i < n; i++) {
            require(lock.unlockAt(ids[i]) >= lock.launchUnlock(), "a position isn't locked");
            console.log("position", ids[i], "locked until", lock.unlockAt(ids[i]));
        }
    }

    /// @dev Held by the lock, in AN0N's pool. Ids that were burned or never minted revert on ownerOf: not ours.
    function _ours(IPositionManager positions, An0nLaunchHook hook, An0nLPLock lock, uint256 id)
        internal
        view
        returns (bool)
    {
        try IERC721(address(positions)).ownerOf(id) returns (address owner) {
            if (owner != address(lock)) return false;
        } catch {
            return false;
        }
        (PoolKey memory key,) = positions.getPoolAndPositionInfo(id);
        return address(key.hooks) == address(hook);
    }
}
