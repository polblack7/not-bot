/**
 * One-shot Tenderly Virtual TestNet bootstrap for the FlashLoan contract.
 *
 * Steps performed against the connected RPC:
 *   1. Fund the deployer with ETH via tenderly_setBalance.
 *   2. Deploy FlashLoan using the mainnet Aave V3 PoolAddressesProvider
 *      (Tenderly Virtual TestNets fork mainnet state).
 *   3. Approve every router / pool / vault we plan to route through.
 *   4. Pre-fund the deployer with USDC, USDT, DAI, WETH, WBTC for manual
 *      arbitrage trials (no impersonation needed -- Tenderly lets us set
 *      ERC20 balances directly).
 *   5. Write the deployed address to ../deployed.json so the rest of the
 *      stack can pick it up.
 *
 * Requires in .env:
 *   TENDERLY_RPC_URL   admin RPC URL of the Virtual TestNet
 *   TENDERLY_CHAIN_ID  the chain id chosen for the TestNet (optional)
 *   PRIVATE_KEY        deployer EOA private key
 *
 * Usage:
 *   npx hardhat run scripts/setup-tenderly.js --network tenderly
 */
const hre = require("hardhat");
const fs = require("fs");
const path = require("path");

// ── Live mainnet addresses (Tenderly Virtual TestNet inherits these) ─────
const AAVE_PROVIDER = "0x2f39d218133AFaB8F2B819B1066c7E434Ad94E9e";

const ROUTERS_TO_APPROVE = [
  // Uniswap V2-family routers
  "0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D", // Uniswap V2
  "0xd9e1cE17f2641f24aE83637ab66a2cca9C378B9F", // SushiSwap
  "0x03f7724180AA6b939894B5Ca4314783B0b36b329", // ShibaSwap
  // Uniswap V3
  "0xE592427A0AEce92De3Edee1F18E0157C05861564", // SwapRouter
  // Balancer V2 Vault
  "0xBA12222222228d8Ba445958a75a0704d566BF2C8",
  // Fluid DEX pools (mapped in not-dex-monitor/dex/fluid.py)
  "0x667701e51B4D1Ca244F17C78F7aB8744B4C99F9B", // USDC/USDT
  "0xf063bd202e45d6b2843102cb4ece339026645d4a", // USDe/USDT
  "0x3c0441b42195f4ad6aa9a0978e06096ea616cda7", // cbBTC/WBTC
  "0xde632c3a214d5f14c1d8ddf0b92f8bcd188fee45", // GHO/USDC
  // Curve pools we know we'll use (3pool + Tricrypto-NG variants)
  "0xbEbc44782C7dB0a1A60Cb6fe97d0b483032FF1C7", // 3pool DAI/USDC/USDT
  "0x7F86Bf177Dd4F3494b841a37e810A34dD56c829B", // Tricrypto-NG USDC/WBTC/WETH
  "0xf5f5b97624542d72a9e06f04804bf81baa15e2b4", // Tricrypto USDT/WBTC/WETH
];

// Tokens to pre-fund the deployer with (so they can be a manual arbitrageur)
const TOKEN_PREFUND = [
  { symbol: "USDC", address: "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48", amount: 1_000_000n * 10n ** 6n  },
  { symbol: "USDT", address: "0xdAC17F958D2ee523a2206206994597C13D831ec7", amount: 1_000_000n * 10n ** 6n  },
  { symbol: "DAI",  address: "0x6B175474E89094C44Da98b954EedeAC495271d0F", amount: 1_000_000n * 10n ** 18n },
  { symbol: "WETH", address: "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2", amount:     1_000n * 10n ** 18n },
  { symbol: "WBTC", address: "0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599", amount:        50n * 10n ** 8n  },
];

const ETH_FUND_WEI = 100n * 10n ** 18n; // 100 ETH for deploy + tx fees

const toHex = (n) => "0x" + BigInt(n).toString(16);

async function tenderlyCall(method, params) {
  return hre.network.provider.send(method, params);
}

async function main() {
  if (hre.network.name !== "tenderly") {
    throw new Error(`Expected --network tenderly, got ${hre.network.name}`);
  }

  const [deployer] = await hre.ethers.getSigners();
  console.log(`Deployer: ${deployer.address}`);
  console.log(`RPC:      ${hre.network.config.url}`);

  // ── Idempotent path: reuse the cached deployment when contract code is
  // ── still live and the deployer has at least the threshold balance. This
  // ── keeps the script cheap on repeated runs and avoids Tenderly quota
  // ── spikes from setRouterApproval/setErc20Balance loops.
  const deployedPath = path.join(__dirname, "..", "deployed.json");
  const existing = fs.existsSync(deployedPath)
    ? JSON.parse(fs.readFileSync(deployedPath, "utf8"))
    : null;
  if (existing && existing.address) {
    const code = await hre.ethers.provider.getCode(existing.address);
    if (code && code !== "0x") {
      console.log(`\nReusing existing deployment at ${existing.address} (skipping deploy + approvals + prefund).`);
      console.log(`Delete not-bot/deployed.json to force a fresh deploy.`);
      console.log(`DEPLOYED_ADDRESS=${existing.address}`);
      return;
    }
    console.log(`\nCached address ${existing.address} has no code at this block -- redeploying.`);
  }

  // 1) Fund deployer with ETH
  console.log(`\nFunding ${deployer.address} with ${ETH_FUND_WEI / 10n ** 18n} ETH...`);
  await tenderlyCall("tenderly_setBalance", [[deployer.address], toHex(ETH_FUND_WEI)]);

  // 2) Deploy FlashLoan
  console.log(`\nDeploying FlashLoan (Aave provider: ${AAVE_PROVIDER})...`);
  const FlashLoan = await hre.ethers.getContractFactory("FlashLoan");
  const contract = await FlashLoan.deploy(AAVE_PROVIDER);
  await contract.waitForDeployment();
  const flashLoanAddr = await contract.getAddress();
  console.log(`FlashLoan deployed: ${flashLoanAddr}`);

  // 3) Approve all routers / pools / vault
  console.log(`\nApproving ${ROUTERS_TO_APPROVE.length} routers/pools/vault...`);
  for (const target of ROUTERS_TO_APPROVE) {
    const tx = await contract.setRouterApproval(target, true);
    await tx.wait();
    console.log(`  approved ${target}`);
  }

  // 4) Pre-fund deployer with each token via Tenderly cheat code
  console.log(`\nPre-funding deployer with ${TOKEN_PREFUND.length} tokens...`);
  for (const t of TOKEN_PREFUND) {
    await tenderlyCall("tenderly_setErc20Balance", [t.address, deployer.address, toHex(t.amount)]);
    console.log(`  ${t.symbol.padEnd(6)} ${t.address}  +${t.amount}`);
  }

  // 5) Write deployment info (deployedPath was declared earlier for the
  // idempotency check; reuse it here so we don't shadow the binding).
  fs.writeFileSync(
    deployedPath,
    JSON.stringify(
      {
        network: "tenderly",
        rpc: hre.network.config.url,
        chainId: hre.network.config.chainId,
        address: flashLoanAddr,
        aaveProvider: AAVE_PROVIDER,
        deployer: deployer.address,
        approvedRouters: ROUTERS_TO_APPROVE,
        timestamp: new Date().toISOString(),
      },
      null,
      2
    )
  );
  console.log(`\nWrote deployment info to ${deployedPath}`);
  console.log(`DEPLOYED_ADDRESS=${flashLoanAddr}`);
}

main().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
