// Evergreen v2 front end settings. Addresses come from script/DeployV2.s.sol (or LocalV2.s.sol).
// Currently set to a LOCAL Anvil deployment on port 8546 (see README "Try it locally").
window.EVERGREEN_CONFIG = {
  chainId: 31337,
  chainName: "Anvil (local)",
  rpcUrl: "http://127.0.0.1:8546",
  explorer: "",
  nativeSymbol: "HYPE",
  fromBlock: 0, // first block to search for pools and positions; set near the deploy block on mainnet
  poolManager: "0x5FbDB2315678afecb367f032d93F642f64180aa3",
  positions: "0xB7f8BC63BbcaD18155201308C8f3540b07f84F5e",
  rewards: "0xA51c1fc2f0D1a1b8494Ed1FE312d7C3a78Ed91C0",
  staking: "0x610178dA211FEF7D417bC0e6FeD39F05609AD788",
  evg: "0x8A791620dd6260079BF849Dc5567aDC3F2FdC318",
  swapRouter: "0xDc64a140Aa3E981100a9becA4E685f962f0cF6C9", // local only: powers the Pump / Dump buttons
  // Quick picks shown before anyone searches. currency0 0x000…0 is native HYPE.
  pools: [
    { key: { currency0: "0x0000000000000000000000000000000000000000", currency1: "0xe7f1725E7734CE288F8367e1Bb143E90bb3F0512", fee: 3000, tickSpacing: 60, hooks: "0x0000000000000000000000000000000000000000" } },
  ],
};
