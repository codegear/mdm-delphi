# Delphi 版 MDM —— 构建脚本
#
#   powershell -ExecutionPolicy Bypass -File build.ps1            编译全部 + 运行单元测试
#   powershell -ExecutionPolicy Bypass -File build.ps1 -Tests     只编译并运行测试
#   powershell -ExecutionPolicy Bypass -File build.ps1 -E2E       另外跑本地端到端测试（需要 Node.js）
#   powershell -ExecutionPolicy Bypass -File build.ps1 -Clean     清理输出
#
# 需要 RAD Studio 10.3（或更高）的 Win32 编译器 dcc32.exe。

param(
  [switch]$Tests,
  [switch]$Clean,
  [switch]$NoRunTests,
  [switch]$E2E
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$bin  = Join-Path $root 'bin'
$dcu  = Join-Path $root 'dcu'

function Find-Compiler([string]$Name) {
  $c = Get-Command $Name -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  $versions = @('20.0', '21.0', '22.0', '23.0')
  foreach ($v in $versions) {
    $p = "C:\Program Files (x86)\Embarcadero\Studio\$v\bin\$Name"
    if (Test-Path $p) { return $p }
  }
  throw "找不到 $Name（需要 RAD Studio 的 Win32 编译器）"
}

$dcc = Find-Compiler 'dcc32.exe'
Write-Host "编译器: $dcc"

if ($Clean) {
  foreach ($d in @($bin, $dcu)) {
    if (Test-Path $d) { Remove-Item $d -Recurse -Force }
  }
  Write-Host '已清理输出目录'
  if (-not $Tests -and -not $E2E) { return }
}

# 源码统一为 UTF-8 with BOM（dcc32 靠 BOM 识别中文），已有 BOM 就不动文件
$enc = New-Object System.Text.UTF8Encoding($true)
Get-ChildItem $root -Recurse -Include *.pas, *.dpr, *.inc |
  Where-Object { $_.FullName -notmatch '\\bin\\|\\dcu\\' } |
  ForEach-Object {
    $bytes = [System.IO.File]::ReadAllBytes($_.FullName)
    if ($bytes.Length -lt 3 -or $bytes[0] -ne 0xEF -or $bytes[1] -ne 0xBB -or $bytes[2] -ne 0xBF) {
      $t = [System.IO.File]::ReadAllText($_.FullName)
      [System.IO.File]::WriteAllText($_.FullName, $t, $enc)
    }
  }

New-Item -ItemType Directory -Force -Path $bin, $dcu | Out-Null

# 编译资源（manifest：现代控件外观 + 高 DPI）。
# brcc32 是老式 ANSI 程序，路径里有中文就报 “File creation failed”，
# 所以在纯 ASCII 的临时目录里编译，再拷回 res\app.res。
$brcc = Join-Path (Split-Path $dcc) 'brcc32.exe'
if (Test-Path $brcc) {
  $tmpRes = Join-Path $env:TEMP 'mdm_res_build'
  New-Item -ItemType Directory -Force -Path $tmpRes | Out-Null
  Copy-Item (Join-Path $root 'res\app.rc') $tmpRes -Force
  Copy-Item (Join-Path $root 'res\app.manifest') $tmpRes -Force
  Push-Location $tmpRes
  try {
    & $brcc 'app.rc'
    if ($LASTEXITCODE -ne 0) { throw "资源编译失败（退出码 $LASTEXITCODE）" }
    Copy-Item (Join-Path $tmpRes 'app.res') (Join-Path $root 'res\app.res') -Force
  } finally {
    Pop-Location
  }
}

function Invoke-Dcc([string]$dpr, [string]$outDir) {
  $dccArgs = @(
    $dpr,
    "-U$root\src",
    "-U$root\ui",
    "-E$outDir",
    "-N0$dcu",
    '-B',
    '-Q'
  )
  Push-Location (Split-Path $dpr)
  try {
    & $dcc @dccArgs
    if ($LASTEXITCODE -ne 0) { throw "编译失败：$dpr（退出码 $LASTEXITCODE）" }
  } finally {
    Pop-Location
  }
}

Write-Host '编译单元测试...'
Invoke-Dcc (Join-Path $root 'tests\Tests.dpr') $bin
Write-Host '编译引擎端到端测试...'
Invoke-Dcc (Join-Path $root 'tests\EngineTest.dpr') $bin

if (-not $NoRunTests) {
  Write-Host ''
  & (Join-Path $bin 'Tests.exe') --ui
  if ($LASTEXITCODE -ne 0) { throw "单元测试失败（退出码 $LASTEXITCODE）" }
}

if (-not $Tests) {
  Write-Host ''
  Write-Host '编译主程序...'
  Invoke-Dcc (Join-Path $root 'MDM.dpr') $bin
  Write-Host "完成：$(Join-Path $bin 'MDM.exe')"
}

if ($E2E) {
  Write-Host ''
  Write-Host '运行端到端测试...'
  & (Join-Path $root 'tests\run-e2e.ps1')
  if ($LASTEXITCODE -ne 0) { throw '端到端测试失败' }
}
