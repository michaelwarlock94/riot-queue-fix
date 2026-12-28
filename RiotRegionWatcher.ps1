<#
RiotRegionWatcher.ps1 - background agent that fixes the "can't queue after switching
region accounts" bug by itself.

It sleeps quietly and checks the Riot Client's local API every few seconds. It wakes up
and acts when you:
  1. sign out  -> closes any game client left open from the old account (stale state)
  2. sign in to an account on a DIFFERENT region (e.g. NA1 -> EUN1) -> arms the fix
  3. open League/TFT after that switch -> once the Riot Client's region has caught up,
     it does ONE clean relaunch of that game client (Riot Client stays open). That is
     the same relaunch that fixes it when done by hand.
It also covers switching between League and TFT: when you open one after having had the
other open, it closes the leftover one and relaunches the new one once. Untick
"Fix League/TFT switches" in the tray menu to turn that part off.
It never touches anything during a match, and stands down if League is already in a
lobby/queue (means queueing works). A full Riot Client restart resets it (no bug then).

Tray icon (system tray, near the clock): right-click for Fix now / Pause / Open log / Exit.
"Fix now" never relaunches a game: it resyncs the Riot Client region to the account and,
for League, reloads only the League UI.
Log: %LOCALAPPDATA%\RiotRegionWatcher\watcher.log
Run:  powershell -WindowStyle Hidden -File RiotRegionWatcher.ps1        (normal)
      powershell -File RiotRegionWatcher.ps1 -SelfTest                  (logic test, no side effects)
#>
param([switch]$SelfTest, [switch]$NoTray)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'RiotCore.ps1')

$SettleAfterGameStartSec = 8      # let the new game client register before relaunching it
$PendingExpireSec        = 900    # forget an armed switch after 15 min with no game opened
$SyncGiveUpSec           = 45     # if region never reports in sync, relaunch anyway after this
$ActivePollMs            = 2500
$IdlePollMs              = 15000

# ---------------------------------------------------------------------------
# Pure decision step: (state, observation) -> actions. No I/O, so it can be tested.
# obs: rcPid, signedIn, subject, platform, inSync, games(@()), inMatch, leaguePhase, now(seconds), gameSwitch
# ---------------------------------------------------------------------------
function New-WatchState { @{ rcPid = 0; signedIn = $false; subject = ''; platform = ''; pending = $null; outCount = 0; lastGame = ''; seen = @() } }

