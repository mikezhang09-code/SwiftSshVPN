# Jump hosts: what GoSshVPN changed, and what SwiftSshVPN needs

Source: GoSshVPN `0.23.0-jump-host` (commit `b82baf0`, released as v0.23.0, 2027-01-01).
The SwiftSshVPN findings come from reading the code at `8074076` (Sprint 22). Nothing in this
file was tested on a Mac. Each gap below says what to verify before changing it.

Host names, users and addresses below are placeholders.

**Status (Sprint 23, PR #33):** P1 and P2 are done; P4 and P6 in part (see below). P3 and P5
are not started. Review notes added after checking the code at `8074076`:

- **Missed in section 2:** when the OpenSSH pool failed for a jump profile, or a password
  profile had no saved password, the app fell back to the built-in client, which has no jump
  support and connected to the VPS directly. Sprint 23 removes that fallback for jump profiles.
- **Missed in P2:** the `-J` hop inherits the app's password helper, so a jump host asking for a
  password was answered with the VPS's password. The helper now refuses any prompt that names a
  jump host, and the structured hop is started without it unless it uses the VPS's own key.
- **P4:** SwiftSshVPN has no per-profile connection test, so P4 applies to the diagnostics only
  (not changed in Sprint 23).
- **Runner test:** a1's sshd already allows the CI user's forwarding (`PermitOpen any`), so the
  "VPS through itself" test needed no server change.
- **P6 done:** jump host fields with "Copy from" a saved profile, the free-text `-J` under
  "Advanced", "via host" in the profile list, the jump host in the support bundle. Export and
  import of profiles, including both hosts' known_hosts lines (without key files or secrets;
  GoSshVPN's encrypted export with keys is not copied).

---

## 1. What GoSshVPN now does

A VPS profile can reach its server through one other SSH host, like OpenSSH's `ProxyJump`.
Typical cases: a VPS on a private or tailnet address, or a host behind a bastion.

The whole feature is on the client:

- The jump host only opens a TCP (`direct-tcpip`) channel to the VPS.
- Login and the host-key check stay end to end between the client and the VPS.
- Nothing is installed or run on either server. The jump host only needs
  `AllowTcpForwarding` to permit the channel.

### 1.1 Data model

- Four optional fields per profile: `jump_host`, `jump_port`, `jump_user`, `jump_key_file`.
  - They are `omitempty`, so a profile without a jump host is saved byte for byte as before.
- Defaults are filled in where a connection is made, never stored:
  - port 22;
  - user = the VPS's user;
  - key = the VPS's key.
  - So with one key on both machines, only the jump host needs setting.
- The same fields exist on the run config (`config.SSHConfig`), so a stored base config round-trips.
- Helpers:
  - `Jump()` returns the jump endpoint with defaults filled in, or none.
  - `FirstHop()` returns the host and port this machine actually connects to: the jump host if
    there is one, otherwise the VPS.
- Validation (`ValidateJump`), run on save and on load. It refuses:
  - a port outside 1–65535;
  - a jump host or jump user that starts with `-` (argument injection) or contains a space, tab,
    CR, LF or `@`;
  - a jump host equal to the VPS itself (same host, case-insensitive, same port).
- One hop only; chains are not supported.

### 1.2 One builder for every SSH path

A new package, `internal/sshjump`, is the only place that turns a profile's jump settings into
what an SSH engine needs. Everything that opens SSH goes through it:

- the tunnel pool (both engines);
- the connection test (`vps test`);
- the interactive shell (`sshvpn ssh` and the TUI terminal);
- SFTP (CLI, web GUI and TUI Files).

So both hops always get the same policy, and a new SSH path cannot forget the jump host.

### 1.3 OpenSSH: a locked-down `ProxyCommand`, not `-J`

For OpenSSH, `sshjump` adds `-o ProxyCommand=<cmd>` to the outer ssh, where `<cmd>` is:

```
/usr/bin/ssh -F /dev/null -T -a -x
  -o BatchMode=yes
  -o StrictHostKeyChecking=<the profile's policy>
  -o IdentitiesOnly=yes
  -o ControlPath=none
  -o PermitLocalCommand=no
  -o ConnectTimeout=15
  -o ServerAliveInterval=<profile> -o ServerAliveCountMax=<profile>
  -i <jump key> -p <jump port> -l <jump user>
  -W [%h]:%p -- <jump host>
```

**Why not `-J`:** OpenSSH starts a `-J` hop as a separate ssh process that gets **none** of the
outer command line's `-o` options or `-i`. So that hop:

- uses whatever `~/.ssh/config` and the defaults say for the jump host, including the default
  known_hosts files and host-key policy;
- may try any key or agent;
- is not in batch mode, so without a terminal it fails at a prompt instead of giving a clear error.

An explicit `ProxyCommand` gives the hop the same hardening as the outer connection.

Details that matter:

- **The ssh path** comes from a PATH lookup and is written out in full, so the command does not
  depend on the shell's PATH.
- **`-W [%h]:%p`:** OpenSSH fills in the target itself. The brackets keep an IPv6 literal intact.
- **Quoting:** OpenSSH runs a `ProxyCommand` with `/bin/sh -c`, so each argument is single-quoted
  (`'` becomes `'\''`). `%` is doubled everywhere except in the `-W` argument, because OpenSSH
  expands `%` tokens in a `ProxyCommand`. A test runs the built command through `/bin/sh` and checks
  that every argument arrives intact.
- **Windows** (GoSshVPN only): Windows rules for quoting command-line arguments apply, and the
  executable is never quoted at the start of the line (`cmd.exe /c` strips a leading quote pair).
  Not relevant to macOS.

### 1.4 Built-in SSH client: tunnel the handshake through a channel

GoSshVPN's built-in client (`sshnative`, similar in role to SwiftSshVPN's `CSSH` / libssh2 path)
got `Config.Jump`. `Dial` now:

