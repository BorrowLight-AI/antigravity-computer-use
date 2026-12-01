param(
    [string]$Tag = "",
    [string]$OutDir = ""
)

$ErrorActionPreference = "Stop"

$RootDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $RootDir "dist"
}

$PluginMeta = Get-Content (Join-Path $RootDir "plugin.json") -Raw -Encoding UTF8 | ConvertFrom-Json
$Version = $PluginMeta.version
if (-not [string]::IsNullOrWhiteSpace($Tag)) {
    $TagVer = $Tag.TrimStart("v")
    if ($TagVer -ne $Version) {
        throw "Tag version '$TagVer' does not match plugin.json version '$Version'."
    }
}

& (Join-Path $RootDir "scripts\build.ps1")

$BundleName = "antigravity-computer-use-$Version-windows-x64"
$StageRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("ag-cu-stage-" + [System.Guid]::NewGuid().ToString("N"))
$BundleDir = Join-Path $StageRoot $BundleName

try {
    foreach ($d in @(
        (Join-Path $BundleDir "bin"),
        (Join-Path $BundleDir "rules"),
        (Join-Path $BundleDir "skills\computer-use"),
        (Join-Path $BundleDir "hooks")
    )) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }

    Copy-Item (Join-Path $RootDir "plugin.json") (Join-Path $BundleDir "plugin.json") -Force
    Copy-Item (Join-Path $RootDir "rules\AGENTS.md") (Join-Path $BundleDir "rules\AGENTS.md") -Force
    Copy-Item (Join-Path $RootDir "skills\computer-use\SKILL.md") (Join-Path $BundleDir "skills\computer-use\SKILL.md") -Force
    Copy-Item (Join-Path $RootDir "hooks\safety-guard.ps1") (Join-Path $BundleDir "hooks\safety-guard.ps1") -Force
    Copy-Item (Join-Path $RootDir "LICENSE") (Join-Path $BundleDir "LICENSE") -Force
    Copy-Item (Join-Path $RootDir "README.md") (Join-Path $BundleDir "README.md") -Force
    Copy-Item (Join-Path $RootDir "README.zh-CN.md") (Join-Path $BundleDir "README.zh-CN.md") -Force
    Copy-Item (Join-Path $RootDir "bin\ag-cu-mcp.exe") (Join-Path $BundleDir "bin\ag-cu-mcp.exe") -Force

    $BundleInstall = @'
param(
    [switch]$Check,
    [string]$PluginDir = ""
)

$ErrorActionPreference = "Stop"
$BundleDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($PluginDir)) {
    if (-not [string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_PLUGIN_DIR)) {
        $PluginDir = $env:ANTIGRAVITY_PLUGIN_DIR
    } else {
        $PluginDir = Join-Path $env:USERPROFILE ".gemini\config\plugins\computer-use"
    }
}

$Required = @(
    "plugin.json",
    "rules\AGENTS.md",
    "skills\computer-use\SKILL.md",
    "hooks\safety-guard.ps1",
    "bin\ag-cu-mcp.exe"
)
foreach ($req in $Required) {
    if (-not (Test-Path (Join-Path $BundleDir $req))) {
        throw "Bundle missing required file: $req"
    }
}

$Meta = Get-Content (Join-Path $BundleDir "plugin.json") -Raw -Encoding UTF8 | ConvertFrom-Json
$Version = $Meta.version
$ExePath = Join-Path $BundleDir "bin\ag-cu-mcp.exe"
$ActualVer = (& $ExePath --version).Trim()
if ($ActualVer -ne "ag-cu-mcp $Version") {
    throw "Binary version mismatch: expected 'ag-cu-mcp $Version', got '$ActualVer'"
}

if ($Check) {
    Write-Host "BUNDLE_CHECK_OK version=$Version dir=$BundleDir"
    exit 0
}

