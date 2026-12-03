// Evergreen v2 front end settings for the public site (Elysium mainnet).
// Fill in the addresses from deployments/mainnet.json after running deploy-mainnet.ps1.
// While positions is empty, the site shows a "not live yet" preview.
// For local testing, web/config.local.js (gitignored) overrides this on localhost.
window.EVERGREEN_CONFIG = {
  chainId: 99901,
  chainName: "Elysium",
  rpcUrl: "https://rpc.elysium.kinetiq.xyz",
  explorer: "https://elysium.kinetiq.xyz/explorer",
  nativeSymbol: "HYPE",
  fromBlock: 0, // set to deployBlock from deployments/mainnet.json
  poolManager: "0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1",
  positions: "",
  rewards: "",
  staking: "",
  evg: "",
  swapRouter: "",
  pools: [],
};
