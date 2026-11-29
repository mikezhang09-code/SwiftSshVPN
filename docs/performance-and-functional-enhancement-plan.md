# SwiftSshVPN Performance and Functional Enhancement Plan

## Scope

This plan tracks correctness, security, recovery behavior, and measurement work across the Swift
sources, the privileged helper, the bundled HEV tunnel, and the tests.

It is a living document. The status table below is the authoritative record of what has shipped;
the workstreams further down describe only what remains.

## Status summary

### Delivered

| Area | What shipped | Where |
| --- | --- | --- |
| OpenSSH pool | Configurable worker pools, least-loaded selection, replacement after unexpected exits, backoff respawns, pool-epoch guards | `VPNManager`, `OpenSshPortPool` |
| Recovery | Proactive worker refresh after network path changes and long sleep; auto-reconnect; profile failover | `VPNManager.refreshOpenSshPool`, `startConnectivityObservers` |
| CSSH recovery | libssh2 fallback reconnect on the shared backoff ladder, with listener rebind and parked-attempt teardown | `VPNManager.startLibsshReconnectLoop`, `LibsshConnectAwaiter` |
| Flow accounting | `PoolFlowLease` with generation guards, wired into SOCKS5, HTTP, local forwards, DNS-over-TCP, and the UDP relay | `Socks5Dialer`, four consumers |
| Worker health | Per-worker dial outcome tracking, 30s quarantine after three consecutive failures, graceful degradation when all workers are unhealthy | `OpenSshPortPool.WorkerHealth` |
| Retry | Local forwards retry once on another worker; SOCKS5 and HTTP retries now exclude the worker that just failed | `LocalPortForwarder`, `Socks5Server`, `HttpProxyServer` |
| Helper authorization | Install-time root-owned record pinning UID and app cdhash; peer validated via `LOCAL_PEERTOKEN` audit token, so there is no PID-reuse race | `HelperAuthorization`, `SwiftSshVPNHelper/main.swift` |
| Helper socket | `SO_RCVTIMEO`/`SO_SNDTIMEO` on accepted descriptors, byte ceiling plus wall-clock deadline per request, bounded concurrent handlers | `HelperAuthorization/HelperSocket.swift` |
| Host-key trust | Single `HostKeyPolicy` decision for every path; `ssh-keyscan` plus fingerprint prompt for agent/FIDO profiles on unknown hosts; strict checking on the CSSH handoff | `SSH/HostKeyPolicy.swift` |
| System proxy | Applied to every enabled service and re-applied on path change; checked command runner; read-back verification; full rollback on partial failure; auto-proxy disabled while the app owns the configuration | `SystemProxyManager` |
| BBR | Structured command builder so SSH options precede the destination | `SshTerminalLaunchSpec.batchArgs` |
| DNS | TCP pooling, duplicate-query coalescing, TTL-aware caching, resolver failover | `Socks5Server`, `DnsTcpPool` |
| Modes | Full VPN, system proxy, local proxy; split tunneling; optional UDP relay; HTTP CONNECT and PAC | — |
| SSH config | Import, ProxyJump, SSH-agent, 1Password-agent, FIDO keys | `SshConfigParser`, `SshKeyDiscovery` |
| CI | macOS build, unit tests, release build, helper-script syntax, resource and universal-binary checks, app-bundle assembly with `codesign --verify --deep --strict` | `.github/workflows/ci.yml` |

### Remaining

| Priority | Item | Workstream |
| --- | --- | --- |
| P1 | Kill switch is proxy-level only: new flows are rejected but existing ones are not closed, and there is no system-wide guarantee | 4 |
| P1 | No structured runtime metrics; diagnosis still depends on log strings | 1 |
| P2 | `/proxy.pac` still ends its fallback chain with `DIRECT` | 4 |
| P2 | Helper does not validate a protocol version on control commands | 2 |
| P2 | `dnsPort()` always picks pool index 1, so a two-worker pool shares DNS with bulk transfer | 3 |
| P2 | SSH config import does not use `ssh -G`, so imported profiles may differ from `/usr/bin/ssh` | 6 |
| P2 | HEV parameters (`mtu: 8500`, `multi-queue: false`, 606 KB task stack, 512 KB TCP buffer) have no benchmark evidence | 8 |
| P2 | No benchmark harness, so no baseline exists for any tuning decision | 1 |
| P2 | DNS has no resolver latency tracking or fastest-resolver selection; no IPv6 resolver support | 9 |
| P2 | UDP relay has no interoperability test against `badvpn-udpgw` | 9 |
| P2 | Full UDP relay carries UDP over a persistent TCP SSH path, so QUIC/gaming/VoIP remain subject to head-of-line blocking | 9 |