$HashHex = (Get-FileHash -Path $ExePath -Algorithm SHA256).Hash.ToLower().Substring(0, 8)
$BinName = "ag-cu-mcp-$Version-$HashHex.exe"

$BinOutDir = Join-Path $PluginDir "bin"
$RulesOutDir = Join-Path $PluginDir "rules"
$SkillsOutDir = Join-Path $PluginDir "skills\computer-use"
$HooksOutDir = Join-Path $PluginDir "hooks"
foreach ($d in @($BinOutDir, $RulesOutDir, $SkillsOutDir, $HooksOutDir)) {
    New-Item -ItemType Directory -Path $d -Force | Out-Null
}

Copy-Item (Join-Path $BundleDir "plugin.json") (Join-Path $PluginDir "plugin.json") -Force
Copy-Item (Join-Path $BundleDir "rules\AGENTS.md") (Join-Path $RulesOutDir "AGENTS.md") -Force
Copy-Item (Join-Path $BundleDir "skills\computer-use\SKILL.md") (Join-Path $SkillsOutDir "SKILL.md") -Force
Copy-Item (Join-Path $BundleDir "hooks\safety-guard.ps1") (Join-Path $HooksOutDir "safety-guard.ps1") -Force
Copy-Item (Join-Path $BundleDir "README.md") (Join-Path $PluginDir "README.md") -Force

$HooksConfig = [ordered]@{
    "computer-use-safety-audit" = [ordered]@{
        "enabled" = $false
        "PreToolUse" = @(
            [ordered]@{
                "matcher" = ".*cu_act|.*cu_window"
                "hooks" = @(
                    [ordered]@{
                        "type" = "command"
                        "command" = "powershell -NoProfile -ExecutionPolicy Bypass -File ./hooks/safety-guard.ps1"
                        "timeout" = 5
                    }
                )
            }
        )
    }
}
$HooksConfig | ConvertTo-Json -Depth 10 | Set-Content -Path (Join-Path $PluginDir "hooks.json") -Encoding UTF8

$TargetExe = Join-Path $BinOutDir $BinName
$TmpExe = Join-Path $BinOutDir ".$BinName.$PID.tmp.exe"
Copy-Item -Path $ExePath -Destination $TmpExe -Force
Move-Item -Path $TmpExe -Destination $TargetExe -Force

$McpConfig = [ordered]@{
    "mcpServers" = [ordered]@{
        "computer-use" = [ordered]@{
            "command" = $TargetExe
        }
    }
}
$McpConfig | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $PluginDir "mcp_config.json") -Encoding UTF8

Get-ChildItem -Path $BinOutDir -Filter "ag-cu-mcp*.exe" -ErrorAction SilentlyContinue | ForEach-Object {
    if ($_.Name -ne $BinName) {
        try {
            Remove-Item -Path $_.FullName -Force -ErrorAction Stop
        } catch {
        }
    }
}

Write-Host "Installed computer-use v$Version to $PluginDir"
'@
    Set-Content -Path (Join-Path $BundleDir "install.ps1") -Value $BundleInstall -Encoding UTF8

    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $OutAbs = (Resolve-Path $OutDir).Path
    $ZipName = "$BundleName.zip"
    $ZipPath = Join-Path $OutAbs $ZipName
    if (Test-Path $ZipPath) {
        Remove-Item $ZipPath -Force
    }
    Compress-Archive -Path $BundleDir -DestinationPath $ZipPath -CompressionLevel Optimal

    $ZipHash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLower()
    $SumsPath = Join-Path $OutAbs "SHA256SUMS"
    Set-Content -Path $SumsPath -Value "$ZipHash  $ZipName" -Encoding ASCII

    Write-Host "Packaged release artifact in ${OutAbs}:"
    Get-ChildItem $OutAbs | Format-Table Name, Length -AutoSize
    Get-Content $SumsPath
} finally {
    if (Test-Path $StageRoot) {
        Remove-Item -Path $StageRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
