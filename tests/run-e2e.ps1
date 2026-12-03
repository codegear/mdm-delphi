# 引擎端到端测试：
#   1. 本地 Range 服务器（Node）跑 5 个 HTTP 场景
#   2. 本地 BT swarm（tracker + 做种 peer）跑 3 个 BitTorrent 场景
#   3. 界面里加 magnet 任务，验证 UI 接线
#
#   powershell -ExecutionPolicy Bypass -File tests\run-e2e.ps1
#
# 需要：build.ps1 已编译好的 bin\EngineTest.exe、bin\BTTEst.exe，以及 Node.js。

param(
  [int]$SizeMB = 8,
  # magnet 目前默认关闭（MDM_MAGNET_ENABLED = False），打开后再加 -WithMagnet 跑相关场景
  [switch]$WithMagnet
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$bin = Join-Path $root 'bin'
$www = Join-Path $bin 'tmp\www'
$exe = Join-Path $bin 'EngineTest.exe'
$btExe = Join-Path $bin 'BTTEst.exe'

if (-not (Test-Path $exe)) { throw "找不到 $exe，请先运行 build.ps1" }
if (-not (Test-Path $btExe)) { throw "找不到 $btExe，请先运行 build.ps1" }
$node = (Get-Command node.exe -ErrorAction SilentlyContinue).Source
if (-not $node) { throw '找不到 node.exe' }

New-Item -ItemType Directory -Force -Path $www | Out-Null

# 生成测试文件（内容固定，便于复现）
$big = Join-Path $www 'big.bin'
if (-not (Test-Path $big) -or ((Get-Item $big).Length -ne $SizeMB * 1MB)) {
  $tmp = [System.IO.Path]::GetTempFileName()
  $fs = [System.IO.File]::Create($tmp)
  try {
    $buf = New-Object byte[] 65536
    $rng = [System.Random]::new(20261122)
    $left = $SizeMB * 1MB
    while ($left -gt 0) {
      $n = [Math]::Min($buf.Length, $left)
      $rng.NextBytes($buf)
      $fs.Write($buf, 0, $n)
      $left -= $n
    }
  } finally { $fs.Close() }
  Move-Item $tmp $big -Force
}

$jobs = @()

function Test-Port([int]$Port) {
  $client = New-Object System.Net.Sockets.TcpClient
  try {
    $iar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
    if (-not $iar.AsyncWaitHandle.WaitOne(300)) { return $false }
    $client.EndConnect($iar)
    return $true
  } catch {
    return $false
  } finally {
    $client.Close()
  }
}

function Wait-Ports([int[]]$Ports, [string]$What) {
  $deadline = (Get-Date).AddSeconds(25)
  while ($true) {
    $all = $true
    foreach ($p in $Ports) { if (-not (Test-Port $p)) { $all = $false; break } }
    if ($all) { return }
    if ((Get-Date) -gt $deadline) { throw "$What 没能启动（端口 $($Ports -join ','))" }
    Start-Sleep -Milliseconds 200
  }
}

function Start-Node([string]$Script, [string[]]$ScriptArgs, [int[]]$Ports, [string]$What) {
  $j = Start-Job -ScriptBlock {
    param($node, $script, $a)
    & $node $script @a
  } -ArgumentList $node, $Script, $ScriptArgs
  $script:jobs += $j
  Wait-Ports $Ports $What
  Start-Sleep -Milliseconds 500
}

function Invoke-Scenario([string]$Name, [string[]]$TestArgs) {
  Write-Host ''
  Write-Host "== $Name" -ForegroundColor Cyan
  $out = & $exe @TestArgs 2>&1
  Write-Host ($out -join "`n")
  if ($LASTEXITCODE -ne 0) { throw "$Name 失败（退出码 $LASTEXITCODE）" }
}

function Invoke-BT([string]$Name, [string[]]$TestArgs) {
  Write-Host ''
  Write-Host "== $Name" -ForegroundColor Cyan
  $out = & $btExe @TestArgs 2>&1
  Write-Host ($out -join "`n")
  if ($LASTEXITCODE -ne 0) { throw "$Name 失败（退出码 $LASTEXITCODE）" }
}

try {
  # ---------- HTTP 引擎 ----------
  Start-Node (Join-Path $root 'tools\range-server.js') @($www, '8731') @(8731) 'HTTP 服务器'
  Start-Node (Join-Path $root 'tools\range-server.js') @($www, '8732', '--no-range') @(8732) '不支持分段的服务器'
  Start-Node (Join-Path $root 'tools\range-server.js') @($www, '8733', '--slow', '100') @(8733) '限速服务器'

  $src = $big
  $work = Join-Path $bin 'tmp\e2e'
  if (Test-Path $work) { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }

  Invoke-Scenario '完整下载（8 连接）' @('full', 'http://127.0.0.1:8731/big.bin', (Join-Path $work 'full'), $src, '8')
  Invoke-Scenario '服务器不支持分段（自动单连接）' @('norange', 'http://127.0.0.1:8732/big.bin', (Join-Path $work 'norange'), $src, '8')
  Invoke-Scenario '暂停后续传' @('resume', 'http://127.0.0.1:8733/big.bin', (Join-Path $work 'resume'), $src, '4')
  $env:APPDATA = Join-Path $work 'appdata'
  Invoke-Scenario '界面：暂停后立刻点开始' @('ui2', 'http://127.0.0.1:8733/big.bin', (Join-Path $work 'ui2'), $src, '4')
  Invoke-Scenario '续传时文件已改变' @('changed', 'http://127.0.0.1:8733/changed.bin', (Join-Path $work 'changed'), (Join-Path $www 'changed.bin'), '4')

  # ---------- BitTorrent（全速 swarm） ----------
  $btDir = Join-Path $bin 'tmp\bt'
  Start-Node (Join-Path $root 'tools\bt-swarm.js') @($btDir, '8801', '6882', '--size', '512', '--piece', '64') @(8801, 6882) 'BT swarm'

  $btMagnet = (Get-Content (Join-Path $btDir 'magnet.txt') -Raw).Trim()
  Invoke-BT 'BitTorrent：.torrent 下载' @((Join-Path $btDir 'payload.torrent'), (Join-Path $work 'bt'), (Join-Path $btDir 'payload.bin'))

  if (-not $WithMagnet) {
    Write-Host ''
    Write-Host '（MDM_MAGNET_ENABLED = False：跳过 magnet / DHT / 界面 magnet 场景；要跑请加 -WithMagnet）' -ForegroundColor Yellow
  }

  if ($WithMagnet) {
  Invoke-BT 'BitTorrent：magnet（ut_metadata）' @($btMagnet, (Join-Path $work 'magnet'), (Join-Path $btDir 'payload.bin'))

  # ---------- DHT：完全不带 tracker 的 magnet ----------
  $infoHash = ($btMagnet -replace '^.*btih:([0-9a-f]+).*$', '$1')
  # DHT 节点是纯 UDP 的，没法用 TCP 探端口，直接起 job 再等一下
  $dhtJob = Start-Job -ScriptBlock {
    param($node, $script, $hash)
    & $node $script 6881 6882 $hash
  } -ArgumentList $node, (Join-Path $root 'tools\dht-node.js'), $infoHash
  $jobs += $dhtJob
  Start-Sleep -Milliseconds 1200
  $env:MDM_DHT_NODES = '127.0.0.1:6881'
  $noTr = ($btMagnet -replace '&tr=.*$', '')
  Write-Host ''
  Write-Host '== BitTorrent：magnet 没有 tracker（走 DHT）' -ForegroundColor Cyan
  $out = & $btExe $noTr (Join-Path $work 'btdht') (Join-Path $btDir 'payload.bin') 2>&1
  Write-Host ($out -join "`n")
  if ($LASTEXITCODE -ne 0) { throw "DHT 场景失败（退出码 $LASTEXITCODE）" }
  Remove-Item Env:\MDM_DHT_NODES -ErrorAction SilentlyContinue
  }   # if ($WithMagnet)：magnet / DHT 场景到此结束（.torrent 的续传场景下面照常跑）
  # ---------- BitTorrent 续传（限速 swarm，本地全速根本来不及暂停） ----------
  $slowDir = Join-Path $bin 'tmp\btslow'
  Start-Node (Join-Path $root 'tools\bt-swarm.js') @($slowDir, '8803', '6884', '--size', '8192', '--piece', '64', '--slow', '12') @(8803, 6884) '限速 BT swarm'
  Invoke-BT 'BitTorrent：暂停后断点续传' @('resume', (Join-Path $slowDir 'payload.torrent'), (Join-Path $work 'btresume'), (Join-Path $slowDir 'payload.bin'))

  if ($WithMagnet) {
  # ---------- 界面里加 magnet ----------
  Write-Host ''
  Write-Host '== BitTorrent：界面里加 magnet 任务' -ForegroundColor Cyan
  $env:APPDATA = Join-Path $work 'appdata'
  $out = & $exe 'btui' $btMagnet (Join-Path $work 'btui') (Join-Path $btDir 'payload.bin') 2>&1
  Write-Host ($out -join "`n")
  if ($LASTEXITCODE -ne 0) { throw "BT 界面场景失败（退出码 $LASTEXITCODE）" }
  }   # if ($WithMagnet)

  Write-Host ''
  Write-Host '全部端到端场景通过。' -ForegroundColor Green
} finally {
  foreach ($j in $jobs) {
    Stop-Job $j -ErrorAction SilentlyContinue
    Remove-Job $j -Force -ErrorAction SilentlyContinue
  }
  Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue | ForEach-Object {
    if ($_.CommandLine -and ($_.CommandLine -like '*range-server.js*' -or $_.CommandLine -like '*bt-swarm.js*')) {
      Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
    }
  }
}