## Notes on delivered security work

Three findings closed in the current pass are worth recording, because each was a silent failure
rather than a visible defect.

**Helper handler exhaustion.** The control socket is `root:staff` mode 0660 and reachable by more
than one local process. Accepted descriptors were blocking with no timeout, and the read loop
evaluated its deadline only *between* reads, so a peer that connected and sent nothing blocked in
`read()` indefinitely. Authorization ran after the read, so neither the UID nor the cdhash check
protected this path. Enough such connections exhausted the dispatch thread pool and starved
legitimate `stop`/`poll` requests.

**System proxy service leak.** Proxy settings were applied only to the service that was primary at
connect time. Moving from Wi-Fi to Ethernet mid-session left the new primary service unproxied
while the UI still reported the VPN as connected. Settings now cover every enabled service and are
extended to services that appear later.

**Silent host-key acceptance.** `StrictHostKeyChecking` was derived ad hoc as
`!hasJump && !hasAgent && !isSk`, and the libssh2-to-OpenSSH handoff hardcoded `false`. Agent,
FIDO, and ProxyJump profiles therefore recorded unknown host keys via `accept-new` without showing
a fingerprint. `accept-new` is now reachable only behind a `ProxyJump`, where the app can neither
scan the key nor prompt, and that case is logged as a warning. A sweep test enforces this.

## Remaining workstreams

### Workstream 1: Measurement foundation

CI now builds, tests, and validates a signed release bundle. What is missing is runtime visibility.

#### Step 1. Add structured runtime metrics

Introduce a metrics model rather than adding more strings to the log array. Track:

- SSH worker identifier, state, port, start time, last successful dial, and last error.
- Active flows per worker, plus the dial/failure counters `OpenSshPortPool.WorkerHealth` already
  records — these exist but are not surfaced anywhere.
- Cross-worker retries and quarantine events.
- DNS queries, cache hits, timeouts, retries, and resolver latency.
- Reconnect attempts, duration, and final outcome.
- Proxy and UDP byte counters.

Expose a read-only snapshot to the UI. Keep high-frequency counters off the main actor and publish
aggregated snapshots on a timer, as the existing traffic counters already do.

#### Step 2. Add a benchmark harness

Scripts or a separate test target accepting proxy mode, SSH pool size, target host and port,
concurrent flow count, and duration. Output JSON or CSV with throughput, latency, errors, CPU,
memory, and reconnect measurements. Do not make a real VPS a required CI dependency.

Measure each scenario at pool sizes 1, 2, and 4:

1. Single large download; single large upload.
2. Ten, one hundred, and five hundred concurrent TCP flows.
3. Full VPN with browser-like short-lived flows.
4. DNS cold-cache and warm-cache latency.
5. Wi-Fi to Ethernet and Ethernet to Wi-Fi transitions.
6. Sleep/wake recovery.
7. UDP loss, latency, and jitter with and without `udpgw`.

Record throughput, latency, connection setup time and failure rate, DNS p50/p95, reconnect duration
and loss during reconnect, and CPU/RSS for the app, the OpenSSH workers, and HEV.

Exit criteria: a benchmark run produces comparable results across pool sizes 1, 2, and 4.

### Workstream 2: Helper protocol hardening (remainder)

Authorization and socket robustness are done. Remaining:

- Carry a protocol version in `HelperRequest` and reject mismatches server-side. Today the version
  is only checked client-side via `info`, so the helper's own exit criterion — "invalid protocol
  versions are rejected" — is unmet.
- Add an integration test on a disposable host covering install, start, poll, stop, and uninstall.

### Workstream 3: Transport supervisor (remainder)

