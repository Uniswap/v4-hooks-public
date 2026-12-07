// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    IFluidDexV2,
    IFluidDexV2SwapModule,
    IFluidDexV2Callbacks,
    IFluidDexV2Errors,
    IFluidDexV2AdminModule
} from "../../../../src/aggregator-hooks/implementations/FluidDexV2/interfaces/IFluidDexV2.sol";

/// @notice Stand-in for a D3 / D4 admin module: reports the dex type and Liquidity it was built for
contract MockFluidDexV2AdminModule is IFluidDexV2AdminModule {
    uint256 public immutable dexType;
    address public immutable liquidity;

    constructor(uint256 dexType_, address liquidity_) {
        (dexType, liquidity) = (dexType_, liquidity_);
    }

    function getDexTypeAndLiquidityAddr() external view returns (uint256, address) {
        return (dexType, liquidity);
    }
}

/// @notice Fluid Liquidity stand-in: a raw storage reader and a possible `dexCallback` recipient
contract MockFluidLiquidity {
    mapping(bytes32 => uint256) public slots;

    function setSlot(bytes32 slot, uint256 value) external {
        slots[slot] = value;
    }

    function readFromStorage(bytes32 slot) external view returns (uint256) {
        return slots[slot];
    }

    receive() external payable {}
}

