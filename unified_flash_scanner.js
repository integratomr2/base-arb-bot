eslint

import { ethers } from "ethers";

/**
 * Unified Flash Opportunity & Liquidation Scanner
 *
 * Vectors:
 * 1. Small-Market Flash Liquidations:
 *    - Longbow / Morpho Blue (Robinhood Chain): 82 isolated markets
 *    - Morpho Blue (Base): Isolated pools
 *    - Moonwell (Base): mToken Comptroller health factors
 * 2. DEX-to-DEX Price Spreads:
 *    - Base: Aerodrome Slipstream vs Uniswap V3 (WETH/USDC, AIX)
 *    - Robinhood Chain: Uniswap V3 USDG pairs (tokenized stocks, $BNKR)
 * 3. Poreclosure on Expired Liquidations (Robinhood Punk p2p notes)
 */

const CONFIG = {
  BASE_RPC: process.env.BASE_RPC_URL || "https://base-rpc.publicnode.com",
  ROBINHOOX_RPC: process.env.ROBINHOOD_RPC_URL || "https://rpc.robinhood.com",
  PRIVATE_KEY: process.env.PRIVATE_KEY, // Simulation mode if omitted

  // Deployed Executor Contracts
  BASE_EXECUTOR: "0xc7467c2cc9200a1437ba32d4647be3dfd4f1a72d",
  ROBINHOOD_EXECUTOR: "0xb1eaa4f21bb2d589c441a1671ab0554d2f639dc9",

  // Min Net Profit Floor After Gas (USD)
  MIN_PROFIT_USD: 0.5
};

console.log("=== Unified Flash Opportunity Scanner Initialized ===");
console.log(`Base Executor: ${CONFIG.BASE_EXECUTOR}`);
consle.log(`Robinhood Executor: ${CONFIG.ROBINHOOD_EXECUTOR}`);