Proactive path-change recovery, backoff with jitter, pool-capacity maintenance, epoch guards, and
CSSH fallback reconnect are implemented. Remaining:

#### Step 1a. Keep local listeners up across a CSSH reconnect

CSSH reconnect currently rebinds the SOCKS5 and HTTP listeners onto a replacement session, because
`TunnelTransport` holds a specific `SocketSession` value. Clients see connection refusals for the
duration of the swap, where the OpenSSH pool keeps its listeners up throughout.

Closing this needs the session behind the transport to become swappable — a holder object read per
flow, rather than a session captured for the transport's lifetime. That touches all twelve
`.libssh2` call sites across the SOCKS5, HTTP, DNS, UDP relay, and port-forward paths, several of
which are shared with the OpenSSH transport, so it belongs with the supervisor extraction below
rather than as a standalone change.

#### Step 1b. Reconsider interactive reconnect ergonomics

A keyboard-interactive profile re-prompts for its challenge on every reconnect, because the secret
is deliberately not retained. An unattended reconnect therefore waits on the user. Options worth
evaluating: an opt-in secret cache for the session's lifetime, or surfacing the pending prompt more
prominently. Do not silently retain the secret by default.

#### Step 2. Extract the supervisor abstraction

Worker lifecycle logic now lives in `VPNManager`. Moving it behind a `TunnelSupervisor` with a
`TunnelWorkerState` model would let the lifecycle be tested with a fake worker factory, covering:

- Initial pool creation.
- One-worker failure and replacement; multiple simultaneous failures.
- Path change while workers are alive.
- Reconnect cancellation; manual disconnect during reconnect.
- Profile failover after retry exhaustion.

This is a refactor, not a behavior change, and should not be combined with the libssh2 work above.

#### Step 3. Give DNS its own worker preference

`dnsPort()` returns `ports.dropFirst().min(by: load)`, so a two-worker pool always routes DNS to
index 1 regardless of what that worker is doing. Prefer a worker chosen by health and load, or
consider a dedicated DNS/control worker, measured against Workstream 1's harness.

### Workstream 4: Kill-switch behavior

#### Step 1. Complete the proxy kill switch

The current implementation rejects *new* SOCKS5 and HTTP flows during reconnect. It should also:

- Close active proxy flows when strict blocking begins.
- Cover DNS and UDP flows, not just SOCKS5 and HTTP.
- Keep local listeners available so clients receive an immediate failure.

Rename it internally as the proxy kill switch, and add a separate system kill-switch setting for
Full VPN mode.

#### Step 2. Remove the PAC's `DIRECT` fallback

`HttpProxyServer.generatePacScript` returns
`"SOCKS5 127.0.0.1:<p>; PROXY 127.0.0.1:<h>; DIRECT"`. When the tunnel is down, that final `DIRECT`
instructs the browser to bypass the proxy entirely. The system-proxy path no longer installs this
PAC, so the leak is closed for that mode, but a user who points at `/proxy.pac` manually still gets
it. Drop `DIRECT`, or make it conditional on an explicit opt-out.

#### Step 3. Add helper-managed system blocking

The preferred design is a privileged PF anchor that allows loopback, the SSH endpoint, required
local control traffic, and explicitly configured bypass networks, and blocks other outbound
traffic while the tunnel is unavailable.

The helper must install the rule transactionally, report success to the app, remove it during
normal shutdown, and clean it up after an abandoned session or helper restart.

#### Step 4. Add failure-injection tests

Exercise SSH worker termination, HEV termination, app termination, helper termination, interface
removal, and manual disconnect. Verify both the intended blocked/allowed behavior and complete
cleanup.

Exit criteria: the UI distinguishes proxy blocking from system-wide blocking; the selected mode has
documented fail-open/fail-closed behavior; the helper cannot leave stale PF rules or routes behind.

### Workstream 6: Authoritative SSH configuration

Host-key policy is centralized (Workstream 6 Step 2 is complete). Remaining is Step 1:

For imported aliases, invoke `/usr/bin/ssh -G <alias>` and parse the effective host name, port,
user, identity files, identity agent, ProxyJump, and known-hosts files. Use a strict timeout and
capture stderr for diagnostics. The custom parser can remain for listing aliases and displaying
profile data, but OpenSSH should determine final connection behavior.

