# End-to-end tests on a GitHub macOS runner

`.github/workflows/vpn-e2e.yml` runs the real app on a GitHub-hosted macOS runner, against two
VPSes, on every pull request, on `main` and by hand (Actions > VPN end-to-end > Run workflow).

## How it works

- `./build-app.sh` builds the app as on the Mac.
- `Scripts/ci/setup.sh` installs the CI key (repository secret `CI_SSH_KEY`), the VPSes' host keys
  (`Scripts/ci/known_hosts`), three profiles and the preferences, then installs the privileged
  helper with `sudo`, authorized for this build's cdhash, so the app never shows a dialog.
- `Scripts/ci/e2e-basic.sh` drives the app with `swiftsshvpnctl`, writes PASS/FAIL lines and keeps
  the app log, helper log, routes and a support bundle. Results are kept for 7 days.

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
loopback. To revoke it at once, empty that file on both VPSes; to replace it, make a new key, put
it in both files and run `gh secret set CI_SSH_KEY`.

## What stays on the Mac

Changing Wi-Fi network (`switch`, `netfail`), sleep and wake, and anything about the Mac's own
network (speed, China Mobile paths) can only be tested there with `Scripts/autotest.sh`.
