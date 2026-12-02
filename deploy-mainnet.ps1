<#
  Evergreen: deploy to ELYSIUM MAINNET (chain 99901). This spends real HYPE.

  Uses the live Uniswap v4 PoolManager and WHYPE on Elysium (both checked against Uniswap's
  deployment list and on-chain). Nothing is sent until you type DEPLOY, and every run starts with a
  full simulation against the live chain.

  Run (from this folder):
    # 1. Simulate only (sends nothing, costs nothing):
    powershell -ExecutionPolicy Bypass -File .\deploy-mainnet.ps1 -Account evg-mainnet -DryRun

    # 2. Core + a first guarded pool, e.g. 1 WHYPE = 2500 PAIR, capped at ~5 WHYPE of deposits:
    powershell -ExecutionPolicy Bypass -File .\deploy-mainnet.ps1 -Account evg-mainnet `
      -PairToken 0x... -Price 2500 -CapWhype 5

  Parameters:
    -Account       Foundry keystore name (cast wallet import <name> --interactive)
    -PasswordFile  optional; otherwise Foundry asks for the password at each step
    -PairToken     token to pair with WHYPE in the first pool. Omit to deploy only the core contracts.
    -Price         how many PairToken one WHYPE is worth right now. Required with -PairToken. A wrong
                   price lets arbitrageurs take value from the first LP, so use the live market price.
    -CapWhype      guarded launch: about how much WHYPE the pool may hold (plus the matching PairToken).
                   Default 5. Pass 0 for no cap. The guardian (you) can raise or remove it later.
    -Fee           LP fee in hundredths of a bip. Default 10000 (1%), suited to volatile memecoin pairs.
    -TickSpacing   default 200 (Uniswap's spacing for the 1% tier)
    -HalfWidth     base range half-width in ticks, a multiple of TickSpacing. Default 2000 (about ±22%).
    -DryRun        simulate everything against live mainnet and stop
#>
param(
  [Parameter(Mandatory = $true)][string]$Account,
  [string]$PasswordFile,
  [string]$PairToken,
  [double]$Price = 0,
  [double]$CapWhype = 5,
  [int]$Fee = 10000,
  [int]$TickSpacing = 200,
  [int]$HalfWidth = 2000,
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
$whype = '0xbA876237B0F021A6c6D852d6c26E107997cC5E81'
$explorer = 'https://elysium.kinetiq.xyz/explorer'
$verify = @('--verify', '--verifier', 'blockscout', '--verifier-url', "$explorer/api")

$pw = @(); if ($PasswordFile) { $pw = @('--password-file', $PasswordFile) }

function Invoke-Step([string]$Title, [string]$Script, [bool]$Broadcast) {
  Write-Host ''
  Write-Host "== $Title" -ForegroundColor Green
  $forgeArgs = @('script', $Script, '--rpc-url', 'elysium', '--account', $Account) + $pw + @('--slow')
  if ($Broadcast) { $forgeArgs += @('--broadcast') + $verify }
  & $forge @forgeArgs
  if ($LASTEXITCODE -ne 0) { throw "$Title failed (exit $LASTEXITCODE). Nothing after this step was sent." }
}

function Get-Deployed([string]$ScriptFile, [string]$ContractName) {
  $path = "broadcast\$ScriptFile\$chainId\run-latest.json"
  $json = Get-Content $path -Raw | ConvertFrom-Json
  $tx = $json.transactions | Where-Object { $_.contractName -eq $ContractName } | Select-Object -First 1
  if (-not $tx) { throw "Couldn't find $ContractName in $path" }
  return $tx.contractAddress
}

# ---------------------------------------------------------------- preflight
$id = (& $cast chain-id --rpc-url $rpcUrl).Trim()
if ($id -ne "$chainId") { throw "RPC returned chain $id, expected $chainId" }
if ([int](& $cast codesize $poolManager --rpc-url $rpcUrl) -eq 0) { throw "No PoolManager code at $poolManager" }

$deployer = (& $cast wallet address --account $Account @pw).Trim()
$balance = [double](& $cast balance $deployer --ether --rpc-url $rpcUrl)
$gasPrice = [double](& $cast gas-price --rpc-url $rpcUrl)
$estimate = 19e6 * $gasPrice / 1e18
Write-Host "Deployer   $deployer"
Write-Host ("Balance    {0:N5} HYPE   (deploy needs about {1:N5} HYPE at today's gas price)" -f $balance, $estimate)
if ($balance -lt $estimate * 1.5) { throw "Not enough HYPE for gas. Send at least $([math]::Round($estimate * 2, 4)) HYPE to $deployer." }

$env:POOL_MANAGER = $poolManager
$env:TREASURY = $deployer
# A stray SHARE_CAP in the shell would silently override -CapWhype.
Remove-Item Env:SHARE_CAP -ErrorAction SilentlyContinue

$createPool = [bool]$PairToken
if ($createPool) {
  if ($Price -le 0) { throw "-Price is required with -PairToken (how many PairToken one WHYPE is worth)." }
  $sym = (& $cast call $PairToken 'symbol()(string)' --rpc-url $rpcUrl).Trim().Trim('"')
  $pairDec = [int](& $cast call $PairToken 'decimals()(uint8)' --rpc-url $rpcUrl)
  # Uniswap sorts by address. Price as token1 per token0 in raw units, then tick = ln(p) / ln(1.0001).
  $whypeIsToken0 = [System.Numerics.BigInteger]::Parse('0' + $whype.Substring(2), 'AllowHexSpecifier') -lt `
                   [System.Numerics.BigInteger]::Parse('0' + $PairToken.Substring(2), 'AllowHexSpecifier')
  if ($whypeIsToken0) { $raw = $Price * [math]::Pow(10, $pairDec - 18) }
  else { $raw = (1 / $Price) * [math]::Pow(10, 18 - $pairDec) }
  $tick = [int][math]::Round([math]::Log($raw) / [math]::Log(1.0001))

  $env:TOKEN_A = $whype
  $env:TOKEN_B = $PairToken
  $env:FEE = "$Fee"
  $env:TICK_SPACING = "$TickSpacing"
  $env:HALF_WIDTH = "$HalfWidth"
  $env:INITIAL_TICK = "$tick"
  $env:GUARDIAN = $deployer
  # The script takes the cap in token0 units. If WHYPE is token1, convert through the price.
  if ($CapWhype -le 0) { $env:CAP_TOKEN0 = '0' }
  elseif ($whypeIsToken0) { $env:CAP_TOKEN0 = [System.Numerics.BigInteger]::new($CapWhype * 1e18).ToString() }
  else { $env:CAP_TOKEN0 = [System.Numerics.BigInteger]::new($CapWhype * $Price * [math]::Pow(10, $pairDec)).ToString() }

  Write-Host "Pool       WHYPE / $sym   1 WHYPE = $Price $sym   fee $($Fee / 10000)%   start tick $tick"
  Write-Host "Cap        $(if ($CapWhype -le 0) { 'none' } else { "about $CapWhype WHYPE plus matching $sym" })"
}