Add tests comparing imported profiles against `ssh -G` output for supported options.

### Workstream 8: Benchmark and tune HEV and the relay

Only begin after Workstream 1 Step 2 exists. The current full VPN path is:

```text
utun
  -> HEV userspace TCP/IP stack
  -> Swift SOCKS5 server
  -> local OpenSSH SOCKS5 listener
  -> SSH TCP connection
  -> VPS
```

#### Step 1. Make the parameters configurable

Represent HEV settings in an internal configuration model with safe defaults: MTU, multi-queue,
task stack size, TCP buffer size, connect timeout, read/write timeout. Keep them behind an advanced
or benchmark-only setting until validated.

#### Step 2. Run controlled comparisons

Change one variable at a time: `multi-queue: true` versus `false`; task-stack sizes below 606 KB;
TCP buffers below 512 KB; MTU 1500, 4096, and 8500; one, two, and four workers under single- and
multi-flow load; larger local socket buffers on high-latency routes. Compare single-flow and
multi-flow throughput, CPU per Mbps, memory per connection, retransmissions, connection failures,
and DNS latency under bulk load.

Keep `Compression=no`, `TCP_NODELAY`, `IPQoS=throughput`, and the preferred cipher ordering unless
measurements show a regression.

#### Step 3. Consider a measured high-throughput mode

Directing HEV straight to an OpenSSH SOCKS listener would remove a local relay hop but complicates
pool balancing, policy enforcement, and accounting. If pursued, first add a local pool-aware
dispatcher so multiple workers stay usable, and keep the existing Swift proxy path available for
policy and diagnostic modes.

Exit criteria: every selected HEV setting has a recorded baseline comparison; no tuning change is
accepted solely because it appears faster in one test.

### Workstream 9: DNS and UDP completion

#### Step 1. Resolver observability and selection

Record resolver-specific latency and failures. Prefer a healthy low-latency resolver and fall back
after a bounded number of failures. Add IPv6 resolver support. Keep the existing TTL and
duplicate-query behavior. Recover DNS connections independently of ordinary application traffic.

#### Step 2. Expand DNS tests

Fixtures for NXDOMAIN, CNAME chains, multiple answers with differing TTLs, EDNS OPT records,
truncated responses, malformed compression pointers, and resolver timeout/reconnection.

#### Step 3. Validate `udpgw`

Build an integration fixture or test VPS running `badvpn-udpgw`. Validate IPv4 and IPv6
destinations, multiple client mappings, mapping expiration, keepalive behavior, relay reconnect,
and payload size boundaries. Measure packet loss, jitter, session churn, and maximum concurrent
mappings.

Document that TCP-backed `udpgw` is a compatibility mode and cannot eliminate TCP head-of-line
blocking. If low-latency UDP becomes a core requirement, evaluate a native UDP or QUIC transport
rather than adding more streams over the same SSH TCP connection.

### Workstream 10: Product and operational polish

After the lower-level behavior is stable:

- Per-worker health and throughput view, consuming `WorkerHealth` and the Workstream 1 metrics.
- Connection diagnostics with a specific failure reason.
- Profile capability detection for IPv6, UDP relay, BBR, and agent authentication.
- Configurable reconnect and failover cooldowns.
- Log export and a support bundle with secrets removed.
- Separate proxy and system kill-switch controls.
- Configurable DNS policy, including IPv6 blocking.
- Better status reporting for partial pool availability.

Each feature should consume structured metrics and supervisor state rather than parsing log strings.

## Suggested order for the remaining work

1. Proxy kill-switch flow cleanup and the PAC `DIRECT` fallback (Workstream 4 Steps 1–2) — the
   last P1.
3. Structured metrics (Workstream 1 Step 1).
4. Helper protocol version check and the disposable-host integration test (Workstream 2).
5. Benchmark harness (Workstream 1 Step 2).
6. `ssh -G` effective configuration (Workstream 6 Step 1).
7. Transport supervisor extraction with a fake worker factory (Workstream 3 Step 2).
8. Helper-managed system kill switch (Workstream 4 Steps 3–4).
9. HEV experimental settings, then tuning from benchmark results (Workstream 8).
10. DNS metrics, resolver selection, expanded fixtures, DNS worker preference (Workstreams 9, 3 Step 3).
11. UDP interoperability tests and transport-limit documentation (Workstream 9 Step 3).
12. UI diagnostics and advanced profile controls (Workstream 10).

