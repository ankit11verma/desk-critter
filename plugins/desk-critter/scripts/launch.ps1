# Starts Desk Critter if it is not already running. Called by Claude Code's
# SessionStart and UserPromptSubmit hooks; returns quickly either way.
$ErrorActionPreference = 'SilentlyContinue'
$Port = 47777
$Critter = Join-Path $PSScriptRoot 'desk-critter.ps1'

function Test-Up {
    try { $c = New-Object System.Net.Sockets.TcpClient; $c.Connect('127.0.0.1', $Port); $c.Close(); return $true }
    catch { return $false }
}

# Keep an existing "Start with Windows" shortcut pointing at this (possibly updated) copy.
$lnkPath = Join-Path ([Environment]::GetFolderPath('Startup')) 'Desk Critter.lnk'
if (Test-Path -LiteralPath $lnkPath) {
    $sh = New-Object -ComObject WScript.Shell
    $lnk = $sh.CreateShortcut($lnkPath)
    $want = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $Critter + '"'
    if ($lnk.Arguments -ne $want) { $lnk.Arguments = $want; $lnk.Save() }
}

if (Test-Up) { exit 0 }

Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$Critter`"")

for ($i = 0; $i -lt 30; $i++) {
    if (Test-Up) { exit 0 }
    Start-Sleep -Milliseconds 250
}
exit 0