# ---------------------------------------------------------------- 1. simulate everything
Write-Host ''
Write-Host '== Simulating against live Elysium mainnet (nothing is sent)' -ForegroundColor Cyan
Invoke-Step 'Simulate: EVG token, staking, factory' 'script/DeployCore.s.sol' $false
if ($createPool) {
  # The pool step needs the factory's address, which only exists after a real deploy. The fork
  # rehearsal test covers it end to end against live state.
  $env:RUN_FORK = 'true'
  & $forge test --mc ForkRehearsal --mt test_MainnetFullDeploy -j 1
  if ($LASTEXITCODE -ne 0) { throw 'Mainnet fork rehearsal failed. Nothing was sent.' }
}
if ($DryRun) { Write-Host ''; Write-Host 'Dry run finished. Nothing was sent.' -ForegroundColor Green; exit 0 }

# ---------------------------------------------------------------- 2. confirm
Write-Host ''
Write-Host 'This deploys UNAUDITED contracts to Elysium MAINNET and spends real HYPE.' -ForegroundColor Yellow
Write-Host "All 1,000,000,000 EVG will be minted to $deployer." -ForegroundColor Yellow
if ((Read-Host 'Type DEPLOY to continue') -ne 'DEPLOY') { Write-Host 'Cancelled. Nothing was sent.'; exit 1 }

# ---------------------------------------------------------------- 3. deploy
Invoke-Step '1/2  EVG token, staking, factory' 'script/DeployCore.s.sol' $true
$evg = Get-Deployed 'DeployCore.s.sol' 'EvergreenToken'
$staking = Get-Deployed 'DeployCore.s.sol' 'EvergreenStaking'
$factory = Get-Deployed 'DeployCore.s.sol' 'EvergreenFactory'

$hook = $null
if ($createPool) {
  $env:FACTORY = $factory
  Invoke-Step "2/2  WHYPE / $sym Evergreen pool" 'script/CreatePool.s.sol' $true
  $hook = (& $cast call $factory 'allHooks(uint256)(address)' 0 --rpc-url $rpcUrl).Trim()
}

New-Item -ItemType Directory -Force deployments | Out-Null
[ordered]@{
  network = 'elysium-mainnet'; chainId = $chainId; deployedAt = (Get-Date).ToString('s'); deployer = $deployer
  poolManager = $poolManager; whype = $whype; evg = $evg; staking = $staking; factory = $factory; firstPoolHook = $hook
} | ConvertTo-Json | Set-Content -Encoding utf8 deployments\mainnet.json

Write-Host ''
Write-Host '== Done. Evergreen is on Elysium mainnet.' -ForegroundColor Green
Get-Content deployments\mainnet.json
Write-Host ''
Write-Host "Explorer: $explorer/address/$factory"
Write-Host 'web\config.js was NOT changed. Point it at these addresses when you are ready to go public.'