Do not combine the system kill switch with transport refactoring. Each introduces a separate
failure surface and should be independently testable.

## Rollout and rollback strategy

Use feature flags or profile-level settings for behavior that changes routing or failure semantics:

- `autoReconnect` remains enabled by default.
- Proxy kill switch remains opt-in until existing-flow cleanup is validated.
- System kill switch is opt-in and disabled by default until helper cleanup has been tested across
  crashes.
- HEV tuning values remain at current defaults until benchmark results justify a change.
- UDP relay remains opt-in and should expose a clear "TCP-backed UDP relay" description.

Every connection attempt carries a generation identifier (`connectionAttemptId`), and the worker
pool carries `poolEpoch`. Cleanup and rollback operations must check these before changing shared
state, so an old reconnect task or helper callback cannot tear down a newer connection.

For each rollout, keep the previous behavior available through a profile setting or compile-time
fallback until unit tests pass, macOS integration tests pass, a controlled benchmark shows no
unacceptable regression, and manual connect, disconnect, sleep/wake, network switch, and
helper-restart checks pass.

## Acceptance criteria

| Status | Criterion |
| --- | --- |
| Done | `swift build` and `swift test` pass on macOS in CI, Debug and Release |
| Done | A release build is assembled and verified with `codesign --verify --deep --strict` |
| Done | An unauthorized local process cannot control the root helper |
| Done | A stalled or hostile local peer cannot exhaust the helper's request handlers |
| Done | Host-key verification is consistent across direct OpenSSH, the CSSH fallback, and agent/FIDO profiles; a directly reachable unknown host key is never silently accepted |
| Done | The configured SSH pool capacity is maintained under worker failure |
| Done | Network changes recover without requiring a manual disconnect/reconnect |
| Done | Local port forwards participate in worker load balancing and retry cleanly |
| Done | Worker selection reacts to dial failures, not just active-flow count |
| Done | Failed system-proxy configuration cannot leave a partial proxy state, and all enabled services are covered |
| Open | Host-key verification covers jump hosts (currently first-use trust behind `ProxyJump`) |
| Open | Helper install, authorization, start, reconnect, stop, and uninstall are covered by integration tests |
| Done | The libssh2 fallback has a defined reconnect path |
| Open | The selected kill-switch mode has documented and tested fail-open/fail-closed behavior |
| Open | Performance changes are compared against a recorded baseline with CPU, memory, throughput, latency, and failure-rate measurements |
| Open | Network-change recovery is within a *measured* target window |
| Open | UDP behavior is documented with measured limitations |

## Verification status of the current pass

The changes recorded under "Delivered" for this pass were written on a Linux host with no Swift
toolchain, so they were not compiled or executed locally. They are gated on the macOS CI jobs in
`.github/workflows/ci.yml`, which build Debug and Release, run the unit tests, and validate the
signed app bundle.

CI cannot cover the privileged and network-dependent behavior. The following still require a manual
check on a real macOS machine:

- Privileged helper install/uninstall and a Full VPN session end to end. The helper binary changed,
  so the installed copy must be replaced — `./build-app.sh`, then uninstall and reinstall the
  helper from the app — before the socket changes are live.
- System Proxy mode: connect, confirm every enabled service is configured, switch Wi-Fi to
  Ethernet mid-session and confirm the new primary service is proxied, then disconnect and confirm
  the original settings return.
- Host-key approval: connect to a host absent from `known_hosts` using agent or FIDO
  authentication, confirm the fingerprint prompt appears, approve it, and confirm the key is
  written to the app's `known_hosts` and reused on reconnect.
- Local port forwards under a worker failure, to confirm the retry path.
- CSSH reconnect, which needs a profile that falls back to libssh2 (keyboard-interactive auth, so
  no usable key or stored password). Connect, drop the link, and confirm the backoff attempts run,
  the challenge prompt reappears, the proxies rebind on the same ports, and the byte totals carry
  over rather than resetting.
