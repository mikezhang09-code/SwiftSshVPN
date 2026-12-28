# Sprint 21: Mac test rounds in one command — Mac steps

## What changed

Only the test scripts; the app is unchanged.

- **Settings file.** `~/.config/swiftsshvpn/autotest.conf`, one `NAME=value` per line (see
  `Scripts/autotest.conf.example`). It is read as text and never run, only the listed names
  are taken, and a variable set on the command line wins for that run. The Wi-Fi names live
  only there, never in the repository.
- **Network switches without help.** With `SWITCH_SSID` set, the `switch` and `netfail` tests
  join that network by themselves (this already worked). New: with `START_SSID` set, they join
  it first and go back to it afterwards, so later tests run on the usual network again.
- **`sleep` test.** The Mac sets itself to wake `SLEEP_SECONDS` (60) later and goes to sleep;
  the VPN must be back on VPS 1 within 60 s of the wake, with no traffic outside it. Needs
  the lid open, sudo (asked once at the start), and no `caffeinate -s` around the run. Part of
  the default set. It cannot run on the GitHub runner, whose virtual Mac does not sleep.
- **`Scripts/mac-round.sh`.** One command for a round: update to `ROUND_BRANCH` (main), stop
  if tracked files have uncommitted changes, rebuild and reopen the app only when the commit
  changed, run the tests under `caffeinate -di`, and upload the results (`UPLOAD_TO`, default
  a1-ubuntu; `UPLOAD_TO=none` keeps them on the Mac). Without named tests it runs
  `lossy failover vpsswitch sleep small`, plus `switch` when `SWITCH_SSID` is set: nothing
  that needs a hand once started.

## Round 28 (about 25 minutes, mostly unattended)

1. **Mac:** create the settings file once:

       mkdir -p ~/.config/swiftsshvpn
       cp Scripts/autotest.conf.example ~/.config/swiftsshvpn/autotest.conf
       open -e ~/.config/swiftsshvpn/autotest.conf

   Uncomment and fill in `START_SSID` (your usual Wi-Fi) and `SWITCH_SSID` (the other
   network, saved on the Mac; turn the hotspot on if it is one). Save.
2. **Mac:** plugged in, lid open, app open with **Allow command-line control** on.
3. **Mac:** in the project folder:

       git fetch && git switch sprint21/mac-automation && git pull
       ROUND_BRANCH=sprint21/mac-automation Scripts/mac-round.sh

   Enter the Mac password when sudo asks, near the start. The Mac goes to sleep for a minute
   during the run and wakes by itself; leave it.
4. The results arrive here by themselves (`test_results/run-<date>-<time>`). Say it is done.
