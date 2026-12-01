param(
    [switch]$SkipBuild,
    [switch]$Check,
    [string]$PluginDir = ""
)

$ErrorActionPreference = "Stop"

$RootDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if ([string]::IsNullOrWhiteSpace($PluginDir)) {
    if (-not [string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_PLUGIN_DIR)) {
        $PluginDir = $env:ANTIGRAVITY_PLUGIN_DIR
    } else {
        $PluginDir = Join-Path $env:USERPROFILE ".gemini\config\plugins\computer-use"
    }
}

$PluginMeta = Get-Content (Join-Path $RootDir "plugin.json") -Raw -Encoding UTF8 | ConvertFrom-Json
$Version = if ($PluginMeta.version) { $PluginMeta.version } else { "0.1.0" }

if (-not $SkipBuild -and -not $Check) {
    & (Join-Path $RootDir "scripts\build.ps1")
}

$SourceExe = Join-Path $RootDir "bin\ag-cu-mcp.exe"
if (-not (Test-Path $SourceExe)) {
    throw "Missing built binary at $SourceExe. Run scripts/build.ps1 first."
}

$ActualVer = (& $SourceExe --version).Trim()
if ($ActualVer -ne "ag-cu-mcp $Version") {
    throw "Binary version mismatch: expected 'ag-cu-mcp $Version', got '$ActualVer'"
}

if ($Check) {
    Write-Host "INSTALL_CHECK_OK version=$Version exe=$SourceExe"
    exit 0
}

$HashHex = (Get-FileHash -Path $SourceExe -Algorithm SHA256).Hash.ToLower().Substring(0, 8)
$BinName = "ag-cu-mcp-$Version-$HashHex.exe"

Write-Host "Installing plugin v$Version to $PluginDir..."
$BinOutDir = Join-Path $PluginDir "bin"
$RulesOutDir = Join-Path $PluginDir "rules"
$SkillsOutDir = Join-Path $PluginDir "skills\computer-use"
$HooksOutDir = Join-Path $PluginDir "hooks"

foreach ($d in @($BinOutDir, $RulesOutDir, $SkillsOutDir, $HooksOutDir)) {
    New-Item -ItemType Directory -Path $d -Force | Out-Null
}

Copy-Item (Join-Path $RootDir "plugin.json") (Join-Path $PluginDir "plugin.json") -Force
Copy-Item (Join-Path $RootDir "rules\AGENTS.md") (Join-Path $RulesOutDir "AGENTS.md") -Force
Copy-Item (Join-Path $RootDir "skills\computer-use\SKILL.md") (Join-Path $SkillsOutDir "SKILL.md") -Force
Copy-Item (Join-Path $RootDir "hooks\safety-guard.ps1") (Join-Path $HooksOutDir "safety-guard.ps1") -Force
Copy-Item (Join-Path $RootDir "README.md") (Join-Path $PluginDir "README.md") -Force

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
Copy-Item -Path $SourceExe -Destination $TmpExe -Force
Move-Item -Path $TmpExe -Destination $TargetExe -Force

$McpConfig = [ordered]@{
    "mcpServers" = [ordered]@{
        "computer-use" = [ordered]@{
            "command" = $TargetExe
        }
    }
}
$McpConfig | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $PluginDir "mcp_config.json") -Encoding UTF8

# Clean up unlocked legacy executables; skip any still locked by an active MCP session
Get-ChildItem -Path $BinOutDir -Filter "ag-cu-mcp*.exe" -ErrorAction SilentlyContinue | ForEach-Object {
    if ($_.Name -ne $BinName) {
        try {
            Remove-Item -Path $_.FullName -Force -ErrorAction Stop
            Write-Host "Removed unused legacy binary: $($_.Name)"
        } catch {
            Write-Host "Keeping active legacy binary (locked by another session): $($_.Name)"
        }
    }
}

Write-Host "Installed successfully to $PluginDir"
Write-Host "Binary: $TargetExe"
