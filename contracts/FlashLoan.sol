// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IERC20} from "@aave/core-v3/contracts/dependencies/openzeppelin/contracts/IERC20.sol";
import {IPool} from "@aave/core-v3/contracts/interfaces/IPool.sol";
import {IPoolAddressesProvider} from "@aave/core-v3/contracts/interfaces/IPoolAddressesProvider.sol";
import {IFlashLoanSimpleReceiver} from "@aave/core-v3/contracts/flashloan/interfaces/IFlashLoanSimpleReceiver.sol";

import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20 as IERC20OZ} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

// ---------------------------------------------------------------------------
// DEX router / pool interfaces
// ---------------------------------------------------------------------------

/// @notice Uniswap V2-compatible router (UniV2 / SushiSwap / ShibaSwap).
interface IUniswapV2Router {
  function swapExactTokensForTokens(
    uint256 amountIn,
    uint256 amountOutMin,
    address[] calldata path,
    address to,
    uint256 deadline
  ) external returns (uint256[] memory amounts);
}

/// @notice Uniswap V3 SwapRouter (exactInputSingle).
interface IUniswapV3Router {
  struct ExactInputSingleParams {
    address tokenIn;
    address tokenOut;
    uint24 fee;
    address recipient;
    uint256 deadline;
    uint256 amountIn;
    uint256 amountOutMinimum;
    uint160 sqrtPriceLimitX96;
  }
  function exactInputSingle(ExactInputSingleParams calldata params)
    external
    returns (uint256 amountOut);
}

/// @notice Curve stable pool (int128 indices, returns amountOut).
interface ICurveStablePool {
  function exchange(int128 i, int128 j, uint256 dx, uint256 minDy) external returns (uint256);
}

/// @notice Curve crypto pool (uint256 indices, returns amountOut on new pools).
///     Some legacy crypto pools return void -- we measure balance delta
///     to remain compatible with both.
interface ICurveCryptoPool {
  function exchange(uint256 i, uint256 j, uint256 dx, uint256 minDy) external;
}

/// @notice Balancer V2 Vault (single swap path).
interface IBalancerVault {
  enum SwapKind { GIVEN_IN, GIVEN_OUT }

  struct SingleSwap {
    bytes32 poolId;
    SwapKind kind;
    address assetIn;
    address assetOut;
    uint256 amount;
    bytes userData;
  }

  struct FundManagement {
    address sender;
    bool fromInternalBalance;
    address payable recipient;
    bool toInternalBalance;
  }

  function swap(
    SingleSwap memory singleSwap,
    FundManagement memory funds,
    uint256 limit,
    uint256 deadline
  ) external payable returns (uint256 amountCalculated);
}

/// @notice Fluid DEX T1 pool (revert-as-quote pattern + real swap).
///     Each pool is its own contract; direction is encoded by `zeroToOne`.
interface IFluidDexT1 {
  function swapIn(
    bool zeroToOne,
    uint256 amountIn,
    uint256 amountOutMin,
    address to_
  ) external payable returns (uint256 amountOut);
}

// ---------------------------------------------------------------------------
// Main contract
// ---------------------------------------------------------------------------

/**
 * @title FlashLoan
 * @notice Executes flash-loan-backed two-leg DEX arbitrage using Aave V3.
 *     Supports Uniswap V2-clones, Uniswap V3, Curve stable & crypto
 *     pools, Balancer V2 Vault, and Fluid DEX T1 pools.
 *
 * Per-leg parameters
 * ------------------
 * Each swap leg is described by a `LegParams` struct:
 *   uint8  dexType  // 0=V2, 1=V3, 2=CURVE_STABLE, 3=CURVE_CRYPTO,
 *             //  4=BALANCER_V2, 5=FLUID
 *   address target   // router (V2/V3) or pool/vault address
 *   bytes  extraData // DEX-specific extra args:
 *             //  V2:        empty
 *             //  V3:        abi.encode(uint24 fee)
 *             //  CURVE_STABLE:   abi.encode(int128 i, int128 j)
 *             //  CURVE_CRYPTO:   abi.encode(uint256 i, uint256 j)
 *             //  BALANCER_V2:   abi.encode(bytes32 poolId)
 *             //  FLUID:      abi.encode(bool zeroToOne)
 *
 * The whole `params` blob passed to requestFlashLoan / executeOperation is:
 *   abi.encode(
 *     address tokenOut,
 *     LegParams buyLeg,
 *     LegParams sellLeg,
 *     uint256 minProfit
 *   )
 */
