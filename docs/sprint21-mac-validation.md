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
   network, saved on the Mac; turn the hotspot on if it is one), and their passwords in
   `START_WIFI_PASSWORD` and `SWITCH_WIFI_PASSWORD`: round 28 showed macOS will not join a
   saved network from a script without it, even as root. Save, then
   `chmod 600 ~/.config/swiftsshvpn/autotest.conf`.
2. **Mac:** plugged in, lid open, app open with **Allow command-line control** on.
3. **Mac:** in the project folder:

       git fetch && git switch sprint21/mac-automation && git pull
       ROUND_BRANCH=sprint21/mac-automation Scripts/mac-round.sh

   Enter the Mac password when sudo asks, near the start. The Mac goes to sleep for a minute
   during the run and wakes by itself; leave it.
4. The results arrive here by themselves (`test_results/run-<date>-<time>`). Say it is done.

## Round 28 results (2026-12-28, build `0453d8d`, home Wi-Fi, both bands of one router)

- `lossy`, `failover` (58 s), `vpsswitch` (3 to 4 s, no leak), `small` (11 s up) passed.
- `sleep` passed on its first run: 60 s asleep, back on a1-ubuntu 3 s after the wake, SSH
  connections kept, no leak.
- `switch` passed with a WARN: a 28 s stall made of two Wi-Fi changes 15 s apart (the user's,
  then one macOS made itself), each handled in 11 to 12 s. A rerun (28b) stalled at most 9 s.
- Script faults found, fixed in `6b1fcd0` and the commit after it:
  - `networksetup -setairportnetwork` would not join either saved network by name, as the
    user or as root ("Failed to join network"); each failed try dropped Wi-Fi for a moment.
    macOS also hid the current network's name. Passwords can now be set in the settings file.
  - The results upload started 2 to 7 s after such a drop and stopped at once with "Can't
    assign requested address". The script now waits for VPS 1 to answer directly after any
    Wi-Fi change, and tries the upload three times. The real error is now printed.
- App note: a transfer whose first connection fails right after a network change stops at
  once rather than retrying; mid-transfer losses are retried. Not changed in this sprint.

## Round 28d (2026-12-28, same build, scripts at `9b1575e`, Wi-Fi passwords set)

`switch` ran with no help: it joined the start network (5G band) by itself, switched to the
other band 12 s into the upload, and came back at the end. The upload stalled at most 8 s,
reconnected once, finished 65 s after the switch with matching checksums, and nothing left
outside the VPN. The results then uploaded by themselves. Rounds 28c (no passwords yet, the
switch made after the upload ended) and 28d are in `test_results/`.