1. connects and logs in to the jump host, with its own key, user and host-key check against
   `known_hosts`;
2. asks the jump host for a `direct-tcpip` channel to `vps:port`;
3. runs the entire SSH handshake for the VPS over that channel, which acts as a `net.Conn` with
   deadlines;
4. checks the VPS's host key under the VPS's own `host:port` entry.

The two connections live and die together:

- if the jump connection ends, the VPS connection is shut down;
- closing the VPS connection closes the jump connection.

Each pool worker gets its own jump connection, so a failure on one worker does not take down the
others.

Errors on the first hop are wrapped in `JumpError{Addr, Err}`. It still exposes the underlying
auth, channel-refused and host-key errors, so the UI can say which hop failed ("Through the jump
host h:22: login failed").

### 1.5 Connection test (`vps test`)

- It connects the same way the tunnels do: the profile's engine, the profile's host-key policy
  (before, it always forced `accept-new`), and the jump host.
- With a jump host, the TCP reachability check and RTT are measured to the jump host. The VPS may
  only be reachable from there.
- OpenSSH exit status 255 means ssh itself failed (connect, host key or login). Any other non-zero
  status means the login worked and only the remote command failed (for example on an SFTP-only
  account), so it counts as success.

### 1.6 Full-VPN (TUN) mode and the kill switch

Three things now use the **first hop**, the jump host when there is one, instead of the VPS
address:

- the route that keeps the SSH server reachable outside the tunnel;
- the kill switch's allowance for SSH traffic (address and port);
- the network-change watcher.

Without this, the tunnel's own SSH connection to the jump host would be routed into the tunnel, or
blocked by the kill switch.

With the kill switch, the jump host must be an IP address, the same rule the VPS host already had.

### 1.7 User interface

- CLI: `vps add --jump-host/--jump-port/--jump-user/--jump-key`, plus `--jump-profile <saved
  VPS>`, which copies that profile's host, port, user and key. It refuses a profile that itself
  has a jump host.
- `vps list` gets a JUMP column, shown only when some profile has a jump host.
- The TUI add/edit wizard asks for the jump host after the key. Typing the name of a saved VPS
  copies it, and `none` removes the jump host.
- The web GUI has a collapsible "Jump host" section with a "copy from saved VPS" picker. The table
  and the import preview show "via user@host:port".
- Changing the jump host counts as changing the endpoint, so the stored latency is reset.

### 1.8 Export and import

GoSshVPN has an encrypted profile export. For jump profiles:

- The settings are kept.
- The `known_hosts` lines of **both** hosts are exported.
- A separate jump key travels in the encrypted file and is imported as `~/.ssh/sshvpn_<name>-jump`.
- A jump key that is the same as the profile's own key is stored only once.

### 1.9 Tests and live checks

Unit and integration tests:

- config defaults, validation and `omitempty`;
- the arguments built for each path, with and without a jump host;
- quoting, run through `/bin/sh`;
- built-in client through two throwaway loopback `sshd`s (one as the jump host, with different
  key types), checking:
  - 4 MB echoed through;
  - both host keys recorded;
  - the jump connection dying ends the client;
  - which hop is reported for each failure;
- SFTP round trip through a jump host;
- `vps test` through a jump host on both engines. A wrapper `ssh` on PATH points OpenSSH at a
  temporary known_hosts file, and the test checks that both hops were recorded.

Live checks on Linux:

- The target was a throwaway `sshd` on the jump VPS, listening on its own `127.0.0.1:2222` only,
  so it could only be reached through the jump host. The two hops used different keys.
- Everything below ran on both engines:
  - test, shell, SFTP, connect;
  - tunnel reconnection;
  - the web GUI's Files view;
  - export and import;
  - full-VPN mode with the kill switch, inside a separate network namespace.

CI trick, reusable for the SwiftSshVPN macOS runner:

- The target is the CI VPS reached **through itself**: jump host = CI host, target =
  `127.0.0.1:22`.
- The CI user's sshd rules had to allow forwarding to `127.0.0.1:22`: `PermitOpen … 127.0.0.1:22`.
- The target's host key is the CI host's own key, pinned a second time under `127.0.0.1`.

---

## 2. SwiftSshVPN today

SwiftSshVPN already has jump support. It is a single free-text `proxyJump` field, passed as `-J`:

- Model: `VPNProfile.proxyJump` (`Model/VPNProfile.swift:119`). It is imported from
  `~/.ssh/config` `ProxyJump` (`SSH/SshConfigParser.swift:149`, `:313`).
- Tunnel pool: `OpenSshTunnelProcess.start(... proxyJump:)` adds `-J <string>`
  (`SSH/OpenSshTunnelProcess.swift:80-83`).
- Terminal and SFTP: the interactive launch spec adds `-J` (`App/VPNManager.swift:~4636`), and
  `sftpArgs(fromInteractive:)` reuses those arguments, so Files inherit the jump host.
- UI: a `ProxyJump (-J, optional)` text field (`UI/MainView.swift:848`), and "· via …" in the
  ssh-config import list (`:1244`).
- Credentials: a jump profile without a usable key falls back to the agent
  (`App/VPNManager.swift:~664`). The libssh2/CSSH fallback is never used for jump profiles.
- Host keys: `HostKeyPolicy.decide(hasProxyJump: true)` gives `accept-new` for an unknown target,
  because `ssh-keyscan` cannot reach it (`SSH/HostKeyPolicy.swift:45`).
- Failover: `canHoldTunnel(for:)` refuses to hold the tunnel when the next profile has a jump host,
  because "the helper routes only the VPS around the tunnel" (`App/VPNManager.swift:~2738`).

SwiftSshVPN reads `~/.ssh/config` on purpose (ssh config import, `ssh -G`, `IdentityAgent`,
1Password, FIDO keys), unlike GoSshVPN's `-F /dev/null`. The recommendations below keep that.

---

## 3. Gaps and recommended changes (most important first)

### P1. Full VPN and the PF kill switch use the VPS address, not the jump host

In `connect`, `remoteIP = resolvedIP ?? cleanHost` is the **target's** address
(`App/VPNManager.swift:~765-773`). It is then passed as `vpsIP` with `sshPort: profile.port` to:

- `helper.start(...)` (`startRun`, `:~2834`);
- `setSystemKillSwitch` and `confirmSystemKillSwitch` (`:1404`, `:1433`, `:2771`, `:2853`,
  `:2879`, `:3315`).

With a jump host, ssh's TCP connection goes to the **jump host**, so the likely results are:

- The exception route and the PF pass rule cover the wrong address (possibly a private one such as
  `10.x`, which gets routed to the LAN gateway).
- A pool worker that reconnects after utun takes the default route has its jump-host traffic routed
  into utun (a loop), or blocked by the PF kill switch.
- The target name is looked up locally (`resolveRemoteIP(hostname: cleanHost)`). A private name may
  not resolve at all, or resolve differently than on the jump host.

**Verify on the Mac:**

1. Connect a jump profile in Full VPN mode.
2. Check `route -n get <jump IP>` and `pfctl -a <anchor> -sr`.
3. Kill one ssh worker and watch whether it comes back.

**Change:**

- Add `firstHop(for profile) -> (host, port)`: the jump host and port when set, else the VPS.
- Use it everywhere an address is resolved for the helper or the kill switch: `vpsIP`, `sshPort`,
  `knownAddresses`, `heldTunnelAddress`, `pointHeldTunnel`.
- Don't resolve the target's name locally for a jump profile. Resolve the jump host instead.
- Keep `HostKeyAlias` / `dialAddressOptions` tied to the **target**, because they describe the
  outer connection.
  - For a jump profile, the pre-resolved address applies to the jump hop, so it has to go into the
    hop's command (`-o HostName=<addr> -o HostKeyAlias=<jump host>`), not the outer ssh.
- After that, `canHoldTunnel` can allow jump profiles: the route and PF rule now cover the host ssh
  really dials.
- With a free-text `-J` string, the first hop is the first comma-separated element, parsed as
  `[user@]host[:port]`. IPv6 may appear as `[addr]:port`.

### P2. The `-J` hop does not get the app's security options

As described in 1.3, the `-J` hop ignores the outer `-o` options and `-i`. In SwiftSshVPN that
means the jump hop:

- does **not** use the app's own known_hosts file (`store.knownHostsPath`), only `~/.ssh/config`
  and `~/.ssh/known_hosts`;
- does not get `StrictHostKeyChecking`, `BatchMode`, `IdentitiesOnly`, `-i <key>` or the profile's
  `IdentityAgent`;
- with no terminal, fails at a host-key or passphrase prompt with an unclear error, or silently
  uses a different key than the profile shows.

The comment in `HostKeyPolicy.swift:47` ("OpenSSH still verifies the jump host against
known_hosts") is true only for the user's default known_hosts files.

**Verify:** run `ssh -vvv` with the same arguments the app uses. Look at which identity files and
known_hosts files the hop reads.

**Change (keeps ssh-config compatibility):**

- Add structured jump fields next to the free-text one: `jumpHost`, `jumpPort`, `jumpUser`,
  `jumpKeyPath`, optionally `jumpIdentityAgent`. Fill defaults where used, as in 1.1.
- When the structured fields are set, build a `ProxyCommand` like the one in 1.3, with:
  - the app's `UserKnownHostsFile` list;
  - the profile's `StrictHostKeyChecking`;
  - `BatchMode=yes` (unless the key needs a passphrase or FIDO touch);
  - `-i`, `IdentitiesOnly`, and `IdentityAgent` when set.
  - Quote with POSIX single quotes and double `%` (except in `-W [%h]:%p`).
  - Use it in the tunnel pool, the terminal and SFTP, all from one builder. The terminal and SFTP
    already share one argument list, so one function is enough.
- Keep the free-text `proxyJump` (for example `a,b` chains from `~/.ssh/config`) as an "advanced"
  path passed as `-J`, and say in the UI that it uses `~/.ssh/config` for the hops.
  - On import from ssh config, a single-hop `ProxyJump` whose host has its own `Host` block could
    be turned into structured fields.
- Validate as in 1.1:
  - no leading `-`;
  - no whitespace or `@` inside the host or user;
  - the jump host is not the VPS itself;
  - the port is in range.

### P3. Target host key for jump profiles

Today an unknown target behind a jump host is trusted with `accept-new`, with no fingerprint
shown.

**Possible improvement:** fetch the target's key through the jump host before connecting, show the
fingerprint, and ask the user as for direct profiles:

1. Run `ssh` with the `ProxyCommand` from P2, `-o UserKnownHostsFile=<temp file>`,
   `-o StrictHostKeyChecking=accept-new`, `-o BatchMode=yes` and
   `-o PreferredAuthentications=none`, to the target.
2. The login fails, but the host key has been written to the temp file by then.
3. Show that key for approval, then copy it into the app's known_hosts.

Not tried yet; check that OpenSSH writes the key before the authentication failure.

### P4. Connection test and error messages

- Use the same builder as the tunnels (engine, host-key policy, jump host).
- Measure TCP reachability and RTT to the **first hop**.
- Say which hop failed where possible. With the `ProxyCommand`, the hop's ssh writes its errors to
  the same stderr, so lines such as `ssh: connect to host <jump>` or `Permission denied` can be
  matched against the jump host's name.
- Treat exit status 255 alone as an ssh failure (see 1.5).

### P5. The libssh2 (CSSH) path, optional and larger

GoSshVPN's built-in client handles jump hosts itself (1.4). The equivalent for CSSH:

1. Open a libssh2 session to the jump host.
2. Call `libssh2_channel_direct_tcpip_ex(jump, targetHost, targetPort, …)`.
3. Run a second libssh2 session over that channel. libssh2 wants a socket, so bridge the channel
   to one end of a `socketpair()` with a small pump.
4. Check the target's host key as usual.
5. Tie the two sessions' lifetimes together.

This would let the fallback and password profiles work through a jump host. Only worth it if jump
profiles need the fallback. Until then, jump profiles stay OpenSSH-only, as today.

### P6. UI, CLI, support bundle

- Profile editor: structured fields (host, port, user, key), with a "copy from saved profile" picker
  that lists profiles without their own jump host. Keep the free-text `-J` field under "Advanced".
- Show "via user@host:port" in the profile list and the status view.
- Reset stored latency when the jump host changes.
- `swiftsshvpnctl` has no profile editing today, so nothing to add there. `status` / `profiles`
  could show the jump host.
- Check that support-bundle redaction covers `proxyJump`, the new jump fields and jump key paths.

---

## 4. Tests to add in SwiftSshVPN

- **Argument builder** (tunnel, terminal, SFTP):
  - no jump host, so no change;
  - structured jump host, giving the `ProxyCommand` with every option listed in P2;
  - a separate jump key;
  - the free-text `-J` kept as is.
- **Quoting:** run the built `ProxyCommand` through `/bin/sh -c 'printf "%s\n" …'` and compare the
  arguments. Include a key path with a space, a `'` and a `%`.
- **Validation** rules (leading `-`, whitespace, `@`, jump host equals VPS, port range).
- **First-hop selection** for the helper and kill switch: a jump profile gives the jump host's IP
  and port.
- **`HostKeyPolicy`** for jump profiles (and P3 if done).
- **Integration:** two loopback `sshd`s with different keys, one as the jump host and the target
  listening on `127.0.0.1` only. Then: connect, SOCKS round trip, SFTP put/get. A wrapper `ssh` on
  PATH or a temp `UserKnownHostsFile` keeps the test off the real known_hosts.
- **Runner e2e** (`docs/runner-e2e.md`): add a `jump` test using the "VPS through itself" trick
  from 1.9 (target `127.0.0.1:22`). It needs `PermitOpen 127.0.0.1:22` for the CI user and the host
  key pinned under `127.0.0.1`. In Full VPN mode, check `route -n get <VPS IP>` stays outside utun
  and traffic leaves from the VPS.

---

## 5. GoSshVPN files, for reference

| What | GoSshVPN file |
|---|---|
| Fields, defaults, `FirstHop`, validation | `internal/config/config.go` (`SSHConfig.Jump`, `FirstHop`, `ValidateJump`) |
| Profile fields, save rules, connection test | `internal/profiles/profiles.go` (`Upsert`, `TestConnectivity`, `testOpenSSH`, `testNative`) |
| `ProxyCommand` builder, quoting, built-in-client hop | `internal/sshjump/sshjump.go` |
| Built-in client through a channel | `internal/sshnative/client.go` (`Config.Jump`, `JumpError`, `Dial`) |
| Tunnel pool | `internal/pool/pool.go` (`sshArgs`), `internal/pool/native.go` |
| Terminal and SFTP arguments | `internal/sshargs/sshargs.go`, `internal/sftpconn/sftpconn.go` |
| Full-VPN route and kill switch | `internal/tunmode/tunmode.go` (`FirstHop` in setup and `ksParams`) |
| Export/import | `internal/bundle/bundle.go`, `internal/bundle/import.go` |
| Tests | `internal/*/jump_test.go`, `internal/sshjump/sshjump_test.go`, `internal/sshargs/sshargs_test.go` |
| Live CI jump test | `.github/scripts/windows-live.ps1` (section "jump host") |
| Design notes | `JOURNAL.md`, entry "Jump hosts (0.23.0-jump-host)"; `README.md`, "Jump host" |
