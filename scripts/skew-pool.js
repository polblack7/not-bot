/**
 * Skew one DEX's price by performing a large one-way swap, creating an
 * arbitrage gap between that DEX and the others. Used to manufacture a
 * profitable arb on a Tenderly Virtual TestNet for live demonstrations.
 *
 * Reads from env (defaults in parens):
 *   DEX        which DEX to skew: univ3-500 (default), univ3-100, univ2, sushi
 *   TOKEN_IN   token symbol the swap PUTS IN  (default USDT)
 *   TOKEN_OUT  token symbol the swap TAKES OUT (default USDC)
 *   AMOUNT     amount of TOKEN_IN to swap, in token units (default 500_000 --
 *              fits within the 1M deployer pre-fund so no cheat code is needed).
 *
 * After the swap the bot's monitor (already scanning Tenderly) will see a
 * spread between the skewed DEX and the rest and surface an opportunity.
 *
 * Usage:
 *   DEX=univ3-500 AMOUNT=20000000 TOKEN_IN=USDT TOKEN_OUT=USDC \
 *     npx hardhat run scripts/skew-pool.js --network tenderly
 */
const hre = require("hardhat");

const TOKENS = {
  USDC: { addr: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48", decimals: 6  },
  USDT: { addr: "0xdAC17F958D2ee523a2206206994597C13D831ec7", decimals: 6  },
  DAI:  { addr: "0x6B175474E89094C44Da98b954EedeAC495271d0F", decimals: 18 },
  WETH: { addr: "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2", decimals: 18 },
  WBTC: { addr: "0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599", decimals: 8  },
};

const UNIV3_SWAP_ROUTER = "0xE592427A0AEce92De3Edee1F18E0157C05861564";
const UNIV2_ROUTER      = "0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D";
const SUSHI_ROUTER      = "0xd9e1cE17f2641f24aE83637ab66a2cca9C378B9F";

const toHex = (n) => "0x" + BigInt(n).toString(16);

async function ensureFunded(signer, symbol, amount) {
  const t = TOKENS[symbol];
  const amountWei = BigInt(amount) * 10n ** BigInt(t.decimals);

  // Skip the cheat-code top-up when the deployer already holds enough --
  // setErc20Balance is metered on Tenderly's free plan and we want to avoid
  // burning quota on every demo run.
  const erc20 = new hre.ethers.Contract(
    t.addr,
    ["function balanceOf(address) view returns (uint256)"],
    hre.ethers.provider,
  );
  const have = BigInt(await erc20.balanceOf(signer.address));
  if (have >= amountWei) {
    console.log(`Balance OK (${have} ${symbol} wei) -- skipping cheat-code top up.`);
    return amountWei;
  }

  console.log(`Topping up ${symbol} via tenderly_setErc20Balance (have=${have}, need=${amountWei})...`);
  await hre.network.provider.send("tenderly_setErc20Balance", [
    t.addr, signer.address, toHex(amountWei),
  ]);
  return amountWei;
}

async function swapUniV3(signer, tokenIn, tokenOut, amountIn, fee) {
  const tin  = TOKENS[tokenIn];
  const tout = TOKENS[tokenOut];
  const erc20 = new hre.ethers.Contract(
    tin.addr,
    ["function approve(address,uint256) returns (bool)"],
    signer,
  );
  await (await erc20.approve(UNIV3_SWAP_ROUTER, amountIn)).wait();

  const router = new hre.ethers.Contract(
    UNIV3_SWAP_ROUTER,
    ["function exactInputSingle((address tokenIn,address tokenOut,uint24 fee,address recipient,uint256 deadline,uint256 amountIn,uint256 amountOutMinimum,uint160 sqrtPriceLimitX96)) external payable returns (uint256)"],
    signer,
  );
  const block = await hre.ethers.provider.getBlock("latest");
  const tx = await router.exactInputSingle({
    tokenIn:           tin.addr,
    tokenOut:          tout.addr,
    fee,
    recipient:         signer.address,
    deadline:          block.timestamp + 600,
    amountIn,
    amountOutMinimum:  0,
    sqrtPriceLimitX96: 0,
  });
  return await tx.wait();
}

async function swapUniV2Like(signer, routerAddr, tokenIn, tokenOut, amountIn) {
  const tin  = TOKENS[tokenIn];
  const tout = TOKENS[tokenOut];
  const erc20 = new hre.ethers.Contract(
    tin.addr,
    ["function approve(address,uint256) returns (bool)"],
    signer,
  );
  await (await erc20.approve(routerAddr, amountIn)).wait();

  const router = new hre.ethers.Contract(
    routerAddr,
    ["function swapExactTokensForTokens(uint256,uint256,address[],address,uint256) external returns (uint256[])"],
    signer,
  );
  const block = await hre.ethers.provider.getBlock("latest");
  const tx = await router.swapExactTokensForTokens(
    amountIn, 0, [tin.addr, tout.addr], signer.address, block.timestamp + 600,
  );
  return await tx.wait();
}

async function main() {
  if (hre.network.name !== "tenderly") {
    throw new Error(`Expected --network tenderly, got ${hre.network.name}`);
  }

  const dex       = (process.env.DEX       || "univ3-500").toLowerCase();
  const tokenIn   = (process.env.TOKEN_IN  || "USDT").toUpperCase();
  const tokenOut  = (process.env.TOKEN_OUT || "USDC").toUpperCase();
  const amountStr = process.env.AMOUNT     || "500000";

  if (!TOKENS[tokenIn] || !TOKENS[tokenOut]) {
    throw new Error(`Unknown token symbol. Known: ${Object.keys(TOKENS).join(",")}`);
  }

  const [signer] = await hre.ethers.getSigners();
  console.log(`Skewer:    ${signer.address}`);
  console.log(`DEX:       ${dex}`);
  console.log(`Direction: ${amountStr} ${tokenIn} -> ${tokenOut}`);

  const amountIn = await ensureFunded(signer, tokenIn, BigInt(amountStr));

  let receipt;
  if (dex === "univ3-500") {
    receipt = await swapUniV3(signer, tokenIn, tokenOut, amountIn, 500);
  } else if (dex === "univ3-100") {
    receipt = await swapUniV3(signer, tokenIn, tokenOut, amountIn, 100);
  } else if (dex === "univ3-3000") {
    receipt = await swapUniV3(signer, tokenIn, tokenOut, amountIn, 3000);
  } else if (dex === "univ2") {
    receipt = await swapUniV2Like(signer, UNIV2_ROUTER, tokenIn, tokenOut, amountIn);
  } else if (dex === "sushi") {
    receipt = await swapUniV2Like(signer, SUSHI_ROUTER, tokenIn, tokenOut, amountIn);
  } else {
    throw new Error(`Unknown DEX: ${dex}`);
  }

  console.log(`Swap done. Tx: ${receipt.hash}`);
  console.log("Open the Mini App / monitor logs -- an arb should appear within a scan cycle.");
}

main().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
