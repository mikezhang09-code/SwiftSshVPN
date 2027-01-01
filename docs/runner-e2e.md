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
| files | 20 MB to ci-a1 and back over SFTP, identical; large enough to go over several connections (Sprint 20) | always |
| jump | ci-jump: Full VPN with the system kill switch to a1's own sshd (127.0.0.1:22), through a1 as the jump host. Traffic leaves from a1; a1 is routed outside the tunnel; the jump host's ssh runs with the app's host-key check, batch mode and key; killed workers come back through pf with nothing outside the VPN; 2 MB over SFTP through the jump host and back (Sprint 23) | always |
| profiles | `swiftsshvpnctl export` of ci-e2 holds it and its host keys, no key material; importing it again skips it; `--existing keep-both` adds "ci-e2 (2)" (Sprint 23) | always |
| off | disconnect: runner's own address again, no utun default route left | always |
| bigfile | 512 MB to ci-a1 and back, with one SFTP connection killed at 30% each way: several connections used, the copy reconnects and resumes (at most 64 MB sent again), identical (Sprint 20) | full |
| lossy | 10% loss + 100 ms on the line to a1 for 3 min: stays on a1, no full reconnect | full |
| failover | the runner drops all traffic to a1:22: on ci-e2 within 75 s, nothing outside the VPN, then back to ci-a1 | full |
| speed | one download vs four at once through the tunnel, and a 100 MB SFTP download and upload, plain and with 150 ms added (information only) | full |

Pull requests and `main` run the quick set (always). The full set runs weekly, Sundays at 03:00 (UTC+8),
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
| ci-jump | a1-ubuntu's own sshd at 127.0.0.1:22, through a1-ubuntu as the jump host; system kill switch on | yes |

The jump test needs no change on a1: its sshd already allows the CI user's forwarding
(`AllowTcpForwarding yes`, `PermitOpen any`). The target's host keys are a1's own, added under
`127.0.0.1` to the app's known_hosts only (`Scripts/ci/setup.sh`).

## The CI user on the VPSes

Both VPSes have a user `sshvpn-ci` (created 2026-12-27) with a locked password and one key in
`~sshvpn-ci/.ssh/authorized_keys`:

    restrict,port-forwarding,command="/usr/lib/openssh/sftp-server" ssh-ed25519 ... sshvpn-ci

It can forward ports (the VPN) and use SFTP; it cannot run commands, get a terminal or use sudo.
Runs keep four files in its home on a1, replaced each time: `e2e-files.bin` (20 MB),
`e2e-big.bin` (512 MB, the bigfile test), `100MB.bin` (the speed test's upload) and
`e2e-jump.bin` (2 MB, the jump test). Until 2026-12-27 the files test used a new name each run;
the nine files that left were deleted.
Anyone with the key could use the VPSes as a proxy and reach services that listen only on their
loopback (on a1 that includes the speed-test file server). To revoke it at once, empty that file on both VPSes; to replace it, make a new key, put
it in both files and run `gh secret set CI_SSH_KEY`.

## What stays on the Mac

Changing Wi-Fi network (`switch`, `netfail`), sleep and wake, and anything about the Mac's own
network (speed, China Mobile paths) can only be tested there with `Scripts/autotest.sh`.

## First results (2026-12-27, PR #29)

All checks passed on a macos-15 runner (Azure US, about 106 to 126 ms to a1-ubuntu):

- connect in 4 to 5 s; a change of VPS by hand in 3 s with the tunnel kept and nothing outside the VPN;
  the SSH-only profile refused; 20 MB over SFTP up and back, identical.
- lossy (round trip 126 -> 225 ms, 10% loss, 3 min): stayed on a1, no full reconnect, the download
  finished, github.com loaded 24 of 24 times.
- failover: on ci-e2 61 to 63 s after the block (Mac, round 23: 61 s), nothing outside the VPN.
- speed, through the tunnel to a1:

| Round trip | One download | Four at once | SFTP download |
|---|---|---|---|
| 125 ms | 12.4–14.1 MB/s | 55 MB/s | 10.0 MB/s |
| 276 ms (150 ms added) | 3.4–6.5 MB/s | 13.3–20.7 MB/s | — |

  One download stops near OpenSSH's 2 MB window divided by the round trip (16 MB/s at 125 ms,
  7 MB/s at 276 ms) while four at once go 3 to 4 times faster, so on a fast link the window is
  the limit. Whether the Mac's own network is that fast is what `Scripts/autotest.sh speed` on
  the Mac answers.

The first full run passed lossy and speed without the loss or delay ever applying: the runner's
pf main ruleset has no `dummynet-anchor`. `e2e.sh` now loads one and checks every fault takes
effect (round trip before and after) before it counts the test.

## The Mac's own network (round 26, 2026-12-27, local Wi-Fi)

`Scripts/autotest.sh speed` on the Mac, round trip to a1 about 230 ms:

| One download | Four at once | SFTP download |
|---|---|---|
| 6.5–7.2 MB/s | 11.6 MB/s | 4.8 MB/s |

One download sits at the 2 MB window's limit (about 7–8.7 MB/s at this round trip), and the line
carries about 60% more. A larger window (a native SSH engine, as in GoSshVPN 0.17–0.19) could take
one download from about 7 to about 11 MB/s on this Wi-Fi, and SFTP downloads from about 5 MB/s
towards the same. Browsing, uploads and many parallel downloads would not change. On the earlier
network (the same evening) one download was 3.6–4.2 MB/s, below the window's limit.

## Sprint 20 on the runner (2026-12-27): 100 MB through the Files code

End-to-end time of `swiftsshvpnctl download`/`upload`, logins included; one stream through the
tunnel for comparison. Two full runs (52126071358, then 52129612432 with the extra connections
logging in earlier):

| Round trip | One stream | SFTP download | SFTP upload |
|---|---|---|---|
| 157 ms | 10.8–12.2 MB/s | 11.8 → 12.6 MB/s | 8.8 → 10.2 MB/s |
| 308 ms | 3.1–3.5 MB/s | 6.7 → 6.5 MB/s | 4.8 → 5.4 MB/s |

At 308 ms the copy itself, once four connections were in, took about 6 s for a download (about
17 MB/s); the rest is logins, about ten round trips each. A download learns its sizes only after
the first login, so its extra connections still start about one login late (8 s at 308 ms); an
upload's now join after 4 s instead of 10 s. Larger files gain more, as the logins are paid once.
