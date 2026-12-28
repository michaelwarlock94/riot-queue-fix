<#
RiotRegionFix.ps1 - manual fallback for the Riot region-switch queue bug.
Normally you don't need this: RiotRegionWatcher.ps1 runs in the background and does it.

  -Mode Fix     (default) close the game client only, wait for region sync, relaunch it
  -Mode Soft    League only: reload just the League UI
  -Mode Status  show sign-in, region, open games (changes nothing)
  -Game auto|league|tft
#>
param(
    [ValidateSet('Fix','Soft','Status')][string]$Mode = 'Fix',
    [ValidateSet('auto','league','tft')][string]$Game = 'auto'
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'RiotCore.ps1')

if (-not (Get-RiotApi) -or -not (Get-Process -Name 'RiotClientServices' -ErrorAction SilentlyContinue)) {
    Say 'Riot Client is not running. Start it normally, sign in, then run this again.' 'Red'; exit 1
}
switch ($Mode) {
    'Status' {
        $a = Get-Account
        Say ("Signed in: {0}   Account region: {1}   Riot Client region synced: {2}" -f $a.signedIn, $a.platform, (Test-RegionSynced $a.platform))
        Say ("Game clients open: {0}" -f ((Get-RunningGames) -join ', '))
        foreach ($s in Get-GameSessions) { Say ("Session: {0} phase={1}" -f $s.productId, $s.phase) }
    }
    'Soft' {
        if (Test-InMatch) { Say 'A match is in progress - not touching anything.' 'Red'; exit 2 }
        $lcu = Get-LcuApi
        if (-not $lcu -or -not (Get-Process -Name 'LeagueClientUx' -ErrorAction SilentlyContinue)) { Say 'League client is not open - use Fix instead.' 'Red'; exit 1 }
        Say 'Reloading the League UI only...'
        [void](Invoke-Local $lcu POST '/riotclient/kill-and-restart-ux')
        Say 'Done.' 'Green'
    }
    'Fix' {
        if (Test-InMatch) { Say 'A match is in progress - not touching anything.' 'Red'; exit 2 }
        if (-not (Test-SignedIn)) { Say 'Not signed in - sign in first.' 'Red'; exit 1 }
        $was = Get-RunningGames
        $g = if ($Game -ne 'auto') { $Game } elseif ($was.Count -gt 0) { $was[0] } else { 'league' }
        foreach ($k in $was) { Close-Game $k }
        [void](Wait-RegionSync)
        Start-Sleep 2
        [void](Start-Game $g)
    }
}