/// @notice Behavioural model of the Fluid DEX v2 base + D3/D4 swap module, as seen by an integrator.
/// @dev Mirrors the parts of `FluidDexV2` (main.sol) the hook relies on:
///      - `startOperation` calls back msg.sender, then reverts `PendingTransfersNotCleared(result)` if any pending
///        amount is left; a nested call reverts with empty data
///      - `operate(dexType, 1, swapIn | swapOut)` records the pending legs for msg.sender: D3 as supply (+input,
///        -output); D4 as Fluid's smart-debt legs (swapIn: input borrow -amountIn, output borrow +(out + fee) and
///        supply +fee; swapOut: input borrow -(in - fee) and supply +fee, output borrow +amountOut)
///      - `settle` resolves the type(int128).max sentinels to the pending amounts and moves net = supply - borrow;
///        inflows are pulled through `dexCallback` (ERC20, with a balance check) or msg.value (native, excess
///        refunded); outflows are paid to `to`
///      Pricing is a constant rate with a 1e6-based fee taken from the output (exact-in) / added to the input
///      (exact-out), rounded in the dex's favour. Fault switches drive the hook's defensive branches.
contract MockFluidDexV2 is IFluidDexV2Errors {
    address public constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    MockFluidLiquidity public immutable liquidity;

    mapping(bytes32 => uint256) public slots;
    mapping(address => mapping(address => int256)) public pendingSupply;
    mapping(address => mapping(address => int256)) public pendingBorrow;
    uint256 public pendingCount;
    bool public operationActive;

    // pricing
    uint256 public rateNum = 1;
    uint256 public rateDen = 1;
    uint256 public fee = 100; // 0.01%

    // fault switches
    uint256 public failErrorId; // operate reverts FluidDexV2D3D4Error(id)
    address public failSettleToken; // settle of this token reverts FluidDexV2D3D4Error(failSettleErrorId) before
    uint256 public failSettleErrorId; // moving tokens (e.g. Liquidity paused for it)
    bool public payInputToLiquidity; // dexCallback `to` is Liquidity instead of the dex
    bool public splitCallback; // pull the input in two dexCallback calls
    bool public skipCallback; // an ERC20 inflow settles without pulling anything (no callback, no balance check)
    address public callbackToOverride; // dexCallback `to` override
    address public callbackTokenOverride; // dexCallback `token` override
    int256 public callbackAmountDelta; // added to the dexCallback amount (over/under pull)
    uint256 public outputShortfall; // pays `outputShortfall` less than pending on outflows
    uint256 public nativeUnderconsume; // a native inflow consumes this much less than pending (refunding the rest)
    address public reenterTarget; // called (and its revert bubbled) inside operate
    bytes public reenterData;

    constructor(MockFluidLiquidity liquidity_) {
        liquidity = liquidity_;
    }

    // ── test setup ──────────────────────────────────────────────────────────

    function setSlot(bytes32 slot, uint256 value) external {
        slots[slot] = value;
    }

    function setRate(uint256 num, uint256 den, uint256 fee_) external {
        (rateNum, rateDen, fee) = (num, den, fee_);
    }

    function setFailErrorId(uint256 id) external {
        failErrorId = id;
    }

    function setFailSettle(address token, uint256 id) external {
        (failSettleToken, failSettleErrorId) = (token, id);
    }

    function setPayInputToLiquidity(bool v) external {
        payInputToLiquidity = v;
    }

    function setSkipCallback(bool v) external {
        skipCallback = v;
    }

    function setSplitCallback(bool v) external {
        splitCallback = v;
    }

    function setCallbackOverrides(address to, address token, int256 amountDelta) external {
        (callbackToOverride, callbackTokenOverride, callbackAmountDelta) = (to, token, amountDelta);
    }

    function setOutputShortfall(uint256 v) external {
        outputShortfall = v;
    }

    function setNativeUnderconsume(uint256 v) external {
        nativeUnderconsume = v;
    }

    function setReenter(address target, bytes calldata data) external {
        (reenterTarget, reenterData) = (target, data);
    }

    // ── IFluidDexV2 ─────────────────────────────────────────────────────────

    function readFromStorage(bytes32 slot) external view returns (uint256) {
        return slots[slot];
    }

    function startOperation(bytes calldata data) external returns (bytes memory result) {
        if (operationActive) revert();
        operationActive = true;
        result = IFluidDexV2Callbacks(msg.sender).startOperationCallback(data);
        if (pendingCount != 0) revert IFluidDexV2.PendingTransfersNotCleared(result);
        operationActive = false;
    }

    function operate(uint256 dexType, uint256 implementationId, bytes memory data) external returns (bytes memory) {
        require(operationActive, "no operation");
        require(implementationId == 1, "swap module only");
        if (failErrorId != 0) revert FluidDexV2D3D4Error(failErrorId);
        if (reenterTarget != address(0)) {
            (bool ok, bytes memory ret) = reenterTarget.call(reenterData);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }

        bytes4 selector = bytes4(data);
        bytes memory args = new bytes(data.length - 4);
        for (uint256 i; i < args.length; ++i) {
            args[i] = data[i + 4];
        }

        if (selector == IFluidDexV2SwapModule.swapIn.selector) {
            IFluidDexV2SwapModule.SwapInParams memory p = abi.decode(args, (IFluidDexV2SwapModule.SwapInParams));
            _requireInitialized(dexType, p.dexKey);
            uint256 gross = p.amountIn * rateNum / rateDen;
            uint256 out = gross * (1e6 - fee) / 1e6;
            require(out >= p.amountOutMin, "min out");
            (address tIn, address tOut) =
                p.swap0To1 ? (p.dexKey.token0, p.dexKey.token1) : (p.dexKey.token1, p.dexKey.token0);
            if (dexType == 4) {
                _addPendingBorrow(msg.sender, tIn, -int256(p.amountIn));
                _addPendingBorrow(msg.sender, tOut, int256(gross));
                _addPending(msg.sender, tOut, int256(gross - out));
            } else {
                _addPending(msg.sender, tIn, int256(p.amountIn));
                _addPending(msg.sender, tOut, -int256(out));
            }
            return abi.encode(out, uint256(0), uint256(0));
        }
        require(selector == IFluidDexV2SwapModule.swapOut.selector, "unknown selector");
        IFluidDexV2SwapModule.SwapOutParams memory q = abi.decode(args, (IFluidDexV2SwapModule.SwapOutParams));
        _requireInitialized(dexType, q.dexKey);
        uint256 gross = (q.amountOut * 1e6 + (1e6 - fee) - 1) / (1e6 - fee);
        uint256 amountIn = (gross * rateDen + rateNum - 1) / rateNum;
        require(amountIn <= q.amountInMax, "max in");
        (address ti, address to) = q.swap0To1 ? (q.dexKey.token0, q.dexKey.token1) : (q.dexKey.token1, q.dexKey.token0);
        if (dexType == 4) {
            uint256 inFee = amountIn - (q.amountOut * rateDen + rateNum - 1) / rateNum;
            _addPendingBorrow(msg.sender, ti, -int256(amountIn - inFee));
            _addPending(msg.sender, ti, int256(inFee));
            _addPendingBorrow(msg.sender, to, int256(q.amountOut));
        } else {
            _addPending(msg.sender, ti, int256(amountIn));
            _addPending(msg.sender, to, -int256(q.amountOut));
        }
        return abi.encode(amountIn, uint256(0), uint256(0));
    }

    function settle(address token, int256 supplyAmount, int256 borrowAmount, int256, address to, bool isCallback)
        external
        payable
    {
        require(operationActive, "no operation");
        if (supplyAmount == type(int128).max) supplyAmount = pendingSupply[msg.sender][token];
        if (borrowAmount == type(int128).max) borrowAmount = pendingBorrow[msg.sender][token];
        if (to == address(0)) to = msg.sender;
        int256 net = supplyAmount - borrowAmount;
        if (token == failSettleToken && net != 0) revert FluidDexV2D3D4Error(failSettleErrorId);
        _addPending(msg.sender, token, -supplyAmount);
        _addPendingBorrow(msg.sender, token, -borrowAmount);

        if (net > 0) {
            uint256 amount = uint256(net);
            if (token == NATIVE) {
                amount -= nativeUnderconsume;
                require(msg.value >= amount, "msg.value");
                if (msg.value > amount) _sendNative(msg.sender, msg.value - amount);
            } else if (!skipCallback) {
                require(isCallback, "callback mode only");
                address callbackTo = callbackToOverride != address(0)
                    ? callbackToOverride
                    : (payInputToLiquidity ? address(liquidity) : address(this));
                address callbackToken = callbackTokenOverride != address(0) ? callbackTokenOverride : token;
                uint256 pull = uint256(int256(amount) + callbackAmountDelta);
                uint256 before = IERC20(token).balanceOf(callbackTo);
                if (splitCallback && pull > 1) {
                    IFluidDexV2Callbacks(msg.sender).dexCallback(callbackToken, callbackTo, pull / 2);
                    IFluidDexV2Callbacks(msg.sender).dexCallback(callbackToken, callbackTo, pull - pull / 2);
                } else {
                    IFluidDexV2Callbacks(msg.sender).dexCallback(callbackToken, callbackTo, pull);
                }
                // Fluid checks the balance against what it asked for; with an under-pull fault the hook's own
                // InputNotFullyPaid check is what catches it
                require(IERC20(token).balanceOf(callbackTo) - before >= pull, "balance check");
            }
        } else if (net < 0) {
            uint256 amount = uint256(-net) - outputShortfall;
            if (token == NATIVE) _sendNative(to, amount);
            else require(IERC20(token).transfer(to, amount), "transfer");
        }
    }

    // ── internals ───────────────────────────────────────────────────────────

    function _requireInitialized(uint256 dexType, IFluidDexV2.DexKey memory key) internal view {
        bytes32 dexId = keccak256(abi.encode(key));
        bytes32 slot = keccak256(abi.encode(dexId, keccak256(abi.encode(bytes32(dexType), uint256(0)))));
        if (slots[slot] == 0) revert FluidDexV2D3D4Error(211001);
    }

    function _addPending(address user, address token, int256 delta) internal {
        int256 before = pendingSupply[user][token];
        int256 afterAmount = before + delta;
        pendingSupply[user][token] = afterAmount;
        if (before == 0 && afterAmount != 0) pendingCount++;
        else if (before != 0 && afterAmount == 0) pendingCount--;
    }

    function _addPendingBorrow(address user, address token, int256 delta) internal {
        int256 before = pendingBorrow[user][token];
        int256 afterAmount = before + delta;
        pendingBorrow[user][token] = afterAmount;
        if (before == 0 && afterAmount != 0) pendingCount++;
        else if (before != 0 && afterAmount == 0) pendingCount--;
    }

    function _sendNative(address to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        require(ok, "native transfer");
    }

    receive() external payable {}
}