function Step-Watch($st, $obs) {
    $acts = New-Object System.Collections.ArrayList
    # No clear answer from the Riot Client this tick (busy/restarting its UI): change nothing.
    if ($null -eq $obs.signedIn) { return ,$acts }
    # Riot Client (re)started: fresh process has no stale state. Just learn the account.
    if ($obs.rcPid -ne $st.rcPid) {
        $st.rcPid = $obs.rcPid; $st.pending = $null; $st.outCount = 0
        $st.signedIn = $obs.signedIn; $st.subject = $obs.subject; $st.platform = $obs.platform
        $st.seen = @($obs.games); $st.lastGame = if ($st.seen.Count) { $st.seen[0] } else { '' }
        [void]$acts.Add("log:Riot Client session seen (pid $($obs.rcPid)); signed in: $($obs.signedIn); account region '$($obs.platform)'.")
        return ,$acts
    }
    if (-not $obs.signedIn) {
        # Require two signed-out answers in a row so one API blip never closes a game.
        if ($st.signedIn) {
            $st.outCount++
            if ($st.outCount -lt 2) { return ,$acts }
            [void]$acts.Add("log:Sign-out detected (was $($st.platform)).")
            if ($obs.games.Count -gt 0 -and -not $obs.inMatch) { foreach ($g in $obs.games) { [void]$acts.Add("close:$g") } }
            $st.signedIn = $false; $st.outCount = 0; $st.lastGame = ''
        }
        return ,$acts
    }
    $st.outCount = 0
    if ($obs.signedIn -and ($obs.subject -ne $st.subject -or $obs.platform -ne $st.platform)) {
        $from = $st.platform
        if ($from -and $obs.platform -and $obs.platform -ne $from) {
            $st.pending = @{ since = $obs.now; from = $from; to = $obs.platform; gameSeenAt = $null }
            [void]$acts.Add("log:Region switch $from -> $($obs.platform). Fix armed; will relaunch the game client once after it opens.")
        } else {
            [void]$acts.Add("log:Signed in ($($obs.platform)), same region as before - nothing to do.")
        }
        $st.subject = $obs.subject; $st.platform = $obs.platform
        $st.lastGame = ''
    }
    $st.signedIn = $true
    # League <-> TFT: a game that just appeared, when the other one was the last one used.
    $new = @($obs.games | Where-Object { $st.seen -notcontains $_ })
    $st.seen = @($obs.games)
    if ($new.Count -eq 1) {
        $g = $new[0]
        if ($obs.gameSwitch -and -not $st.pending -and $st.lastGame -and $st.lastGame -ne $g) {
            $st.pending = @{ since = $obs.now; kind = 'game'; target = $g; from = $st.lastGame; to = $g; gameSeenAt = $null }
            [void]$acts.Add("log:Switched $($st.lastGame) -> $g. Fix armed; will relaunch $g once.")
        }
        $st.lastGame = $g
    }
    $p = $st.pending
    if ($p) {
        if ($obs.inMatch -or ($obs.leaguePhase -in @('Lobby','Matchmaking','ReadyCheck','ChampSelect','InProgress'))) {
            [void]$acts.Add("log:Queue is working ($($obs.leaguePhase)$(if($obs.inMatch){' in match'})) - fix not needed.")
            $st.pending = $null; return ,$acts
        }
        $target = if ($p.target) { $p.target } elseif ($obs.games.Count) { $obs.games[0] } else { '' }
        # Switched games and then closed the new one again: nothing left to fix.
        if ($p.kind -eq 'game' -and $obs.games -notcontains $target) { $st.pending = $null; return ,$acts }
        if ($obs.games.Count -eq 0) {
            $p.gameSeenAt = $null
            if (($obs.now - $p.since) -gt $PendingExpireSec) { [void]$acts.Add('log:No game opened within 15 min of the switch - standing down.'); $st.pending = $null }
            return ,$acts
        }
        if ($null -eq $p.gameSeenAt) { $p.gameSeenAt = $obs.now; return ,$acts }
        $age = $obs.now - $p.gameSeenAt
        # Normally wait for the region to catch up; after 45 s relaunch anyway.
        if (-not $obs.inSync -and $age -lt $SyncGiveUpSec) { return ,$acts }
        if ($age -ge $SettleAfterGameStartSec) {
            if ($p.kind -eq 'game') { foreach ($other in @($obs.games | Where-Object { $_ -ne $target })) { [void]$acts.Add("close:$other") } }
            [void]$acts.Add("relaunch:$target")
            $st.lastGame = $target
            $st.pending = $null
        }
    }
    return ,$acts
}

