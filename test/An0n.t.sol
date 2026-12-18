// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {VestingWallet} from "@openzeppelin/contracts/finance/VestingWallet.sol";
import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {An0nToken} from "../src/An0nToken.sol";
import {An0nClaim} from "../src/An0nClaim.sol";
import {An0nLPLock} from "../src/An0nLPLock.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {PositionInfo} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

/// @dev Stands in for Uniswap v4's position manager in the unit tests (the fork tests use the real one).
///      modifyLiquidities() records exactly what the lock asked for, so the tests can check it only ever decreases
///      liquidity by zero and takes the fees to the lock's owner.
contract MockPositions is ERC721 {
    bytes public lastActions;
    uint256 public lastLiquidity;
    address public lastRecipient;
    uint256 public collects;

    constructor() ERC721("pos", "POS") {}

    function mint(address to, uint256 id) external {
        _mint(to, id);
    }

    function getPoolAndPositionInfo(uint256) external pure returns (PoolKey memory key, PositionInfo info) {}

    function modifyLiquidities(bytes calldata unlockData, uint256) external payable {
        (bytes memory actions, bytes[] memory params) = abi.decode(unlockData, (bytes, bytes[]));
        (uint256 tokenId, uint256 liquidity,,,) = abi.decode(params[0], (uint256, uint256, uint128, uint128, bytes));
        require(ownerOf(tokenId) == msg.sender, "not owner");
        (,, address recipient) = abi.decode(params[1], (Currency, Currency, address));
        lastActions = actions;
        lastLiquidity = liquidity;
        lastRecipient = recipient;
        collects++;
    }
}

