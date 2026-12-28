# RiotCore.ps1 - shared helpers for the Riot region fix tools (dot-source this).
# Talks only to the Riot Client / League client local APIs on 127.0.0.1.

$script:Products = @{
    league = @{ id = 'league_of_legends'; procs = @('LeagueClient','LeagueClientUx','LeagueClientUxRender'); name = 'League of Legends' }
    tft    = @{ id = 'teamfighttactics';  procs = @('TFTClient','TFTClient-Win64-Shipping');              name = 'Teamfight Tactics' }
}
$script:PlatformToRegion = @{ NA1='NA'; EUN1='EUNE'; EUW1='EUW'; BR1='BR'; LA1='LA1'; LA2='LA2'; OC1='OC1'; TR1='TR'; RU='RU'; JP1='JP'; KR='KR'; ME1='ME1'; SG2='SG2'; PH2='PH2'; TW2='TW2'; VN2='VN2'; TH2='TH2' }
if (-not (Get-Variable -Name RiotLog -Scope Script -ErrorAction SilentlyContinue)) { $script:RiotLog = $null }

function Say($msg, $color = 'Gray') {
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    if ($script:RiotLog) { Add-Content -Path $script:RiotLog -Value $line -Encoding utf8 }
    else { Write-Host $line -ForegroundColor $color }
}

