// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTestNoChecks} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTestNoChecks.sol";

import {ImpactSplitHook} from "src/hooks/ImpactSplitHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/**
 * @title ImpactSplitHandler
 * @notice Drives the hook the way the world does: traders swapping through a router in two pools that share both
 * currencies, liquidity arriving and leaving at random ranges, time passing, anyone settling escrows at any moment,
 * and traders withdrawing with any key, including a key that names one currency twice.
 *
 * @dev The handler is the router's owner and pays for every swap, while hookData names who the escrow belongs to:
 * one of three traders, nobody, or the zero address. That is exactly the attribution a real router passes.
 *
 * Every action checks the hook against an independent model as it happens, and records a broken rule in a flag the
 * invariants read, because an assertion inside a handler would only end that one call.
 */
contract ImpactSplitHandler is CommonBase, StdCheats, StdUtils {
    using StateLibrary for IPoolManager;

    uint256 internal constant BPS = 10_000;
    int24 internal constant BAND = 20_000;

    struct Position {
        uint256 pool;
        int24 lower;
        int24 upper;
        uint128 liquidity;
    }

    IPoolManager public immutable manager;
    ImpactSplitHook public immutable hook;
    PoolSwapTest public immutable swapRouter;
    PoolModifyLiquidityTestNoChecks public immutable lpRouter;
    Currency public immutable currency0;
    Currency public immutable currency1;

    PoolKey[2] internal keys;
    address[3] public traders = [address(0xA11CE), address(0xB0B), address(0xCA401)];

    // ---- the model ----
    mapping(uint256 => uint256[]) internal open;
    mapping(uint256 => uint256) public closed;
    uint256[2] public escrowed;
    uint256[2] public owed;
    Position[] internal positions;

    // ---- broken rules ----
    bool public badCharge;
    bool public badEscrow;
    bool public badSettle;
    bool public badRefusal;
    bool public badWithdraw;
    bool public badLookup;

    // ---- coverage ----
    uint256 public calls;
    uint256 public opened;
    uint256 public uncharged;
    uint256 public exactOutCharged;
    uint256 public unnamedPayers;
    uint256 public settledHeld;
    uint256 public settledRefunded;
    uint256 public settledSplit;
    uint256 public refusedEarly;
    uint256 public refusedEmpty;
    uint256 public withdrawals;
    uint256 public doubleKeyWithdrawals;
    uint256 public emptyWithdrawals;
    uint256 public swapReverts;
    uint256 public liquidityReverts;

    modifier counted() {
        calls++;
        _;
    }

    constructor(IPoolManager _manager, ImpactSplitHook _hook, PoolKey memory a, PoolKey memory b) {
        manager = _manager;
        hook = _hook;
        keys[0] = a;
        keys[1] = b;
        currency0 = a.currency0;
        currency1 = a.currency1;
        swapRouter = new PoolSwapTest(_manager);
        lpRouter = new PoolModifyLiquidityTestNoChecks(_manager);

        address[2] memory tokens = [Currency.unwrap(currency0), Currency.unwrap(currency1)];
        for (uint256 i; i < 2; i++) {
            MockERC20(tokens[i]).mint(address(this), 2 ** 200);
            MockERC20(tokens[i]).approve(address(swapRouter), type(uint256).max);
            MockERC20(tokens[i]).approve(address(lpRouter), type(uint256).max);
        }
    }

    // =================================================================================================================
    // actions
    // =================================================================================================================

    /**
     * @notice Swap toward a random price in the band, naming one of three traders, nobody, or the zero address.
     * @dev Checks the charge against BaseHookFee's arithmetic at the hook's own fee for the move, and the escrow it
     * opens field by field.
     */
    function swap(uint256 poolSeed, uint256 payerSeed, bool zeroForOne, bool exactIn, uint256 amountSeed, int256 tgt)
        external
        counted
    {
        uint256 p = poolSeed % 2;
        (uint160 price, int24 tickBefore,,) = manager.getSlot0(keys[p].toId());

        // Compared as prices, not ticks: a price resting on a tick it crossed downward reads as the tick below.
        int24 target = int24(bound(tgt, -BAND, BAND));
        if (!_ahead(zeroForOne, target, price)) target = zeroForOne ? -BAND : BAND;
        if (!_ahead(zeroForOne, target, price)) return;

        uint256 who = payerSeed % 5;
        bytes memory hookData = who < 3 ? abi.encode(traders[who]) : who == 3 ? bytes("") : abi.encode(address(0));
        address payer = who < 3 ? traders[who] : address(swapRouter);

        _swap(
            p,
            payer,
            hookData,
            zeroForOne,
            exactIn,
            amountSeed % 10 == 0 ? bound(amountSeed, 1, 1e12) : bound(amountSeed, 1e12, 8e18),
            target,
            tickBefore
        );
        if (who >= 3) unnamedPayers++;
    }

    function _ahead(bool zeroForOne, int24 target, uint160 price) internal pure returns (bool) {
        uint160 limit = TickMath.getSqrtPriceAtTick(target);
        return zeroForOne ? limit < price : limit > price;
    }

    /// @dev One swap's context, carried from before the call to the checks after it.
    struct Swap {
        uint256 p;
        address payer;
        bool zeroForOne;
        bool exactIn;
        int24 tickBefore;
        uint256 count;
        uint256 held0;
        uint256 held1;
    }

    function _swap(
        uint256 p,
        address payer,
        bytes memory hookData,
        bool zeroForOne,
        bool exactIn,
        uint256 amount,
        int24 target,
        int24 tickBefore
    ) internal {
        Swap memory s = Swap(p, payer, zeroForOne, exactIn, tickBefore, hook.escrowCount(keys[p].toId()), 0, 0);
        (s.held0, s.held1) = _claims();

        try swapRouter.swap(
            keys[p],
            SwapParams(zeroForOne, exactIn ? -int256(amount) : int256(amount), TickMath.getSqrtPriceAtTick(target)),
            PoolSwapTest.TestSettings(false, false),
            hookData
        ) returns (
            BalanceDelta delta
        ) {
            _checkCharge(s, delta);
        } catch {
            swapReverts++;
        }
    }

    function _checkCharge(Swap memory s, BalanceDelta delta) internal {
        PoolKey memory key = keys[s.p];

        // BaseHookFee charges the unspecified side: the output of an exact-in swap, the input of an exact-out one.
        bool inOne = s.exactIn == s.zeroForOne;
        int128 seen = inOne ? delta.amount1() : delta.amount0();
        uint256 u = uint256(int256(seen < 0 ? -seen : seen));

        (, int24 tickAfter,,) = manager.getSlot0(key.toId());
        uint24 fee = hook.impactFeeFor(key, _abs(int256(tickAfter) - int256(s.tickBefore)));

        (uint256 now0, uint256 now1) = _claims();
        if (inOne ? now0 != s.held0 : now1 != s.held1) badCharge = true;
        uint256 charged = inOne ? now1 - s.held1 : now0 - s.held0;

        // The router sees the pool's amount less the charge on the way out, or plus it on the way in.
        if (charged != FullMath.mulDiv(s.exactIn ? u + charged : u - charged, fee, 1e6)) badCharge = true;

        if (charged == 0) {
            if (hook.escrowCount(key.toId()) != s.count) badEscrow = true;
            uncharged++;
            return;
        }

        if (hook.escrowCount(key.toId()) != s.count + 1) badEscrow = true;
        ImpactSplitHook.Escrow memory e = _escrowOf(s.p, s.count);
        if (
            e.payer != s.payer || Currency.unwrap(e.currency) != Currency.unwrap(inOne ? currency1 : currency0)
                || e.amount != charged || e.tickBefore != s.tickBefore || e.tickAfter != tickAfter
                || e.settleAt != block.timestamp + _window(s.p)
        ) badEscrow = true;

        open[s.p].push(s.count);
        escrowed[inOne ? 1 : 0] += charged;
        opened++;
        if (!s.exactIn) exactOutCharged++;
    }

    /**
     * @notice Settle a random open escrow, sometimes after a short wait.
     * @dev Every outcome is checked: a success must split the escrow exactly by the model's verdict, credit the refund,
     * and raise the pool's fee growth by exactly the donation; a refusal is only allowed before settleAt, or when a
     * share is owed and nobody is in range.
     */
    function settle(uint256 poolSeed, uint256 indexSeed, uint256 waitSeed) external counted {
        uint256 p = poolSeed % 2;
        if (waitSeed % 2 == 0) vm.warp(block.timestamp + bound(waitSeed, 0, 90 minutes));
        if (open[p].length == 0) return;

        // A third of the time the newest escrow, which is the one most likely still inside its window.
        _settleAt(p, indexSeed % 3 == 0 ? open[p].length - 1 : indexSeed % open[p].length);
    }

    /**
     * @notice A trader's swap, a return by a random share of the move (none, part, all, or past where it started),
     * the window, and a settlement: the path from a charge to each kind of verdict, walked on purpose.
     */
    function roundTrip(uint256 poolSeed, uint256 traderSeed, bool zeroForOne, uint256 amountSeed, uint256 backSeed)
        external
        counted
    {
        uint256 p = poolSeed % 2;
        (uint160 price, int24 start,,) = manager.getSlot0(keys[p].toId());
        int24 edge = zeroForOne ? -BAND : BAND;
        if (!_ahead(zeroForOne, edge, price)) return;

        address trader = traders[traderSeed % 3];
        uint256 before = open[p].length;
        _swap(p, trader, abi.encode(trader), zeroForOne, true, bound(amountSeed, 5e17, 8e18), edge, start);
        if (open[p].length > before) _returnAndSettle(p, open[p].length - 1, zeroForOne, start, backSeed);
    }

    function _returnAndSettle(uint256 p, uint256 k, bool zeroForOne, int24 start, uint256 backSeed) internal {
        (uint160 moved, int24 reached,,) = manager.getSlot0(keys[p].toId());
        int256 back = (int256(reached) - int256(start)) * int256(bound(backSeed, 0, 150)) / 100;
        int24 target = int24(bound(int256(reached) - back, -BAND, BAND));
        if (back != 0 && _ahead(!zeroForOne, target, moved)) {
            _swap(p, address(swapRouter), "", !zeroForOne, true, 1e22, target, reached);
        }

        // Sometimes somebody tries before the window ends first, which must be refused and change nothing.
        if (backSeed % 3 == 0) _settleAt(p, k);
        vm.warp(block.timestamp + _window(p));
        _settleAt(p, k);
    }

    function _settleAt(uint256 p, uint256 k) internal {
        Expect memory x = _expect(p, open[p][k]);

        try hook.settle(keys[p], x.index) {
            _checkSettled(p, x);
            open[p][k] = open[p][open[p].length - 1];
            open[p].pop();
        } catch (bytes memory err) {
            _checkRefused(x, err);
        }
    }

    /// @dev Everything a settlement is checked against, read before it runs.
    struct Expect {
        uint256 index;
        ImpactSplitHook.Escrow e;
        uint256 survived;
        uint256 toProviders;
        uint256 refunded;
        uint128 liquidity;
        bool zero;
        uint256 refundBefore;
        uint256 growth0;
        uint256 growth1;
        uint256 claimsBefore;
    }

    function _expect(uint256 p, uint256 index) internal returns (Expect memory x) {
        PoolId id = keys[p].toId();
        x.index = index;
        x.e = _escrowOf(p, index);

        (, int24 tick,,) = manager.getSlot0(id);
        x.survived = _survived(x.e, tick);
        if (hook.survivedBps(keys[p], index) != x.survived) badSettle = true;

        x.toProviders = (uint256(x.e.amount) * x.survived) / BPS;
        x.refunded = x.e.amount - x.toProviders;
        x.liquidity = manager.getLiquidity(id);
        x.zero = Currency.unwrap(x.e.currency) == Currency.unwrap(currency0);
        x.refundBefore = hook.refundOf(x.e.payer, x.e.currency);
        (x.growth0, x.growth1) = manager.getFeeGrowthGlobals(id);
        x.claimsBefore = manager.balanceOf(address(hook), x.e.currency.toId());
    }

    function _checkSettled(uint256 p, Expect memory x) internal {
        (uint256 after0, uint256 after1) = manager.getFeeGrowthGlobals(keys[p].toId());
        uint256 grown = x.toProviders == 0 ? 0 : FullMath.mulDiv(x.toProviders, FixedPoint128.Q128, x.liquidity);
        if (
            block.timestamp < x.e.settleAt || _escrowOf(p, x.index).payer != address(0)
                || hook.refundOf(x.e.payer, x.e.currency) != x.refundBefore + x.refunded
                || manager.balanceOf(address(hook), x.e.currency.toId()) != x.claimsBefore - x.toProviders
                || after0 - x.growth0 != (x.zero ? grown : 0) || after1 - x.growth1 != (x.zero ? 0 : grown)
        ) badSettle = true;

        closed[p]++;
        escrowed[x.zero ? 0 : 1] -= x.e.amount;
        owed[x.zero ? 0 : 1] += x.refunded;
        if (x.survived == BPS) settledHeld++;
        else if (x.survived == 0) settledRefunded++;
        else settledSplit++;
    }

    function _checkRefused(Expect memory x, bytes memory err) internal {
        if (block.timestamp < x.e.settleAt) {
            if (keccak256(err) != keccak256(abi.encodeWithSelector(ImpactSplitHook.TooSoon.selector, x.e.settleAt))) {
                badRefusal = true;
            }
            refusedEarly++;
        } else if (x.toProviders > 0 && x.liquidity == 0) {
            if (bytes4(err) != Pool.NoLiquidityToReceiveFees.selector) badRefusal = true;
            refusedEmpty++;
        } else {
            badRefusal = true;
        }
    }

    /**
     * @notice Settling an escrow that was never opened, or one already closed, is refused, and changes nothing.
     */
    function settleNothing(uint256 poolSeed, bool alreadyClosed) external counted {
        uint256 p = poolSeed % 2;
        PoolKey memory key = keys[p];
        uint256 count = hook.escrowCount(key.toId());
        uint256 index = count;
        if (alreadyClosed) {
            for (uint256 i; i < count; i++) {
                if (_escrowOf(p, i).payer == address(0)) {
                    index = i;
                    break;
                }
            }
        }
        (uint256 held0, uint256 held1) = _claims();
        try hook.settle(key, index) {
            badLookup = true;
        } catch (bytes memory err) {
            if (bytes4(err) != ImpactSplitHook.NoSuchEscrow.selector) badLookup = true;
        }
        (uint256 now0, uint256 now1) = _claims();
        if (now0 != held0 || now1 != held1) badLookup = true;
    }

    /**
     * @notice A trader withdraws with either pool's key, or with a key that names one currency twice.
     * @dev Pays exactly what is owed in each currency the key names, once, zeroes it, and nothing else.
     */
    function withdraw(uint256 traderSeed, uint256 keySeed) external counted {
        address trader = traders[traderSeed % 3];
        uint256 r0 = hook.refundOf(trader, currency0);
        uint256 r1 = hook.refundOf(trader, currency1);

        // Half the time the key names one currency twice: the one the trader is owed, when they are owed one.
        uint256 kind = keySeed % 4;
        if (kind >= 2) kind = r0 > 0 && (r1 == 0 || keySeed % 8 < 4) ? 2 : r1 > 0 ? 3 : kind;
        PoolKey memory key = kind < 2 ? keys[kind] : keys[0];
        if (kind == 2) key.currency1 = currency0;
        if (kind == 3) key.currency0 = currency1;
        uint256 pay0 = kind == 3 ? 0 : r0;
        uint256 pay1 = kind == 2 ? 0 : r1;

        uint256 bal0 = currency0.balanceOf(trader);
        uint256 bal1 = currency1.balanceOf(trader);
        (uint256 held0, uint256 held1) = _claims();

        vm.prank(trader);
        try hook.withdraw(key) {
            (uint256 now0, uint256 now1) = _claims();
            if (
                pay0 + pay1 == 0 || currency0.balanceOf(trader) != bal0 + pay0
                    || currency1.balanceOf(trader) != bal1 + pay1 || held0 - now0 != pay0 || held1 - now1 != pay1
                    || hook.refundOf(trader, currency0) != r0 - pay0 || hook.refundOf(trader, currency1) != r1 - pay1
            ) badWithdraw = true;
            owed[0] -= pay0;
            owed[1] -= pay1;
            withdrawals++;
            if (kind >= 2) doubleKeyWithdrawals++;
        } catch (bytes memory err) {
            if (pay0 + pay1 != 0 || bytes4(err) != ImpactSplitHook.NothingToWithdraw.selector) badWithdraw = true;
            emptyWithdrawals++;
        }
    }

    /// @notice Liquidity arrives at a random range, sometimes far from the price, so the price can run past all of it.
    function addLiquidity(uint256 poolSeed, int256 lowerSeed, uint256 spanSeed, uint256 liquiditySeed)
        external
        counted
    {
        uint256 p = poolSeed % 2;
        int24 spacing = keys[p].tickSpacing;
        int24 lower = int24(bound(lowerSeed, -BAND / spacing, BAND / spacing - 1)) * spacing;
        int24 upper = lower + int24(int256(bound(spanSeed, 1, 400))) * spacing;
        if (upper > BAND + 4_000) upper = BAND + 4_000;
        uint128 liquidity = uint128(bound(liquiditySeed, 1e16, 2e19));

        try lpRouter.modifyLiquidity(
            keys[p], ModifyLiquidityParams(lower, upper, int256(uint256(liquidity)), bytes32(0)), ""
        ) {
            positions.push(Position(p, lower, upper, liquidity));
        } catch {
            liquidityReverts++;
        }
    }

    /// @notice Liquidity leaves, part or all of a position, which is how a range ends up empty.
    function removeLiquidity(uint256 positionSeed, uint256 fractionSeed) external counted {
        if (positions.length == 0) return;
        uint256 i = positionSeed % positions.length;
        Position memory pos = positions[i];
        uint128 out = fractionSeed % 3 == 0 ? pos.liquidity : uint128(bound(fractionSeed, 1, pos.liquidity));

        try lpRouter.modifyLiquidity(
            keys[pos.pool], ModifyLiquidityParams(pos.lower, pos.upper, -int256(uint256(out)), bytes32(0)), ""
        ) {
            if (out == pos.liquidity) {
                positions[i] = positions[positions.length - 1];
                positions.pop();
            } else {
                positions[i].liquidity = pos.liquidity - out;
            }
        } catch {
            liquidityReverts++;
        }
    }

    function warp(uint256 secondsSeed) external counted {
        vm.warp(block.timestamp + bound(secondsSeed, 1 minutes, 3 hours));
    }

    // =================================================================================================================
    // the endgame, run under a snapshot by the test
    // =================================================================================================================

    /**
     * @notice Liquidity everywhere, past every window: every open escrow settles, every trader withdraws everything,
     * and the hook is left holding only refunds that belong to the router, which has no way to withdraw them.
     */
    function endgame() external {
        for (uint256 p; p < 2; p++) {
            int24 spacing = keys[p].tickSpacing;
            lpRouter.modifyLiquidity(
                keys[p],
                ModifyLiquidityParams(
                    TickMath.minUsableTick(spacing), TickMath.maxUsableTick(spacing), 1e18, bytes32(0)
                ),
                ""
            );
        }
        vm.warp(block.timestamp + 2 hours);

        for (uint256 p; p < 2; p++) {
            uint256 count = hook.escrowCount(keys[p].toId());
            for (uint256 i; i < count; i++) {
                if (_escrowOf(p, i).payer != address(0)) hook.settle(keys[p], i);
            }
        }

        for (uint256 t; t < 3; t++) {
            if (hook.refundOf(traders[t], currency0) + hook.refundOf(traders[t], currency1) == 0) continue;
            vm.prank(traders[t]);
            hook.withdraw(keys[0]);
        }

        Currency[2] memory currencies = [currency0, currency1];
        for (uint256 c; c < 2; c++) {
            require(
                manager.balanceOf(address(hook), currencies[c].toId())
                    == hook.refundOf(address(swapRouter), currencies[c]),
                "the hook ends holding only the router's refunds"
            );
        }
    }

    // =================================================================================================================
    // views
    // =================================================================================================================

    function openCount(uint256 p) external view returns (uint256) {
        return open[p].length;
    }

    /// @notice The sum of open escrow amounts in currency `c`, read from the hook, over the escrows the model holds open.
    function hookEscrowed(uint256 c) external view returns (uint256 sum) {
        Currency currency = c == 0 ? currency0 : currency1;
        for (uint256 p; p < 2; p++) {
            for (uint256 k; k < open[p].length; k++) {
                ImpactSplitHook.Escrow memory e = _escrowOf(p, open[p][k]);
                if (Currency.unwrap(e.currency) == Currency.unwrap(currency)) sum += e.amount;
            }
        }
    }

    /// @notice The sum of every refund the hook records in currency `c`, across everyone who can be owed one.
    function hookOwed(uint256 c) external view returns (uint256 sum) {
        Currency currency = c == 0 ? currency0 : currency1;
        for (uint256 t; t < 3; t++) {
            sum += hook.refundOf(traders[t], currency);
        }
        sum += hook.refundOf(address(swapRouter), currency);
    }

    /// @notice Whether every escrow the model holds open is open in the hook.
    function openEscrowsAreOpen() external view returns (bool) {
        for (uint256 p; p < 2; p++) {
            for (uint256 k; k < open[p].length; k++) {
                if (_escrowOf(p, open[p][k]).payer == address(0)) return false;
            }
        }
        return true;
    }

    function poolKeyAt(uint256 p) external view returns (PoolKey memory) {
        return keys[p];
    }

    function _claims() internal view returns (uint256, uint256) {
        return (manager.balanceOf(address(hook), currency0.toId()), manager.balanceOf(address(hook), currency1.toId()));
    }

    function _escrowOf(uint256 p, uint256 index) internal view returns (ImpactSplitHook.Escrow memory e) {
        (address payer, Currency currency, uint128 amount, int24 tickBefore, int24 tickAfter, uint64 settleAt) =
            hook.escrowOf(keys[p].toId(), index);
        e = ImpactSplitHook.Escrow(payer, currency, amount, tickBefore, tickAfter, settleAt);
    }

    function _window(uint256 p) internal view returns (uint256 window) {
        (,, uint32 seconds_,) = hook.configOf(keys[p].toId());
        window = seconds_;
    }

    /// @dev The model's verdict, written from the spec rather than copied: the share of the move still standing.
    function _survived(ImpactSplitHook.Escrow memory e, int24 tickNow) internal pure returns (uint256) {
        int256 moved = int256(e.tickAfter) - int256(e.tickBefore);
        int256 remains = int256(tickNow) - int256(e.tickBefore);
        if (moved == 0 || remains == 0 || (moved > 0) != (remains > 0)) return 0;
        uint256 kept = _abs(remains);
        uint256 magnitude = _abs(moved);
        return kept >= magnitude ? BPS : (kept * BPS) / magnitude;
    }

    function _abs(int256 value) internal pure returns (uint256) {
        return uint256(value < 0 ? -value : value);
    }
}