# ---------------------------------------------------------------------------
if ($SelfTest) {
    $fail = 0; $script:switchOn = $true
    function Obs($t, $signed, $sub, $plat, $games = @(), $sync = $true, $match = $false, $phase = '', $rcPid = 100) {
        @{ rcPid = $rcPid; signedIn = $signed; subject = $sub; platform = $plat; inSync = $sync; games = @($games); inMatch = $match; leaguePhase = $phase; now = $t; gameSwitch = $script:switchOn }
    }
    function Run($name, $seq, $expect) {
        $st = New-WatchState; $all = @()
        foreach ($o in $seq) { foreach ($a in (Step-Watch $st $o)) { if ($a -notlike 'log:*') { $all += $a } } }
        $got = ($all -join ',')
        if ($got -eq $expect) { Write-Host "PASS  $name -> [$got]" -ForegroundColor Green }
        else { Write-Host "FAIL  $name -> got [$got] expected [$expect]" -ForegroundColor Red; $script:fail++ }
    }
    Run 'startup with TFT open does nothing' @((Obs 0 $true 'A' 'EUN1' @('tft')), (Obs 3 $true 'A' 'EUN1' @('tft')), (Obs 60 $true 'A' 'EUN1' @('tft'))) ''
    Run 'NA->EUNE, open League -> one relaunch' @((Obs 0 $true 'A' 'NA1'), (Obs 3 $false '' ''), (Obs 20 $true 'B' 'EUN1' @() $false), (Obs 25 $true 'B' 'EUN1'), (Obs 30 $true 'B' 'EUN1' @('league')), (Obs 33 $true 'B' 'EUN1' @('league')), (Obs 39 $true 'B' 'EUN1' @('league')), (Obs 45 $true 'B' 'EUN1' @('league')), (Obs 90 $true 'B' 'EUN1' @('league'))) 'relaunch:league'
    Run 'sign-out with stale TFT open closes it' @((Obs 0 $true 'A' 'NA1' @('tft')), (Obs 3 $false '' '' @('tft')), (Obs 6 $false '' '' @('tft'))) 'close:tft'
    Run 'single signed-out blip does NOT close' @((Obs 0 $true 'A' 'NA1' @('tft')), (Obs 3 $false '' '' @('tft')), (Obs 6 $true 'A' 'NA1' @('tft')), (Obs 9 $false '' '' @('tft')), (Obs 12 $true 'A' 'NA1' @('tft'))) ''
    Run 'unknown answers are ignored' @((Obs 0 $true 'A' 'NA1' @('tft')), (Obs 3 $null '' '' @('tft')), (Obs 6 $null '' '' @('tft')), (Obs 9 $null '' '' @('tft')), (Obs 12 $true 'A' 'NA1' @('tft'))) ''
    Run 'region never syncs -> relaunch after 45s' @((Obs 0 $true 'A' 'NA1'), (Obs 20 $true 'B' 'EUN1' @() $false), (Obs 30 $true 'B' 'EUN1' @('league') $false), (Obs 60 $true 'B' 'EUN1' @('league') $false), (Obs 76 $true 'B' 'EUN1' @('league') $false)) 'relaunch:league'
    Run 'long EUNE session, later sign out + NA + TFT' @((Obs 0 $true 'B' 'EUN1' @('tft')), (Obs 3600 $true 'B' 'EUN1' @('tft')), (Obs 3603 $false '' ''), (Obs 3606 $false '' ''), (Obs 3630 $true 'A' 'NA1' @() $false), (Obs 3633 $true 'A' 'NA1'), (Obs 3640 $true 'A' 'NA1' @('tft')), (Obs 3643 $true 'A' 'NA1' @('tft')), (Obs 3650 $true 'A' 'NA1' @('tft')), (Obs 3700 $true 'A' 'NA1' @('tft'))) 'relaunch:tft'
    Run 'never closes during a match' @((Obs 0 $true 'A' 'NA1' @('league')), (Obs 3 $false '' '' @('league') $true $true)) ''
    Run 'same-region account switch does nothing' @((Obs 0 $true 'A' 'NA1'), (Obs 3 $false '' ''), (Obs 20 $true 'C' 'NA1'), (Obs 30 $true 'C' 'NA1' @('league')), (Obs 60 $true 'C' 'NA1' @('league'))) ''
    Run 'waits for region sync before relaunch' @((Obs 0 $true 'A' 'NA1'), (Obs 20 $true 'B' 'EUN1' @('tft') $false), (Obs 25 $true 'B' 'EUN1' @('tft') $false), (Obs 40 $true 'B' 'EUN1' @('tft') $false), (Obs 50 $true 'B' 'EUN1' @('tft') $true)) 'relaunch:tft'
    Run 'stands down if already in lobby' @((Obs 0 $true 'A' 'NA1'), (Obs 20 $true 'B' 'EUN1'), (Obs 30 $true 'B' 'EUN1' @('league') $true $false 'Lobby'), (Obs 60 $true 'B' 'EUN1' @('league'))) ''
    Run 'Riot Client restart resets (no fix)' @((Obs 0 $true 'A' 'NA1'), (Obs 20 $true 'B' 'EUN1' @() $true $false '' 200), (Obs 30 $true 'B' 'EUN1' @('league') $true $false '' 200), (Obs 60 $true 'B' 'EUN1' @('league') $true $false '' 200)) ''
    Run 'armed switch expires after 15 min' @((Obs 0 $true 'A' 'NA1'), (Obs 20 $true 'B' 'EUN1'), (Obs 1000 $true 'B' 'EUN1'), (Obs 1010 $true 'B' 'EUN1' @('league')), (Obs 1030 $true 'B' 'EUN1' @('league'))) ''
    Run 'switch back EUNE->NA later also fixes' @((Obs 0 $true 'A' 'NA1'), (Obs 20 $true 'B' 'EUN1' @('league')), (Obs 30 $true 'B' 'EUN1' @('league')), (Obs 40 $false '' ''), (Obs 60 $true 'A' 'NA1'), (Obs 70 $true 'A' 'NA1' @('tft')), (Obs 80 $true 'A' 'NA1' @('tft'))) 'relaunch:league,relaunch:tft'
    function T($t, $games, $match = $false, $phase = '') { Obs $t $true 'A' 'NA1' $games $true $match $phase }
    Run 'League -> TFT -> one relaunch of TFT' @((T 0 @('league')), (T 30 @()), (T 40 @('tft')), (T 43 @('tft')), (T 52 @('tft')), (T 55 @()), (T 60 @('tft')), (T 90 @('tft'))) 'relaunch:tft'
    Run 'TFT -> League -> one relaunch of League' @((T 0 @('tft')), (T 30 @()), (T 40 @('league')), (T 43 @('league')), (T 52 @('league')), (T 90 @('league'))) 'relaunch:league'
    Run 'other game left open gets closed' @((T 0 @('league')), (T 40 @('league','tft')), (T 43 @('league','tft')), (T 52 @('league','tft')), (T 60 @('tft'))) 'close:league,relaunch:tft'
    Run 'same game reopened does nothing' @((T 0 @('tft')), (T 30 @()), (T 40 @('tft')), (T 60 @('tft'))) ''
    Run 'first game of the session does nothing' @((T 0 @()), (T 10 @('tft')), (T 30 @('tft'))) ''
    Run 'other game in a lobby is left alone' @((T 0 @('league')), (T 40 @('league','tft') $false 'Lobby'), (T 60 @('league','tft') $false 'Lobby')) ''
    Run 'no switch fix during a match' @((T 0 @('league')), (T 40 @('league','tft') $true), (T 60 @('league','tft') $true)) ''
    Run 'new game closed again before relaunch' @((T 0 @('league')), (T 40 @('tft')), (T 43 @()), (T 60 @())) ''
    $script:switchOn = $false
    Run 'switch fix turned off' @((T 0 @('league')), (T 30 @()), (T 40 @('tft')), (T 60 @('tft'))) ''
    if ($fail) { exit 1 } else { Write-Host 'All logic tests passed.' -ForegroundColor Green; exit 0 }
}

