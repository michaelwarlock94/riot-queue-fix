# Riot queue fix

Fixes "I can't queue" on Windows without restarting the whole Riot Client:

1. **After switching to an account on another region** (for example NA to EUNE).
2. **After switching between League of Legends and Teamfight Tactics.**

A small background script watches the Riot Client on your own PC. When it sees one of those switches, it waits for
the new game client to open and relaunches it once. After a game switch it also closes the other game if it is still open.

## Run

    powershell -ExecutionPolicy Bypass -WindowStyle Hidden -File RiotRegionWatcher.ps1

A tray icon appears. Right-click it for **Fix now**, **Fix League/TFT switches** (on by default), **Pause**, **Open log** and **Exit**.
To start it with Windows, make a scheduled task or a Startup shortcut with the command above.

Manual version: `RiotRegionFix.ps1` (`-Mode Status` only reports). Logic tests: `RiotRegionWatcher.ps1 -SelfTest`.

## Good to know

- It does nothing during a match, or while League is in a lobby or queue.
- TFT does not report its lobby, so a switch to TFT always gets the one relaunch.
- Every League/TFT switch gets a relaunch, whether or not the queue would have failed. Untick the menu item if you don't want that.
- The logic is tested. The League/TFT part has not yet been confirmed against a real stuck queue.
- Assumes League is installed in `C:\Riot Games\League of Legends`.
- Uses the Riot Client's local, undocumented API on 127.0.0.1. Nothing is sent anywhere else. A Riot update could break it.
- Not made or endorsed by Riot Games. Use at your own risk.

Built with Claude Code.