contract An0nTest is Test {
    address founder = makeAddr("founder");
    address seasonsWallet = makeAddr("seasons");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address dave = makeAddr("dave");

    An0nToken token;
    VestingWallet founderVest;
    VestingWallet seasonsVest;
    An0nClaim claim;
    An0nLPLock lock;
    MockPositions pm;
    uint64 launch;

    // Season 1 list: four wallets, 100,000 AN0N between them.
    uint256 constant A = 50e18;
    uint256 constant B = 1_000e18;
    uint256 constant C = 49_000e18;
    uint256 constant D = 49_950e18;
    bytes32[4] leaves;
    bytes32 root;

    function setUp() public {
        vm.warp(1_795_651_200); // Fri Nov 20, 2026
        launch = uint64(block.timestamp);
        pm = new MockPositions();
        vm.startPrank(founder);
        token = new An0nToken();
        founderVest = new VestingWallet(founder, launch + 365 days, 365 days);
        seasonsVest = new VestingWallet(seasonsWallet, launch + 365 days, 0);
        claim = new An0nClaim(token, founder, address(seasonsVest));
        lock = new An0nLPLock(IPositionManager(address(pm)), founder);
        token.transfer(address(claim), 100_000e18);
        token.transfer(address(seasonsVest), 200_000e18);
        token.transfer(address(founderVest), 100_000e18);
        vm.stopPrank();

        leaves[0] = leaf(alice, A);
        leaves[1] = leaf(bob, B);
        leaves[2] = leaf(carol, C);
        leaves[3] = leaf(dave, D);
        root = Hashes.commutativeKeccak256(
            Hashes.commutativeKeccak256(leaves[0], leaves[1]), Hashes.commutativeKeccak256(leaves[2], leaves[3])
        );
    }

    function leaf(address account, uint256 amount) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(account, amount))));
    }

    function proof(uint256 i) internal view returns (bytes32[] memory p) {
        p = new bytes32[](2);
        p[0] = leaves[i ^ 1];
        p[1] = i < 2
            ? Hashes.commutativeKeccak256(leaves[2], leaves[3])
            : Hashes.commutativeKeccak256(leaves[0], leaves[1]);
    }

    function open() internal {
        vm.prank(founder);
        claim.setRoot(root);
    }

    // ── Token ──────────────────────────────────────────────────────────────────────────────────────────────────

    function test_supplyIsFixedAndDistributed() public view {
        assertEq(token.totalSupply(), 1_000_000e18);
        assertEq(token.balanceOf(founder), 600_000e18); // the pool's share, for script/Pool.s.sol
        assertEq(token.balanceOf(address(claim)), 100_000e18);
        assertEq(token.balanceOf(address(seasonsVest)), 200_000e18);
        assertEq(token.balanceOf(address(founderVest)), 100_000e18);
        assertEq(token.name(), "AN0N");
        assertEq(token.symbol(), "AN0N");
    }

    function test_noMintNoOwnerNoPause() public {
        string[6] memory sigs = [
            "mint(address,uint256)",
            "owner()",
            "pause()",
            "burn(uint256)",
            "transferOwnership(address)",
            "upgradeToAndCall(address,bytes)"
        ];
        for (uint256 i; i < sigs.length; i++) {
            (bool ok,) = address(token).call(abi.encodeWithSignature(sigs[i], founder, 1));
            assertFalse(ok, sigs[i]);
        }
        assertEq(token.totalSupply(), 1_000_000e18);
    }

    function testFuzz_transfersNeverChangeSupply(address to, uint256 amount) public {
        vm.assume(to != address(0));
        amount = bound(amount, 0, 600_000e18);
        vm.prank(founder);
        token.transfer(to, amount);
        assertEq(token.totalSupply(), 1_000_000e18);
    }

    // ── Claims ─────────────────────────────────────────────────────────────────────────────────────────────────

    function test_noClaimsBeforeRoot() public {
        vm.expectRevert(An0nClaim.NotOpen.selector);
        claim.claim(alice, A, proof(0));
    }

    function test_onlyRootSetter_once_nonEmpty() public {
        vm.prank(alice);
        vm.expectRevert(An0nClaim.NotRootSetter.selector);
        claim.setRoot(root);

        vm.prank(founder);
        vm.expectRevert(An0nClaim.EmptyRoot.selector);
        claim.setRoot(bytes32(0));

        open();
        assertEq(claim.root(), root);
        assertEq(claim.opensAt(), block.timestamp);

        vm.prank(founder);
        vm.expectRevert(An0nClaim.RootAlreadySet.selector);
        claim.setRoot(keccak256("another list"));
    }

    function test_badProofsFail() public {
        open();
        vm.expectRevert(An0nClaim.BadProof.selector);
        claim.claim(alice, A + 1, proof(0)); // wrong amount
        vm.expectRevert(An0nClaim.BadProof.selector);
        claim.claim(alice, A, proof(1)); // someone else's proof
        vm.expectRevert(An0nClaim.BadProof.selector);
        claim.claim(makeAddr("eve"), A, proof(0)); // not on the list
    }

    function test_unlocksEvenlyOver90Days() public {
        open();
        assertEq(claim.claim(bob, B, proof(1)), 0); // registered at t=0: nothing unlocked yet
        assertEq(claim.allocation(bob), B);

        skip(45 days);
        assertEq(claim.claim(bob, 0, new bytes32[](0)), B / 2); // amount and proof ignored once registered
        assertEq(token.balanceOf(bob), B / 2);

        skip(45 days);
        claim.claim(bob, 0, new bytes32[](0));
        assertEq(token.balanceOf(bob), B);

        skip(400 days);
        assertEq(claim.claim(bob, 0, new bytes32[](0)), 0); // never more than the allocation
        assertEq(token.balanceOf(bob), B);
    }

    function testFuzz_unlockMath(uint256 t) public {
        t = bound(t, 0, 180 days - 1); // registering closes at 180 days
        open();
        skip(t);
        claim.claim(carol, C, proof(2));
        uint256 expected = t >= 90 days ? C : (C * t) / 90 days;
        assertEq(token.balanceOf(carol), expected);
        assertEq(claim.outstanding(), C - expected);
    }

    function test_claimOncePerAddress_noDoublePay() public {
        open();
        skip(90 days);
        claim.claim(alice, A, proof(0));
        claim.claim(alice, A, proof(0));
        claim.claim(alice, A, proof(0));
        assertEq(token.balanceOf(alice), A);
    }

    function test_sweepOnlyAfter180Days_onlyToSeasons_keepsWhatIsOwed() public {
        open();
        claim.claim(alice, A, proof(0)); // registered, nothing collected yet
        skip(30 days);
        claim.claim(bob, B, proof(1)); // registered, a third collected

        vm.expectRevert(An0nClaim.NotYet.selector);
        claim.sweep();

        skip(150 days); // 180 days after claims opened
        vm.expectRevert(An0nClaim.WindowClosed.selector);
        claim.claim(carol, C, proof(2)); // too late to register

        uint256 owed = claim.outstanding();
        assertEq(owed, A + B - (B * 30 days) / 90 days);
        uint256 seasonsBefore = token.balanceOf(address(seasonsVest));
        vm.prank(makeAddr("anyone"));
        uint256 swept = claim.sweep();
        assertEq(swept, C + D); // carol and dave never registered
        assertEq(token.balanceOf(address(seasonsVest)), seasonsBefore + C + D);
        assertEq(token.balanceOf(founder), 600_000e18); // founder got nothing

        // Registered wallets still collect after the sweep.
        claim.claim(alice, 0, new bytes32[](0));
        claim.claim(bob, 0, new bytes32[](0));
        assertEq(token.balanceOf(alice), A);
        assertEq(token.balanceOf(bob), B);
        assertEq(token.balanceOf(address(claim)), 0);

        vm.expectRevert(An0nClaim.NothingToSweep.selector);
        claim.sweep();
    }

    function test_noRootForAYear_everythingGoesToSeasons() public {
        skip(364 days);
        vm.expectRevert(An0nClaim.NotYet.selector);
        claim.sweep();
        skip(1 days);
        vm.prank(founder);
        vm.expectRevert(An0nClaim.TooLate.selector);
        claim.setRoot(root);
        claim.sweep();
        assertEq(token.balanceOf(address(seasonsVest)), 300_000e18);
    }

    // ── Vesting ────────────────────────────────────────────────────────────────────────────────────────────────

    function test_founderGetsNothingBeforeMonth12_thenLinear() public {
        address t = address(token);
        skip(365 days - 1);
        assertEq(founderVest.releasable(t), 0);
        founderVest.release(t);
        assertEq(token.balanceOf(founder), 600_000e18);

        skip(1 + 365 days / 2);
        assertApproxEqAbs(founderVest.releasable(t), 50_000e18, 1e18);
        skip(365 days);
        founderVest.release(t);
        assertEq(token.balanceOf(founder), 700_000e18);
    }

    function test_seasonsLockedForAYear_thenAll() public {
        address t = address(token);
        skip(365 days - 1);
        assertEq(seasonsVest.releasable(t), 0);
        skip(1);
        seasonsVest.release(t);
        assertEq(token.balanceOf(seasonsWallet), 200_000e18);
    }

    // ── Liquidity lock ─────────────────────────────────────────────────────────────────────────────────────────

    function test_lpLock_manyPositions_eachWithItsOwnUnlock() public {
        pm.mint(founder, 1);
        pm.mint(founder, 2);
        pm.mint(founder, 3);
        vm.startPrank(founder);
        pm.safeTransferFrom(founder, address(lock), 1); // launch position
        skip(30 days);
        pm.safeTransferFrom(founder, address(lock), 2); // a top-up a month later
        skip(400 days);
        pm.safeTransferFrom(founder, address(lock), 3); // a top-up after the launch unlock
        vm.stopPrank();

        assertEq(lock.unlockAt(1), launch + 365 days);
        assertEq(lock.unlockAt(2), launch + 30 days + 365 days);
        assertEq(lock.unlockAt(3), launch + 430 days + 365 days);
        assertEq(lock.count(), 3);

        // Fees, on every position, to the owner only, and never a real decrease.
        for (uint256 id = 1; id <= 3; id++) {
            vm.prank(founder);
            lock.collect(id);
            assertEq(pm.lastRecipient(), founder);
            assertEq(pm.lastLiquidity(), 0);
            assertEq(pm.lastActions(), hex"0111"); // DECREASE_LIQUIDITY, TAKE_PAIR
        }
        vm.prank(alice);
        vm.expectRevert(An0nLPLock.NotOwner.selector);
        lock.collect(1);

        // Now = launch + 430 days: 1 and 2 are open, 3 is not.
        vm.startPrank(founder);
        lock.withdraw(1, founder);
        lock.withdraw(2, founder);
        vm.expectRevert(abi.encodeWithSelector(An0nLPLock.Locked.selector, launch + 795 days));
        lock.withdraw(3, founder);
        vm.stopPrank();
        assertEq(pm.ownerOf(1), founder);
        assertEq(pm.ownerOf(3), address(lock));
    }

    function test_lpLock_noWithdrawBeforeUnlock_evenForOwner() public {
        pm.mint(founder, 7);
        vm.prank(founder);
        pm.safeTransferFrom(founder, address(lock), 7);
        skip(365 days - 1);
        vm.prank(founder);
        vm.expectRevert(abi.encodeWithSelector(An0nLPLock.Locked.selector, launch + 365 days));
        lock.withdraw(7, founder);
        vm.prank(alice);
        vm.expectRevert(An0nLPLock.NotOwner.selector);
        lock.withdraw(7, alice);
    }

    function test_lpLock_plainTransferCanBeRegistered_notTwice() public {
        pm.mint(founder, 9);
        vm.prank(founder);
        pm.transferFrom(founder, address(lock), 9); // no callback
        assertEq(lock.unlockAt(9), 0);
        lock.register(9);
        assertEq(lock.unlockAt(9), launch + 365 days);
        vm.expectRevert(An0nLPLock.AlreadyLocked.selector);
        lock.register(9);
    }

    function test_lpLock_onlyAcceptsPositions() public {
        vm.expectRevert(An0nLPLock.NotPositionManager.selector);
        lock.onERC721Received(alice, alice, 1, "");
    }

    /// @notice Every way of getting a position out of the lock before its unlock time fails, for the owner too.
    function testFuzz_lpLock_noWayOutBeforeUnlock(uint256 t, address caller) public {
        pm.mint(founder, 11);
        vm.prank(founder);
        pm.safeTransferFrom(founder, address(lock), 11);
        t = bound(t, 0, 365 days - 1);
        skip(t);

        // withdraw: Locked for the owner, NotOwner for anyone else
        vm.prank(founder);
        vm.expectRevert(abi.encodeWithSelector(An0nLPLock.Locked.selector, launch + 365 days));
        lock.withdraw(11, founder);
        vm.assume(caller != founder);
        vm.prank(caller);
        vm.expectRevert(An0nLPLock.NotOwner.selector);
        lock.withdraw(11, caller);

        // collect: owner only, and it only ever asks for a zero decrease
        vm.prank(caller);
        vm.expectRevert(An0nLPLock.NotOwner.selector);
        lock.collect(11);
        vm.prank(founder);
        lock.collect(11);
        assertEq(pm.lastLiquidity(), 0);

        // the position manager itself: nobody but the lock may move the NFT
        vm.prank(founder);
        vm.expectRevert();
        pm.transferFrom(address(lock), founder, 11);

        // the lock has nothing else to call: no decrease, approve, operator, subscriber, transfer, batch or fallback
        bytes[9] memory calls = [
            abi.encodeWithSignature("decreaseLiquidity(uint256,uint256)", 11, 1),
            abi.encodeWithSignature("modifyLiquidities(bytes,uint256)", "", 0),
            abi.encodeWithSignature("approve(address,uint256)", founder, 11),
            abi.encodeWithSignature("setApprovalForAll(address,bool)", founder, true),
            abi.encodeWithSignature("subscribe(uint256,address,bytes)", 11, founder, ""),
            abi.encodeWithSignature("transferFrom(address,address,uint256)", address(lock), founder, 11),
            abi.encodeWithSignature("execute(address,bytes)", address(pm), ""),
            abi.encodeWithSignature("multicall(bytes[])", new bytes[](0)),
            bytes("")
        ];
        for (uint256 i; i < calls.length; i++) {
            vm.prank(founder);
            (bool ok,) = address(lock).call(calls[i]);
            assertFalse(ok);
        }
        vm.deal(founder, 1 ether);
        vm.prank(founder);
        (bool paid,) = address(lock).call{value: 1}("");
        assertFalse(paid, "the lock takes no HYPE");

        assertEq(pm.ownerOf(11), address(lock));
        assertEq(lock.unlockAt(11), launch + 365 days);
    }

    function test_lpLock_registerOnlyWhatItHolds() public {
        pm.mint(founder, 12);
        vm.expectRevert(An0nLPLock.NotHeld.selector);
        lock.register(12);
    }
}