/**
 * @title ImpactSplitInvariantTest
 * @notice The properties the hook stakes its name on, held under random traffic in two pools that share currencies.
 *
 * @dev
 * - Every claim the hook holds is accounted for: per currency, its ERC-6909 balance equals the open escrows plus the
 *   refunds it records, and both match an independent model.
 * - Every charge is BaseHookFee's premium at the hook's fee for the move the swap made, escrowed whole, in the
 *   unspecified currency, against the payer hookData named (or the router, when it named nobody or the zero address).
 * - Every settlement splits the escrow by the share of the move still standing, credits the refund, and donates the
 *   rest so the pool's fee growth rises by exactly that amount. A settlement is refused only before its window ends,
 *   or when the providers are owed a share and nobody is in range.
 * - Every withdrawal pays exactly what is owed in each currency the key names, once, including a key that names one
 *   currency twice.
 * - The hook never refuses a swap the pool would take, nor any liquidity change.
 * - Nothing is stranded: with liquidity in range and every window passed, every escrow settles, every trader withdraws
 *   everything, and the hook holds only the refunds of a router that has no way to collect them.
 *
 * forge-config: default.invariant.depth = 400
 */
contract ImpactSplitInvariantTest is ForgeTest {
    using StateLibrary for IPoolManager;

    ImpactSplitHook internal hook;
    ImpactSplitHandler internal handler;

    uint160 internal constant FLAGS = uint160(
        Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public {
        setUpForge();
        vm.warp(1_000_000);

        hook = ImpactSplitHook(
            deployHookTo("src/hooks/ImpactSplitHook.sol:ImpactSplitHook", FLAGS, abi.encode(address(manager)))
        );

        PoolKey memory a = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        PoolKey memory b = PoolKey(currency0, currency1, 500, 10, IHooks(address(hook)));
        hook.configure(a, ImpactSplitHook.Config(50_000, 200, 1 hours, 5));
        hook.configure(b, ImpactSplitHook.Config(100_000, 50, 30 minutes, 0));

        PoolKey[2] memory pools = [a, b];
        for (uint256 p; p < 2; p++) {
            manager.initialize(pools[p], SQRT_PRICE_1_1);
            modifyLiquidityRouter.modifyLiquidity(
                pools[p], ModifyLiquidityParams(-12000, 12000, 1e19, bytes32(0)), ZERO_BYTES
            );
        }

        handler = new ImpactSplitHandler(manager, hook, a, b);

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = ImpactSplitHandler.swap.selector;
        selectors[1] = ImpactSplitHandler.settle.selector;
        selectors[2] = ImpactSplitHandler.settleNothing.selector;
        selectors[3] = ImpactSplitHandler.withdraw.selector;
        selectors[4] = ImpactSplitHandler.addLiquidity.selector;
        selectors[5] = ImpactSplitHandler.removeLiquidity.selector;
        selectors[6] = ImpactSplitHandler.warp.selector;
        selectors[7] = ImpactSplitHandler.roundTrip.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// @notice Every claim the hook holds is an open escrow or a recorded refund, and the model agrees on both.
    function invariant_everyClaimIsAccountedFor() public view {
        Currency[2] memory currencies = [currency0, currency1];
        for (uint256 c; c < 2; c++) {
            uint256 escrowed = handler.escrowed(c);
            uint256 owed = handler.owed(c);
            assertEq(handler.hookEscrowed(c), escrowed, "the hook's open escrows match the model");
            assertEq(handler.hookOwed(c), owed, "the hook's refunds match the model");
            assertEq(
                manager.balanceOf(address(hook), currencies[c].toId()),
                escrowed + owed,
                "claims are open escrows plus refunds, exactly"
            );
            assertEq(currencies[c].balanceOf(address(hook)), 0, "and the hook never holds a loose token");
        }
    }

    /// @notice Every escrow ever opened is either open in both the hook and the model, or closed in both.
    function invariant_noEscrowGoesMissing() public view {
        assertTrue(handler.openEscrowsAreOpen(), "every escrow the model holds open is open in the hook");
        for (uint256 p; p < 2; p++) {
            assertEq(
                handler.openCount(p) + handler.closed(p),
                hook.escrowCount(handler.poolKeyAt(p).toId()),
                "open plus closed is everything ever opened"
            );
        }
    }

    function invariant_theRulesWereNeverBroken() public view {
        assertFalse(handler.badCharge(), "a charge was not BaseHookFee's premium at the hook's fee for the move");
        assertFalse(handler.badEscrow(), "an escrow recorded the wrong payer, currency, amount, ticks or deadline");
        assertFalse(handler.badSettle(), "a settlement split, credited or donated the wrong amount");
        assertFalse(handler.badRefusal(), "a settlement was refused outside the two rules that allow it");
        assertFalse(
            handler.badWithdraw(), "a withdrawal paid the wrong amount, or was refused while something was owed"
        );
        assertFalse(handler.badLookup(), "an escrow that does not exist was settled");
        assertEq(handler.swapReverts(), 0, "the hook reverted a swap the pool should have taken");
        assertEq(handler.liquidityReverts(), 0, "liquidity was refused, though the hook has no say in it");
    }

    /// @notice Coverage, so a run that never reached a path cannot pass vacuously, and the liveness endgame.
    function afterInvariant() public {
        if (handler.calls() < 100) return;
        assertGt(handler.opened(), 0, "no swap was ever charged");
        assertGt(handler.uncharged(), 0, "no swap was ever free");
        assertGt(handler.exactOutCharged(), 0, "no exact-out swap was ever charged");
        assertGt(handler.unnamedPayers(), 0, "no swap ever named nobody");
        assertGt(handler.settledHeld(), 0, "no move ever held to settlement");
        assertGt(handler.settledRefunded(), 0, "no move ever came all the way back");
        assertGt(handler.settledSplit(), 0, "no settlement ever split a charge");
        assertGt(handler.refusedEarly(), 0, "no settlement was ever refused as too soon");
        assertGt(handler.withdrawals(), 0, "nobody ever withdrew");
        assertGt(handler.doubleKeyWithdrawals(), 0, "nobody ever withdrew with a key naming one currency twice");
        assertGt(handler.emptyWithdrawals(), 0, "no empty withdrawal was ever refused");

        uint256 snapshot = vm.snapshotState();
        handler.endgame();
        vm.revertToState(snapshot);
    }
}
