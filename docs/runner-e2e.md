# End-to-end tests on a GitHub macOS runner

`.github/workflows/vpn-e2e.yml` runs the real app on a GitHub-hosted macOS runner, against two
VPSes, on every pull request, on `main` and by hand (Actions > VPN end-to-end > Run workflow).

## How it works

- `./build-app.sh` builds the app as on the Mac.
- `Scripts/ci/setup.sh` installs the CI key (repository secret `CI_SSH_KEY`), the VPSes' host keys
  (`Scripts/ci/known_hosts`), three profiles and the preferences, then installs the privileged
  helper with `sudo`, authorized for this build's cdhash, so the app never shows a dialog.
- `Scripts/ci/e2e.sh [test...]` drives the app with `swiftsshvpnctl`, records where traffic
  leaves every second (`egress.csv`) and the app's whole log, writes PASS/FAIL lines and keeps a
  support bundle. Results are kept for 7 days (Actions > the run > Artifacts).

| Test | What it checks | When |
|---|---|---|
| connect | Full VPN to ci-a1; traffic leaves from a1 on a utun interface; github.com loads | always |
| switch | change to ci-e2 by hand: tunnel kept, nothing outside the VPN | always |
| sshonly | the SSH-only profile is refused and the VPN stays put | always |
| files | 20 MB to ci-a1 and back over SFTP, identical | always |
| off | disconnect: runner's own address again, no utun default route left | always |
| lossy | 10% loss + 100 ms on the line to a1 for 3 min: stays on a1, no full reconnect | full |
| failover | the runner drops all traffic to a1:22: on ci-e2 within 75 s, nothing outside the VPN, then back to ci-a1 | full |
| speed | one download vs four at once through the tunnel, plain and with 150 ms added; one SFTP download (information only) | full |

Pull requests and `main` run the quick set (always). The full set runs nightly at 03:00 (UTC+8),
when a pull request has the label `e2e-full`, or by hand (Actions > VPN end-to-end > Run workflow,
where the tests can be chosen). Faults are made on the runner with pf and dummynet, never on the
VPSes. The speed test downloads a 100 MB file from `sshvpn-ci-speed.service` on a1-ubuntu, a
read-only Python file server on a1's loopback (127.0.0.1:8099, `/srv/sshvpn-ci-speed`), so only
the tunnel reaches it. A full run moves about 2.2 GB out of a1.

| Profile | VPS | Use as VPN |
|---|---|---|
| ci-a1 | a1-ubuntu, 168.138.193.187 | yes |
| ci-e2 | e2-ubuntu, 138.2.31.190 | yes |
| ci-sshonly | a1-ubuntu | no (SSH and files only) |

## The CI user on the VPSes

Both VPSes have a user `sshvpn-ci` (created 2026-12-27) with a locked password and one key in
`~sshvpn-ci/.ssh/authorized_keys`:

    restrict,port-forwarding,command="/usr/lib/openssh/sftp-server" ssh-ed25519 ... sshvpn-ci

It can forward ports (the VPN) and use SFTP; it cannot run commands, get a terminal or use sudo.
Anyone with the key could use the VPSes as a proxy and reach services that listen only on their
loopback (on a1 that includes the speed-test file server). To revoke it at once, empty that file on both VPSes; to replace it, make a new key, put
it in both files and run `gh secret set CI_SSH_KEY`.

## What stays on the Mac

Changing Wi-Fi network (`switch`, `netfail`), sleep and wake, and anything about the Mac's own
network (speed, China Mobile paths) can only be tested there with `Scripts/autotest.sh`.
