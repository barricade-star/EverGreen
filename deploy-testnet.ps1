<#
  Evergreen: one-command deploy to ELYSIUM TESTNET (chain 99801).

  Before running:
    1. Fund a wallet with a little testnet HYPE (about 0.01 is plenty; gas is ~0.1 gwei).
    2. Import that wallet into Foundry's encrypted keystore. Foundry asks for the key and a password
       itself, and the key never leaves your machine:
         & "$env:USERPROFILE\.foundry\bin\cast.exe" wallet import evg-deployer --interactive

  Run (from this folder):
    powershell -ExecutionPolicy Bypass -File .\deploy-testnet.ps1 -Account evg-deployer

  Foundry will ask for the keystore password once per step (3 times).
  What it does:
    1. TestnetSetup: a Uniswap v4 PoolManager (testnet has none) + test token tMEME
    2. DeployCore:   EVG token (all supply to your wallet), staking, factory
    3. CreatePool:   a tMEME / WHYPE Evergreen pool
  Then it writes the addresses to deployments\testnet.json and points web\config.js at testnet.
#>
param(
  [Parameter(Mandatory = $true)][string]$Account,
  [string]$PasswordFile
)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

$bin = Join-Path $env:USERPROFILE '.foundry\bin'
$forge = Join-Path $bin 'forge.exe'
$cast = Join-Path $bin 'cast.exe'
$rpcUrl = 'https://testnet-rpc.elysium.kinetiq.xyz'
$chainId = 99801
$whype = '0xCD57F65c2B0e5881CFC2E609F7CD53b746E1F234'

function Invoke-Step([string]$Title, [string]$Script) {
  Write-Host ''
  Write-Host "== $Title" -ForegroundColor Green
  $pw = @(); if ($PasswordFile) { $pw = @('--password-file', $PasswordFile) }
  & $forge script $Script --rpc-url elysium_testnet --account $Account @pw --broadcast --slow
  if ($LASTEXITCODE -ne 0) { throw "$Title failed (exit $LASTEXITCODE). Nothing after this step was sent." }
}

function Get-Deployed([string]$ScriptFile, [string]$ContractName) {
  $path = "broadcast\$ScriptFile\$chainId\run-latest.json"
  $json = Get-Content $path -Raw | ConvertFrom-Json
  $tx = $json.transactions | Where-Object { $_.contractName -eq $ContractName } | Select-Object -First 1
  if (-not $tx) { throw "Couldn't find $ContractName in $path" }
  return $tx.contractAddress
}

$id = (& $cast chain-id --rpc-url $rpcUrl).Trim()
if ($id -ne "$chainId") { throw "RPC returned chain $id, expected $chainId" }

Invoke-Step '1/3  PoolManager + test token' 'script/TestnetSetup.s.sol'
$poolManager = Get-Deployed 'TestnetSetup.s.sol' 'PoolManager'
$meme = Get-Deployed 'TestnetSetup.s.sol' 'MockERC20'

$env:POOL_MANAGER = $poolManager
Invoke-Step '2/3  EVG token, staking, factory' 'script/DeployCore.s.sol'
$evg = Get-Deployed 'DeployCore.s.sol' 'EvergreenToken'
$staking = Get-Deployed 'DeployCore.s.sol' 'EvergreenStaking'
$factory = Get-Deployed 'DeployCore.s.sol' 'EvergreenFactory'

$env:FACTORY = $factory
$env:TOKEN_A = $whype
$env:TOKEN_B = $meme
Invoke-Step '3/3  tMEME / WHYPE Evergreen pool' 'script/CreatePool.s.sol'
$hook = (& $cast call $factory 'allHooks(uint256)(address)' 0 --rpc-url $rpcUrl).Trim()

New-Item -ItemType Directory -Force deployments | Out-Null
[ordered]@{
  network = 'elysium-testnet'; chainId = $chainId; deployedAt = (Get-Date).ToString('s')
  poolManager = $poolManager; whype = $whype; tMEME = $meme
  evg = $evg; staking = $staking; factory = $factory; firstPoolHook = $hook
} | ConvertTo-Json | Set-Content -Encoding utf8 deployments\testnet.json

if (Test-Path web\config.js) { Copy-Item web\config.js web\config.local.js -Force }
@"
// Elysium TESTNET deployment (written by deploy-testnet.ps1 on $((Get-Date).ToString('s'))).
// The previous local config was saved as config.local.js.
window.EVERGREEN_CONFIG = {
  chainId: $chainId,
  chainName: "Elysium Testnet",
  rpcUrl: "$rpcUrl",
  explorer: "https://elysium.kinetiq.xyz/testnet-explorer",
  nativeSymbol: "HYPE",
  factory: "$factory",
  staking: "$staking",
  evg: "$evg",
};
"@ | Set-Content -Encoding utf8 web\config.js

Write-Host ''
Write-Host '== Done. Evergreen is live on Elysium testnet.' -ForegroundColor Green
Get-Content deployments\testnet.json
Write-Host ''
Write-Host 'To LP from the web page you need testnet WHYPE. Wrap some HYPE, for example 0.005:'
Write-Host "  & `"$cast`" send $whype `"deposit()`" --value 0.005ether --rpc-url $rpcUrl --account $Account"
Write-Host 'Your wallet also holds 1,000,000 tMEME and the full EVG supply for testing.'