# ---------------------------------------------------------------------------
# Live mode
# ---------------------------------------------------------------------------
$mutex = New-Object System.Threading.Mutex($false, 'Local\RiotRegionWatcher')
if (-not $mutex.WaitOne(0)) { exit 0 }   # already running

$logDir = Join-Path $env:LOCALAPPDATA 'RiotRegionWatcher'
New-Item -ItemType Directory -Force $logDir | Out-Null
$script:RiotLog = Join-Path $logDir 'watcher.log'
if ((Test-Path $script:RiotLog) -and (Get-Item $script:RiotLog).Length -gt 1MB) { Move-Item $script:RiotLog "$script:RiotLog.old" -Force }
Say 'Watcher started.'

$script:paused = $false; $script:quit = $false; $script:fixNow = $false
$offFile = Join-Path $logDir 'game-switch.off'   # present = League/TFT switch fix turned off
$tray = $null
if (-not $NoTray) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $tray = New-Object System.Windows.Forms.NotifyIcon
    try { $tray.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon('C:\Riot Games\Riot Client\RiotClientServices.exe') } catch { $tray.Icon = [System.Drawing.SystemIcons]::Application }
    $tray.Text = 'Riot Region Watcher - watching'
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    [void]$menu.Items.Add('Fix now (no relaunch)', $null, { $script:fixNow = $true })
    $pauseItem = $menu.Items.Add('Pause', $null, { $script:paused = -not $script:paused })
    $switchItem = $menu.Items.Add('Fix League/TFT switches', $null, { if (Test-Path $offFile) { Remove-Item $offFile } else { New-Item -ItemType File $offFile | Out-Null } })
    $switchItem.Checked = -not (Test-Path $offFile)
    [void]$menu.Items.Add('Open log', $null, { Start-Process notepad.exe $script:RiotLog })
    [void]$menu.Items.Add('Exit', $null, { $script:quit = $true })
    $tray.ContextMenuStrip = $menu
    $tray.Visible = $true
}
function Notify($text) {
    Say $text
    if ($tray) { $tray.BalloonTipTitle = 'Riot Region Watcher'; $tray.BalloonTipText = $text; $tray.ShowBalloonTip(5000) }
}
function Wait-Ui([int]$ms) {
    $end = [DateTime]::UtcNow.AddMilliseconds($ms)
    while ([DateTime]::UtcNow -lt $end -and -not $script:quit -and -not $script:fixNow) {
        if ($tray) { [System.Windows.Forms.Application]::DoEvents() }
        Start-Sleep -Milliseconds 200
    }
}

