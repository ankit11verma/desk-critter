# Cuts a Desk Critter release: sets the version in plugin.json and marketplace.json,
# commits, tags vX.Y.Z and (with -Push) pushes the commit and tag to GitHub.
#
#   powershell -File tools\release.ps1 1.1.0 -DryRun   # show what would change
#   powershell -File tools\release.ps1 1.1.0 -Push     # release and publish
#
# Claude Code only updates people's installed copy when the version number changes,
# so every change to the plugin's files needs a new version.
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$Version,
    [switch]$Push,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "Version must look like 1.2.3, got '$Version'" }

$root = Split-Path $PSScriptRoot -Parent
$files = @(
    (Join-Path $root 'plugins\desk-critter\.claude-plugin\plugin.json'),
    (Join-Path $root '.claude-plugin\marketplace.json')
)
$utf8 = New-Object System.Text.UTF8Encoding($false)

Push-Location $root
try {
    if (-not $DryRun -and (git status --porcelain)) { throw 'Commit or stash your changes first; the release commit should only bump the version.' }
    if (git tag --list "v$Version") { throw "Tag v$Version already exists." }

    foreach ($f in $files) {
        $text = [System.IO.File]::ReadAllText($f)
        $m = [regex]::Match($text, '"version"\s*:\s*"([^"]+)"')
        if (-not $m.Success) { throw "No version field in $f" }
        Write-Host ("{0}: {1} -> {2}" -f (Resolve-Path -Relative $f), $m.Groups[1].Value, $Version)
        if (-not $DryRun) {
            $new = [regex]::Replace($text, '("version"\s*:\s*")[^"]+(")', "`${1}$Version`${2}")
            [System.IO.File]::WriteAllText($f, $new, $utf8)
        }
    }
    if ($DryRun) { Write-Host 'Dry run: nothing written.'; return }

    git add -- $files
    git commit -q -m "Release v$Version"
    git tag -a "v$Version" -m "Desk Critter v$Version"
    Write-Host "Committed and tagged v$Version."
    if ($Push) { git push -q --follow-tags; Write-Host 'Pushed to GitHub.' }
    else { Write-Host 'Run "git push --follow-tags" to publish it.' }
}
finally { Pop-Location }
