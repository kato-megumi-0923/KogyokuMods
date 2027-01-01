# 一键打包深度绑定的双外置模组合集包：kogyoku.capture + kogyoku.world
# 产物可直接拖入小玉工具箱「插件 → 导入模组…」，一次原子安装/升级两套模组。
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$distDir = Join-Path $root "dist"
New-Item -ItemType Directory -Force -Path $distDir | Out-Null

$capDir = Join-Path $root "kogyoku.capture"
$wldDir = Join-Path $root "kogyoku.world"

Write-Host "=== [1/3] 校验并构建 kogyoku.capture ==="
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $capDir "build.ps1")
if ($LASTEXITCODE -ne 0) { throw "kogyoku.capture build failed" }

Write-Host "=== [2/3] 校验并构建 kogyoku.world ==="
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $wldDir "build.ps1")
if ($LASTEXITCODE -ne 0) { throw "kogyoku.world build failed" }

function Read-ModIniVersion($dir) {
    $raw = Get-Content -Raw -Encoding UTF8 (Join-Path $dir "mod.ini")
    if ($raw -match '(?m)^version=(.+)$') { return $Matches[1].Trim() }
    return "0.0.0"
}
function Read-BuildMetaFull($dir) {
    $raw = Get-Content -Raw -Encoding UTF8 (Join-Path $dir "build_meta.lua")
    if ($raw -match 'full\s*=\s*"([^"]+)"') { return $Matches[1].Trim() }
    return "dev"
}

$capVer = Read-ModIniVersion $capDir
$wldVer = Read-ModIniVersion $wldDir
$capFull = Read-BuildMetaFull $capDir
$wldFull = Read-BuildMetaFull $wldDir

$capZip = Join-Path $distDir ("kogyoku.capture-{0}.zip" -f $capVer)
$wldZip = Join-Path $distDir ("kogyoku.world-{0}.zip" -f $wldVer)
if (-not (Test-Path $capZip)) { throw "Missing capture zip: $capZip" }
if (-not (Test-Path $wldZip)) { throw "Missing world zip: $wldZip" }

Write-Host "=== [3/3] 合并为单个合集 ZIP 包 ==="
# 清理旧合集包
Get-ChildItem -File -Path $distDir -Filter "kogyoku.world-suite-*.zip" -ErrorAction SilentlyContinue | Remove-Item -Force

$bundleName = "kogyoku.world-suite-{0}-{1}.zip" -f $capVer, $wldVer
$bundlePath = Join-Path $distDir $bundleName

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$outZip = [System.IO.Compression.ZipFile]::Open($bundlePath, [System.IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($srcZipPath in @($capZip, $wldZip)) {
        $inZip = [System.IO.Compression.ZipFile]::OpenRead($srcZipPath)
        try {
            foreach ($entry in $inZip.Entries) {
                if ($entry.FullName.EndsWith("/")) { continue }
                $dest = $outZip.CreateEntry($entry.FullName, [System.IO.Compression.CompressionLevel]::Optimal)
                $inStream = $entry.Open()
                $outStream = $dest.Open()
                try {
                    $inStream.CopyTo($outStream)
                } finally {
                    $outStream.Dispose()
                    $inStream.Dispose()
                }
            }
        } finally {
            $inZip.Dispose()
        }
    }

    # 顶层 README.md（小玉多模组合集校验允许的说明文件）
    $readmeText = @"
# 小玉大世界外置模组合集包

包含以下两个协同模组（直接将本 ZIP 拖入小玉工具箱「插件 → 导入模组…」即可一次安装/升级）：

- kogyoku.capture（奇波刷怪星结）：$capFull
- kogyoku.world（大世界探索采集）：$wldFull
"@
    $readmeEntry = $outZip.CreateEntry("README.md", [System.IO.Compression.CompressionLevel]::Optimal)
    $sw = New-Object System.IO.StreamWriter($readmeEntry.Open(), (New-Object System.Text.UTF8Encoding($false)))
    try {
        $sw.Write($readmeText)
    } finally {
        $sw.Dispose()
    }
} finally {
    $outZip.Dispose()
}

# 清理中间散装单包，避免 dist 中混杂单包导致群发误选
Remove-Item -Force -ErrorAction SilentlyContinue $capZip, $wldZip

$info = Get-Item $bundlePath
$hash = (Get-FileHash $bundlePath -Algorithm SHA256).Hash.ToLower()
Write-Host ""
Write-Host "BundleBuilt: $bundlePath ($($info.Length) bytes)"
Write-Host "  kogyoku.capture: $capFull"
Write-Host "  kogyoku.world  : $wldFull"
Write-Host "SHA256: $hash"
