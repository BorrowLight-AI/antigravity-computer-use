param()

$ErrorActionPreference = "Stop"

$RootDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$WindowsDir = Join-Path $RootDir "windows"
$BinDir = Join-Path $RootDir "bin"

if (-not (Test-Path $BinDir)) {
    New-Item -ItemType Directory -Path $BinDir -Force | Out-Null
}

Write-Host "Building ag-cu-mcp.exe (release)..."
Push-Location $WindowsDir
try {
    & cargo build --release
    if ($LASTEXITCODE -ne 0) {
        throw "cargo build --release failed with exit code $LASTEXITCODE"
    }
} finally {
    Pop-Location
}

$BuiltExe = Join-Path $WindowsDir "target\release\ag-cu-mcp.exe"
$OutExe = Join-Path $BinDir "ag-cu-mcp.exe"
Copy-Item -Path $BuiltExe -Destination $OutExe -Force

$Item = Get-Item $OutExe
Write-Host ("Built binary: {0} ({1:N0} bytes)" -f $Item.FullName, $Item.Length)