function Invoke-Relaunch([string]$g) {
    if (Test-InMatch) { Say 'Match in progress - relaunch skipped.'; return }
    Notify "Switch detected - relaunching $($Products[$g].name) so you can queue..."
    Close-Game $g
    Start-Sleep 3
    if (Start-Game $g) { Notify "$($Products[$g].name) relaunched. You should be able to queue." } else { Notify "Couldn't relaunch $($Products[$g].name) - open it from the Riot Client." }
}

# State survives a watcher restart, as long as it is the same Riot Client process.
$stateFile = Join-Path $logDir 'state.json'
function Get-Now { [int][DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
function Save-State($s) {
    try { ($s | ConvertTo-Json -Depth 4 -Compress) | Set-Content -Path $stateFile -Encoding utf8 } catch { }
}
function Load-State {
    $s = New-WatchState
    try {
        if (-not (Test-Path $stateFile)) { return $s }
        $j = Get-Content $stateFile -Raw | ConvertFrom-Json
        $rc = Get-Process -Name 'RiotClientServices' -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $rc -or [int]$j.rcPid -ne $rc.Id) { return $s }
        $s.rcPid = [int]$j.rcPid; $s.signedIn = [bool]$j.signedIn; $s.subject = [string]$j.subject; $s.platform = [string]$j.platform
        $s.lastGame = [string]$j.lastGame; $s.seen = @($j.seen | Where-Object { $_ })
        if ($j.pending) { $s.pending = @{ since = [int]$j.pending.since; kind = [string]$j.pending.kind; target = [string]$j.pending.target; from = [string]$j.pending.from; to = [string]$j.pending.to; gameSeenAt = $null } }
        Say "Restored state: account region '$($s.platform)'$(if ($s.pending) {", fix armed $($s.pending.from) -> $($s.pending.to)"})."
    } catch { }
    return $s
}

$st = Load-State
$lastSaved = ''
try {
    while (-not $script:quit) {
        if ($tray) { $switchItem.Checked = -not (Test-Path $offFile); $pauseItem.Text = $(if ($script:paused) { 'Resume' } else { 'Pause' }); $tray.Text = "Riot Region Watcher - $(if ($script:paused) {'paused'} else {'watching'})" }
        $rc = Get-Process -Name 'RiotClientServices' -ErrorAction SilentlyContinue | Select-Object -First 1
        $api = Get-RiotApi
        if (-not $rc -or -not $api) { $st = New-WatchState; Wait-Ui $IdlePollMs; continue }
        try {
            if ($script:fixNow) {
                $script:fixNow = $false
                if (Test-InMatch) { Notify 'Match in progress - fix skipped.' } else { Notify (Repair-Session) }
                continue
            }
            $acct = Get-Account
            $games = Get-RunningGames
            $obs = @{ rcPid = $rc.Id; signedIn = $acct.signedIn; subject = $acct.subject; platform = $acct.platform
                      inSync = $false; games = $games; inMatch = $false; leaguePhase = ''; now = (Get-Now); gameSwitch = -not (Test-Path $offFile) }
            # Only pay for the extra calls when they can matter.
            if ($st.pending -or $games.Count -gt 0) {
                $obs.inMatch = Test-InMatch
                if ($games -contains 'league') { $obs.leaguePhase = Get-LeaguePhase }
            }
            if ($st.pending -and $acct.signedIn) { $obs.inSync = Test-RegionSynced $acct.platform }
            $acts = Step-Watch $st $obs
            foreach ($a in $acts) {
                $kind, $arg = $a -split ':', 2
                switch ($kind) {
                    'log'      { Say $arg }
                    'close'    { if (-not $script:paused) { Say "Closing $($Products[$arg].name), left open from before the switch."; Close-Game $arg } }
                    'relaunch' { if (-not $script:paused) { Invoke-Relaunch $arg } else { Say 'Paused - relaunch skipped.' } }
                }
            }
            $snap = "$($st.rcPid)|$($st.signedIn)|$($st.subject)|$($st.platform)|$([bool]$st.pending)|$($st.lastGame)|$($st.seen -join ',')"
            if ($snap -ne $lastSaved) { Save-State $st; $lastSaved = $snap }
        } catch { Say "Error: $($_.Exception.Message)" }
        Wait-Ui $ActivePollMs
    }
} finally {
    Say 'Watcher stopped.'
    if ($tray) { $tray.Visible = $false; $tray.Dispose() }
    $mutex.ReleaseMutex()
}
