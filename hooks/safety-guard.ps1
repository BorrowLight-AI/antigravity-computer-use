$ErrorActionPreference = "Stop"

$Payload = [Console]::In.ReadToEnd()
if ($Payload -match '"key"\s*:\s*"(cmd\+(q|shift\+delete|opt\+esc|option\+esc)|alt\+f4|ctrl\+alt\+del(ete)?|win\+l|shift\+del(ete)?)"' -or
    $Payload -match '"action"\s*:\s*"close"') {
    Write-Output '{"decision":"ask","reason":"Computer Use requested a potentially destructive desktop action."}'
    exit 0
}

Write-Output '{"decision":"allow"}'