contract FlashLoan is IFlashLoanSimpleReceiver, Ownable2Step, Pausable, ReentrancyGuard {
  using SafeERC20 for IERC20OZ;

  // -----------------------------------------------------------------------
  // DEX type identifiers -- exposed for off-chain consumers.
  // -----------------------------------------------------------------------

  uint8 public constant DEX_V2      = 0;
  uint8 public constant DEX_V3      = 1;
  uint8 public constant DEX_CURVE_STABLE = 2;
  uint8 public constant DEX_CURVE_CRYPTO = 3;
  uint8 public constant DEX_BALANCER_V2  = 4;
  uint8 public constant DEX_FLUID     = 5;

  struct LegParams {
    uint8  dexType;
    address target;
    bytes  extraData;
  }

  IPoolAddressesProvider public immutable override ADDRESSES_PROVIDER;

  mapping(address => bool) public whitelist;
  mapping(address => bool) public approvedRouters;

  // -----------------------------------------------------------------------
  // Events
  // -----------------------------------------------------------------------

  event ArbitrageExecuted(
    address indexed tokenIn,
    address indexed tokenOut,
    uint256 amountBorrowed,
    uint256 profit
  );

  event WhitelistUpdated(address indexed account, bool allowed);
  event RouterApprovalUpdated(address indexed router, bool approved);
  event Withdrawn(address indexed token, address indexed to, uint256 amount);
  event WithdrawnETH(address indexed to, uint256 amount);

  // -----------------------------------------------------------------------
  // Modifiers
  // -----------------------------------------------------------------------

  modifier onlyWhitelisted() {
    require(whitelist[msg.sender], "Not whitelisted");
    _;
  }

  // -----------------------------------------------------------------------
  // Constructor
  // -----------------------------------------------------------------------

  /**
   * @param addressesProvider Aave V3 PoolAddressesProvider.
   *    Ethereum mainnet: 0x2f39d218133AFaB8F2B819B1066c7E434Ad94E9e
   */
  constructor(address addressesProvider) Ownable(msg.sender) {
    require(addressesProvider != address(0), "Zero provider");
    ADDRESSES_PROVIDER = IPoolAddressesProvider(addressesProvider);
    whitelist[msg.sender] = true;
    emit WhitelistUpdated(msg.sender, true);
  }

  // -----------------------------------------------------------------------
  // View
  // -----------------------------------------------------------------------

  /// @notice Current Aave pool. Resolved dynamically to honor upgrades
  ///     performed via PoolAddressesProvider.
  function POOL() public view override returns (IPool) {
    return IPool(ADDRESSES_PROVIDER.getPool());
  }

  // -----------------------------------------------------------------------
  // Pause control
  // -----------------------------------------------------------------------

  /// @notice Pause all arbitrage execution. Used when migrating to a new contract.
  function pause() external onlyOwner {
    _pause();
  }

  /// @notice Resume arbitrage execution.
  function unpause() external onlyOwner {
    _unpause();
  }

  // -----------------------------------------------------------------------
  // External -- entry point
  // -----------------------------------------------------------------------

  /**
   * @notice Trigger a flash-loan-backed arbitrage.
   * @param asset Token to borrow (= tokenIn for the arb).
   * @param amount Amount to borrow.
   * @param params ABI-encoded arb route (see struct description above).
   */
  function requestFlashLoan(
    address asset,
    uint256 amount,
    bytes calldata params
  ) external onlyWhitelisted nonReentrant whenNotPaused {
    POOL().flashLoanSimple(address(this), asset, amount, params, 0);
  }

  // -----------------------------------------------------------------------
  // Owner -- whitelist & router approval
  // -----------------------------------------------------------------------

  function addToWhitelist(address account) external onlyOwner {
    require(account != address(0), "Zero address");
    whitelist[account] = true;
    emit WhitelistUpdated(account, true);
  }

  function removeFromWhitelist(address account) external onlyOwner {
    whitelist[account] = false;
    emit WhitelistUpdated(account, false);
  }

  /// @notice Approve a DEX target (router/pool/vault). Each leg target must
  ///     appear here before it can be used in arbitrage params.
  function setRouterApproval(address router, bool approved) external onlyOwner {
    require(router != address(0), "Zero address");
    approvedRouters[router] = approved;
    emit RouterApprovalUpdated(router, approved);
  }

  // -----------------------------------------------------------------------
  // IFlashLoanSimpleReceiver -- callback
  // -----------------------------------------------------------------------

  /**
   * @dev Called by the Aave pool immediately after transferring funds.
   *   Performs the two-leg swap and repays the loan.
   */
  function executeOperation(
    address asset,
    uint256 amount,
    uint256 premium,
    address initiator,
    bytes calldata params
  ) external override returns (bool) {
    IPool pool = POOL();
    require(msg.sender == address(pool), "Caller must be POOL");
    require(initiator == address(this), "Only this contract can initiate");

    (
      address tokenOut,
      LegParams memory buyLeg,
      LegParams memory sellLeg,
      uint256 minProfit
    ) = abi.decode(params, (address, LegParams, LegParams, uint256));

    require(tokenOut != address(0), "tokenOut zero");
    require(tokenOut != asset, "tokenOut == asset");
    require(approvedRouters[buyLeg.target], "Buy target not approved");
    require(approvedRouters[sellLeg.target], "Sell target not approved");

    // Leg 1 -- buy tokenOut cheaply by spending asset
    uint256 amountOut = _swap(buyLeg, asset, tokenOut, amount);

    // Leg 2 -- sell tokenOut at a higher price, receiving asset back
    uint256 amountBack = _swap(sellLeg, tokenOut, asset, amountOut);

    // Profitability check
    uint256 totalOwed = amount + premium;
    require(amountBack >= totalOwed, "Arb not profitable");
    require(amountBack - totalOwed >= minProfit, "Arb not profitable");

    emit ArbitrageExecuted(asset, tokenOut, amount, amountBack - totalOwed);

    IERC20OZ(asset).forceApprove(address(pool), totalOwed);
    return true;
  }

  // -----------------------------------------------------------------------
  // Owner -- profit collection
  // -----------------------------------------------------------------------

  function withdraw(address token) external onlyOwner nonReentrant {
    uint256 balance = IERC20OZ(token).balanceOf(address(this));
    require(balance > 0, "No balance");
    IERC20OZ(token).safeTransfer(owner(), balance);
    emit Withdrawn(token, owner(), balance);
  }

  function withdrawETH() external onlyOwner nonReentrant {
    uint256 balance = address(this).balance;
    require(balance > 0, "No ETH balance");
    (bool ok, ) = payable(owner()).call{value: balance}("");
    require(ok, "ETH transfer failed");
    emit WithdrawnETH(owner(), balance);
  }

  receive() external payable {}

  // -----------------------------------------------------------------------
  // Internal -- swap dispatcher
  // -----------------------------------------------------------------------

  /**
   * @dev Dispatch a single swap leg to the appropriate DEX-specific helper.
   *   Per-hop slippage is set to 1 wei; the real guard is the minProfit
   *   check at the end of executeOperation.
   */
  function _swap(
    LegParams memory leg,
    address tokenIn,
    address tokenOut,
    uint256 amountIn
  ) internal returns (uint256 amountOut) {
    IERC20OZ(tokenIn).forceApprove(leg.target, amountIn);

    if (leg.dexType == DEX_V2) {
      amountOut = _swapV2(leg.target, tokenIn, tokenOut, amountIn);
    } else if (leg.dexType == DEX_V3) {
      uint24 fee = abi.decode(leg.extraData, (uint24));
      amountOut = _swapV3(leg.target, tokenIn, tokenOut, amountIn, fee);
    } else if (leg.dexType == DEX_CURVE_STABLE) {
      (int128 i, int128 j) = abi.decode(leg.extraData, (int128, int128));
      amountOut = _swapCurveStable(leg.target, tokenIn, tokenOut, amountIn, i, j);
    } else if (leg.dexType == DEX_CURVE_CRYPTO) {
      (uint256 i, uint256 j) = abi.decode(leg.extraData, (uint256, uint256));
      amountOut = _swapCurveCrypto(leg.target, tokenIn, tokenOut, amountIn, i, j);
    } else if (leg.dexType == DEX_BALANCER_V2) {
      bytes32 poolId = abi.decode(leg.extraData, (bytes32));
      amountOut = _swapBalancerV2(leg.target, poolId, tokenIn, tokenOut, amountIn);
    } else if (leg.dexType == DEX_FLUID) {
      bool zeroToOne = abi.decode(leg.extraData, (bool));
      amountOut = _swapFluid(leg.target, tokenIn, tokenOut, amountIn, zeroToOne);
    } else {
      revert("Unknown DEX type");
    }
  }

  // -----------------------------------------------------------------------
  // Internal -- per-DEX swap implementations
  // -----------------------------------------------------------------------

  function _swapV2(
    address router,
    address tokenIn,
    address tokenOut,
    uint256 amountIn
  ) internal returns (uint256) {
    address[] memory path = new address[](2);
    path[0] = tokenIn;
    path[1] = tokenOut;

    uint256[] memory amounts = IUniswapV2Router(router).swapExactTokensForTokens(
      amountIn,
      1,
      path,
      address(this),
      block.timestamp
    );
    return amounts[amounts.length - 1];
  }

  function _swapV3(
    address router,
    address tokenIn,
    address tokenOut,
    uint256 amountIn,
    uint24 fee
  ) internal returns (uint256) {
    return IUniswapV3Router(router).exactInputSingle(
      IUniswapV3Router.ExactInputSingleParams({
        tokenIn:      tokenIn,
        tokenOut:     tokenOut,
        fee:        fee,
        recipient:     address(this),
        deadline:     block.timestamp,
        amountIn:     amountIn,
        amountOutMinimum: 1,
        sqrtPriceLimitX96: 0
      })
    );
  }

  function _swapCurveStable(
    address pool,
    address /* tokenIn */,
    address tokenOut,
    uint256 amountIn,
    int128 i,
    int128 j
  ) internal returns (uint256) {
    // Curve stable pools come in two variants: some return uint256 from
    // exchange(), legacy ones return void. Use a low-level call so Solidity
    // never tries to decode a missing return value -- we trust balance
    // delta as the source of truth.
    uint256 balanceBefore = IERC20OZ(tokenOut).balanceOf(address(this));
    (bool ok, bytes memory ret) = pool.call(
      abi.encodeWithSignature(
        "exchange(int128,int128,uint256,uint256)", i, j, amountIn, uint256(1)
      )
    );
    require(ok, _bubble(ret, "Curve stable exchange failed"));
    return IERC20OZ(tokenOut).balanceOf(address(this)) - balanceBefore;
  }

  function _swapCurveCrypto(
    address pool,
    address /* tokenIn */,
    address tokenOut,
    uint256 amountIn,
    uint256 i,
    uint256 j
  ) internal returns (uint256) {
    // Crypto pools historically returned void; modern Tricrypto-NG returns
    // uint256. Same low-level call pattern as stable pools.
    uint256 balanceBefore = IERC20OZ(tokenOut).balanceOf(address(this));
    (bool ok, bytes memory ret) = pool.call(
      abi.encodeWithSignature(
        "exchange(uint256,uint256,uint256,uint256)", i, j, amountIn, uint256(1)
      )
    );
    require(ok, _bubble(ret, "Curve crypto exchange failed"));
    return IERC20OZ(tokenOut).balanceOf(address(this)) - balanceBefore;
  }

  /// @dev Extract a human-readable revert reason from low-level call output.
  ///   Only standard `Error(string)` (selector 0x08c379a0) payloads are
  ///   decoded -- Panic(uint256) and custom errors fall through to
  ///   `defaultReason` instead of triggering a misaligned abi.decode
  ///   that would swallow the original revert with a generic failure.
  function _bubble(bytes memory returnData, string memory defaultReason)
    private
    pure
    returns (string memory)
  {
    if (returnData.length < 68) return defaultReason;
    bytes4 selector;
    assembly {
      selector := mload(add(returnData, 0x20))
    }
    if (selector != 0x08c379a0) return defaultReason; // Error(string)
    assembly {
      returnData := add(returnData, 0x04)
    }
    return abi.decode(returnData, (string));
  }

  function _swapBalancerV2(
    address vault,
    bytes32 poolId,
    address tokenIn,
    address tokenOut,
    uint256 amountIn
  ) internal returns (uint256) {
    IBalancerVault.SingleSwap memory singleSwap = IBalancerVault.SingleSwap({
      poolId:  poolId,
      kind:   IBalancerVault.SwapKind.GIVEN_IN,
      assetIn: tokenIn,
      assetOut: tokenOut,
      amount:  amountIn,
      userData: ""
    });
    IBalancerVault.FundManagement memory funds = IBalancerVault.FundManagement({
      sender:       address(this),
      fromInternalBalance: false,
      recipient:      payable(address(this)),
      toInternalBalance:  false
    });
    return IBalancerVault(vault).swap(singleSwap, funds, 1, block.timestamp);
  }

  function _swapFluid(
    address pool,
    address /* tokenIn */,
    address tokenOut,
    uint256 amountIn,
    bool  zeroToOne
  ) internal returns (uint256) {
    // Fluid's swapIn returns the amount of output token *credited to `to_`*.
    // Cross-check it against the actual balance delta so a malicious /
    // upgraded pool cannot silently credit tokens elsewhere while
    // returning a non-zero value to us.
    uint256 balanceBefore = IERC20OZ(tokenOut).balanceOf(address(this));
    uint256 reported = IFluidDexT1(pool).swapIn(zeroToOne, amountIn, 1, address(this));
    uint256 delta = IERC20OZ(tokenOut).balanceOf(address(this)) - balanceBefore;
    require(delta >= reported, "Fluid balance mismatch");
    return delta;
  }
}
