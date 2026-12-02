<#
  Evergreen v2: deploy to ELYSIUM MAINNET (chain 99901). This spends real HYPE.

  Deploys EVG, staking, EvergreenPositions and EvergreenRewards against the live Uniswap v4
  PoolManager (checked against Uniswap's deployment list and on-chain). v2 needs no pools of its own:
  ladders go into any existing pool. Nothing is sent until you type DEPLOY, and every run first
  simulates the deploy and rehearses a ladder on the real BUFFETTCOIN launchpad pool.

  Run (from this folder):
    # 1. Simulate only (sends nothing, costs nothing):
    powershell -ExecutionPolicy Bypass -File .\deploy-mainnet.ps1 -Account evg-mainnet -DryRun
    # 2. Deploy:
    powershell -ExecutionPolicy Bypass -File .\deploy-mainnet.ps1 -Account evg-mainnet

  Parameters:
    -Account       Foundry keystore name (cast wallet import <name> --interactive)
    -PasswordFile  optional; otherwise Foundry asks for the password
    -Treasury      receives all 1B EVG (default: the deployer). Decide the distribution first.
    -RewardBand    ticks around the price that count toward rewards (default 4055, about ±50%)
    -DryRun        simulate everything against live mainnet and stop
#>
param(
  [Parameter(Mandatory = $true)][string]$Account,
  [string]$PasswordFile,
  [string]$Treasury,
  [int]$RewardBand = 4055,
  [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

$bin = Join-Path $env:USERPROFILE '.foundry\bin'
$forge = Join-Path $bin 'forge.exe'
$cast = Join-Path $bin 'cast.exe'
$rpcUrl = 'https://rpc.elysium.kinetiq.xyz'
$chainId = 99901
$poolManager = '0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1'
$explorer = 'https://elysium.kinetiq.xyz/explorer'
$pw = @(); if ($PasswordFile) { $pw = @('--password-file', $PasswordFile) }

# ---------------------------------------------------------------- preflight
$id = (& $cast chain-id --rpc-url $rpcUrl).Trim()
if ($id -ne "$chainId") { throw "RPC returned chain $id, expected $chainId" }
if ([int](& $cast codesize $poolManager --rpc-url $rpcUrl) -eq 0) { throw "No PoolManager code at $poolManager" }

$deployer = (& $cast wallet address --account $Account @pw).Trim()
if (-not $Treasury) { $Treasury = $deployer }
$balance = [double](& $cast balance $deployer --ether --rpc-url $rpcUrl)
$gasPrice = [double](& $cast gas-price --rpc-url $rpcUrl)
$estimate = 12e6 * $gasPrice / 1e18
Write-Host "Deployer   $deployer"
Write-Host "Treasury   $Treasury   (receives all 1,000,000,000 EVG)"
Write-Host ("Balance    {0:N5} HYPE   (deploy needs about {1:N5} HYPE at today's gas price)" -f $balance, $estimate)
if ($balance -lt $estimate * 1.5) { throw "Not enough HYPE for gas. Send at least $([math]::Round($estimate * 2, 4)) HYPE to $deployer." }

$env:POOL_MANAGER = $poolManager
$env:TREASURY = $Treasury
$env:REWARD_BAND = "$RewardBand"

# ---------------------------------------------------------------- simulate
Write-Host ''
Write-Host '== Simulating the deploy against live Elysium mainnet (nothing is sent)' -ForegroundColor Cyan
& $forge script script/DeployV2.s.sol --rpc-url elysium --account $Account @pw
if ($LASTEXITCODE -ne 0) { throw 'Simulation failed. Nothing was sent.' }
Write-Host ''
Write-Host '== Rehearsing a ladder on the real BUFFETTCOIN launchpad pool (forked, nothing is sent)' -ForegroundColor Cyan
$env:RUN_FORK = 'true'
& $forge test --mc ForkPositions
if ($LASTEXITCODE -ne 0) { throw 'Fork rehearsal failed. Nothing was sent.' }
Remove-Item Env:RUN_FORK
if ($DryRun) { Write-Host ''; Write-Host 'Dry run finished. Nothing was sent.' -ForegroundColor Green; exit 0 }

# ---------------------------------------------------------------- confirm & deploy
Write-Host ''
Write-Host 'This deploys UNAUDITED contracts to Elysium MAINNET and spends real HYPE.' -ForegroundColor Yellow
if ((Read-Host 'Type DEPLOY to continue') -ne 'DEPLOY') { Write-Host 'Cancelled. Nothing was sent.'; exit 1 }

& $forge script script/DeployV2.s.sol --rpc-url elysium --account $Account @pw --broadcast --slow `
  --verify --verifier blockscout --verifier-url "$explorer/api"
if ($LASTEXITCODE -ne 0) { throw "Deploy failed (exit $LASTEXITCODE). Check broadcast\DeployV2.s.sol\$chainId for what was sent." }

$json = Get-Content "broadcast\DeployV2.s.sol\$chainId\run-latest.json" -Raw | ConvertFrom-Json
$addr = @{}
foreach ($t in $json.transactions) { if ($t.contractName) { $addr[$t.contractName] = $t.contractAddress } }
$block = [Convert]::ToInt64(($json.receipts | Select-Object -First 1).blockNumber, 16)

New-Item -ItemType Directory -Force deployments | Out-Null
[ordered]@{
  network = 'elysium-mainnet'; chainId = $chainId; deployedAt = (Get-Date).ToString('s'); deployBlock = $block
  deployer = $deployer; treasury = $Treasury; poolManager = $poolManager
  evg = $addr.EvergreenToken; staking = $addr.EvergreenStaking; positions = $addr.EvergreenPositions; rewards = $addr.EvergreenRewards
} | ConvertTo-Json | Set-Content -Encoding utf8 deployments\mainnet.json

Write-Host ''
Write-Host '== Done. Evergreen v2 is on Elysium mainnet.' -ForegroundColor Green
Get-Content deployments\mainnet.json
Write-Host ''
Write-Host "Explorer: $explorer/address/$($addr.EvergreenPositions)"
Write-Host 'Next: start the keeper, then point web\config.js at these addresses (fromBlock = deployBlock).'
Write-Host "  python keeper\keeper.py --positions $($addr.EvergreenPositions) --rpc $rpcUrl --account <keeper keystore>"