function Read-Lockfile([string]$path) {
    if (-not (Test-Path $path)) { return $null }
    # The Riot Client keeps its lockfile open, so read it with full sharing.
    try {
        $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        try { $text = (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
    } catch { return $null }
    $p = $text.Trim().Split(':')
    if ($p.Count -lt 5 -or -not $p[2] -or -not $p[3]) { return $null }
    $port = 0; if (-not [int]::TryParse($p[2], [ref]$port) -or $port -le 0) { return $null }
    return @{ base = "https://127.0.0.1:$port"; auth = "riot:$($p[3])" }
}
function Get-RiotApi { Read-Lockfile (Join-Path $env:LOCALAPPDATA 'Riot Games\Riot Client\Config\lockfile') }
function Get-LcuApi  { Read-Lockfile 'C:\Riot Games\League of Legends\lockfile' }

# curl.exe is used because Windows PowerShell 5.1 can't do TLS to these local ports.
function Invoke-Local($api, [string]$Method, [string]$Path, [int]$MaxSec = 8) {
    if (-not $api -or -not $api.base -or -not $api.auth) { return @{ code = 0; body = $null } }
    # --connect-timeout/-m: never hang; stdin from NUL: curl can never sit waiting for input.
    $out = cmd.exe /d /c "curl.exe -sk --connect-timeout 3 -m $MaxSec -X $Method -u `"$($api.auth)`" -w `"\n%{http_code}`" `"$($api.base)$Path`" < NUL 2>NUL"
    $lines = @($out -split "`n")
    $code = 0; [void][int]::TryParse([string]$lines[-1], [ref]$code)
    $text = if ($lines.Count -gt 1) { ($lines[0..($lines.Count - 2)] -join "`n") } else { '' }
    $body = $null
    if ($text.Trim()) { try { $body = $text | ConvertFrom-Json } catch { $body = $text } }
    return @{ code = $code; body = $body }
}
function Invoke-Rc([string]$Method, [string]$Path, [int]$MaxSec = 8) { Invoke-Local (Get-RiotApi) $Method $Path $MaxSec }

# signedIn: $true, $false (Riot Client answered "no authorization"), or $null (no/odd answer - unknown).
function Get-Account {
    $r = Invoke-Rc GET '/rso-auth/v1/authorization'
    if ($r.code -eq 200 -and $r.body -and $r.body.subject) { return @{ signedIn = $true; subject = [string]$r.body.subject; platform = [string]$r.body.currentPlatformId } }
    if ($r.code -ge 400 -and $r.code -lt 500) { return @{ signedIn = $false; subject = ''; platform = '' } }
    return @{ signedIn = $null; subject = ''; platform = '' }
}
function Test-SignedIn { (Get-Account).signedIn -eq $true }

# Is the Riot Client's region-locale caught up with the signed-in account's platform?
function Test-RegionSynced([string]$platform) {
    $rl = (Invoke-Rc GET '/riotclient/region-locale').body
    if (-not $rl -or -not $rl.region) { return $false }
    if ($platform -and $script:PlatformToRegion.ContainsKey($platform)) { return ($script:PlatformToRegion[$platform] -eq [string]$rl.region) }
    return (Get-RegionState).inSync
}

function Get-RegionState {
    $el = (Invoke-Rc GET '/riot-client-lifecycle/v1/league-region-election').body
    $rl = (Invoke-Rc GET '/riotclient/region-locale').body
    $platform = if ($el -and $el.selectedRegions) { [string]@($el.selectedRegions)[0] } else { '' }
    $expected = if ($platform -and $script:PlatformToRegion.ContainsKey($platform)) { $script:PlatformToRegion[$platform] } else { '' }
    $client = if ($rl -and $rl.region) { [string]$rl.region } else { '' }
    return @{ platform = $platform; expected = $expected; client = $client; inSync = [bool]($expected -and $expected -eq $client) }
}

function Get-GameSessions {
    $s = (Invoke-Rc GET '/product-session/v1/external-sessions').body
    $list = @()
    if ($s -and $s -isnot [string]) { foreach ($prop in $s.PSObject.Properties) { $v = $prop.Value; if ($v.productId -ne 'riot_client') { $list += $v } } }
    return $list
}

function Get-RunningGames {
    $running = @()
    foreach ($k in @('league','tft')) { if (Get-Process -Name $script:Products[$k].procs -ErrorAction SilentlyContinue) { $running += $k } }
    return ,$running
}

function Test-InMatch {
    if (Get-Process -Name 'League of Legends' -ErrorAction SilentlyContinue) { return $true }
    return [bool](Get-GameSessions | Where-Object { $_.phase -eq 'Gameplay' })
}

# League gameflow phase (None/Lobby/Matchmaking/ReadyCheck/ChampSelect/InProgress...), '' if unknown.
function Get-LeaguePhase {
    if (-not (Get-Process -Name 'LeagueClientUx' -ErrorAction SilentlyContinue)) { return '' }
    $r = Invoke-Local (Get-LcuApi) GET '/lol-gameflow/v1/gameflow-phase'
    if ($r.code -eq 200 -and $r.body) { return [string]$r.body }
    return ''
}

function Close-Game([string]$key) {
    $p = $script:Products[$key]
    if (-not (Get-Process -Name $p.procs -ErrorAction SilentlyContinue)) { return }
    Say "Closing $($p.name) (Riot Client stays open)..."
    [void](Invoke-Rc DELETE "/product-launcher/v1/products/$($p.id)/patchlines/live")
    for ($i = 0; $i -lt 20; $i++) {
        if (-not (Get-Process -Name $p.procs -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 750
    }
    $left = Get-Process -Name $p.procs -ErrorAction SilentlyContinue
    if ($left) { Say 'It did not close politely - ending its processes.' 'Yellow'; $left | Stop-Process -Force; Start-Sleep 2 }
    Say "$($p.name) closed." 'Green'
}

function Start-Game([string]$key) {
    $p = $script:Products[$key]
    Say "Launching $($p.name)..."
    # The Riot Client answers only once the game has started (25 s seen), so wait longer than usual.
    $r = Invoke-Rc POST "/product-launcher/v1/products/$($p.id)/patchlines/live" 60
    if ($r.code -ge 400) { Say "Launch request failed (HTTP $($r.code))." 'Red'; return $false }
    # No answer (0) doesn't mean no launch: look for the game before calling it a failure.
    if ($r.code -eq 0) { Say 'No answer to the launch request yet - watching for the game.' 'Yellow' }
    for ($i = 0; $i -lt 60; $i++) {
        if (Get-Process -Name $p.procs -ErrorAction SilentlyContinue) { Say "$($p.name) is starting." 'Green'; return $true }
        Start-Sleep 1
    }
    Say "$($p.name) didn't appear within 60s." 'Yellow'
    return $false
}

# Fix without relaunching any game: resync Riot Client region to the account, and for
# League reload only its UI (LeagueClient backend keeps running). Returns a summary string.
function Repair-Session {
    $done = @()
    $a = Get-Account
    if ($a.signedIn -ne $true) { return 'Not signed in - nothing to fix.' }
    if (-not (Test-RegionSynced $a.platform)) {
        $want = $script:PlatformToRegion[$a.platform]
        $rl = (Invoke-Rc GET '/riotclient/region-locale').body
        $loc = if ($rl -and $rl.locale) { [string]$rl.locale } else { 'en_US' }
        if ($want) {
            Say "Riot Client region out of sync with account $($a.platform) - setting region $want."
            [void](Invoke-Rc POST "/riotclient/set_region_locale?region=$want&locale=$loc")
            for ($i = 0; $i -lt 10 -and -not (Test-RegionSynced $a.platform); $i++) { Start-Sleep 1 }
            $done += $(if (Test-RegionSynced $a.platform) { "region resynced to $want" } else { "region resync to $want did not take" })
        } else { $done += "unknown account region '$($a.platform)' - skipped resync" }
    } else { $done += 'region already in sync' }
    if (Get-Process -Name 'LeagueClientUx' -ErrorAction SilentlyContinue) {
        $ph = Get-LeaguePhase
        if ($ph -in @('ChampSelect','InProgress','GameStart','Reconnect')) { $done += "League UI left alone ($ph)" }
        else {
            $r = Invoke-Local (Get-LcuApi) POST '/riotclient/kill-and-restart-ux'
            $done += $(if ($r.code -ge 200 -and $r.code -lt 300) { 'League UI reloaded' } else { "League UI reload failed (HTTP $($r.code))" })
        }
    }
    $msg = 'Fix applied: ' + ($done -join '; ') + '.'
    Say $msg
    return $msg
}

function Wait-RegionSync([int]$tries = 40) {
    for ($i = 0; $i -lt $tries; $i++) {
        $r = Get-RegionState
        if ($r.inSync) { Say "Account region $($r.platform) matches Riot Client region $($r.client)." 'Green'; return $r }
        if ($i -eq 0) { Say "Waiting for Riot Client to finish switching region (account $($r.platform), client $($r.client))..." }
        Start-Sleep -Milliseconds 1500
    }
    $r = Get-RegionState
    Say "Region still not in sync (account $($r.platform), client $($r.client))." 'Yellow'
    return $r
}
