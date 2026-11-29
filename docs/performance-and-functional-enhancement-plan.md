# SwiftSshVPN Performance and Functional Enhancement Plan

## Scope

This plan is based on a read-only review of the Swift sources, the privileged helper, the bundled HEV tunnel, the tests, and the existing performance review document.

The project has already implemented many of the earlier recommendations:

- Configurable OpenSSH worker pools with least-loaded selection.
- Worker replacement after unexpected OpenSSH exits.
- DNS-over-TCP pooling, duplicate-query coalescing, TTL-aware caching, and resolver failover.
- HTTP CONNECT and PAC support.
- Full VPN, system proxy, and local proxy modes.
- Split tunneling and optional UDP relay support.
- Auto-reconnect, wake and network-path monitoring.
- A root-owned privileged helper with bundled binary hash checks.
- SSH config import, ProxyJump, SSH-agent, 1Password-agent, and FIDO key support.
- Unit tests for DNS, profile migration, SOCKS packet generation, SSH config parsing, CIDRs, HTTP proxy parsing, and askpass handling.

The next phase should focus on correctness, security, recovery behavior, and measurement before further tuning of buffer sizes or tunnel parameters.

## Current high-priority findings

| Priority | Finding | Impact |
| --- | --- | --- |
| P0 | The privileged helper socket uses root ownership and group `staff`, while peer validation only rejects an unusable UID. It does not establish that the caller is the authorized SwiftSshVPN user or application. | A local process with socket access may control the root tunnel helper, routes, and HEV process. |
| P0 | The kill switch blocks new SOCKS and HTTP flows during OpenSSH reconnect, but it is not a system-wide firewall guarantee. | Full VPN traffic may fail open if the helper stops or routes are removed. |
| P1 | Reconnect starts mainly after every OpenSSH worker has exited. Network changes can leave workers that appear alive but are unusable. | Recovery after interface changes, sleep, or roaming can be delayed by SSH keepalive detection. |
| P1 | The libssh2 fallback session does not receive the same reconnect treatment as the OpenSSH pool. | Profiles requiring interactive authentication may remain disconnected after a network failure. |
| P1 | Local `-L` forwarding does not update OpenSSH pool flow accounting. UDP activity is also absent from worker load calculations. | Least-loaded scheduling becomes inaccurate when port forwards or UDP relay are used. |
| P1 | OpenSSH startup uses different host-key policies depending on the authentication path. Some paths use `accept-new` without the app's fingerprint prompt. | Trust-on-first-use behavior is inconsistent and may silently accept an unknown host key. |
| P1 | The BBR command builder appends SSH options after the destination in `VPNManager.swift`. | The BBR check/apply action may pass options as remote command arguments. |
| P2 | HEV uses `multi-queue: false`, a 606 KB task stack, a 512 KB TCP buffer, and MTU 8500 without benchmark evidence. | CPU, memory, or throughput may be worse than necessary. |
| P2 | Full UDP relay carries UDP frames over a persistent TCP SSH path. | QUIC, gaming, VoIP, and WebRTC remain subject to TCP head-of-line blocking. |
| P2 | The SSH config parser intentionally implements only a subset of OpenSSH matching behavior. | Imported profiles may differ from the effective configuration used by `/usr/bin/ssh`. |

## Phase 0: Establish a measurable baseline

Before changing the transport, make build and runtime behavior measurable.

### Build and release checks

- Add a macOS CI job for `swift build` and `swift test`.
- Build Debug and Release configurations on macOS 13 or newer.
- Build and validate arm64 and x86_64 HEV binaries.
- Run `lipo -info`, `codesign --verify`, and app-bundle resource checks.
- Run shell syntax and static checks on `vpn-helper.sh`.
- Add a disposable-host integration test for helper install, start, poll, stop, and uninstall.

### Performance scenarios

Measure each scenario with SSH pool sizes of 1, 2, and 4:

1. SOCKS5 through one large download.
2. SOCKS5 through one large upload.
3. Ten, one hundred, and five hundred concurrent TCP flows.
4. Full VPN with browser-like short-lived flows.
5. DNS cold-cache and warm-cache latency.
6. Wi-Fi to Ethernet and Ethernet to Wi-Fi transitions.
7. Sleep/wake recovery.
8. UDP loss, latency, and jitter with and without `udpgw`.

Record:

- Throughput and latency.
- Connection setup time and failure rate.
- DNS p50 and p95 latency.
- Reconnect duration and packet loss during reconnect.
- CPU and RSS for the Swift app, OpenSSH workers, and HEV.
- Per-worker active flows, failed dials, retries, and bytes.

Add structured metrics for these values. The existing UI counters are useful for users but are too aggregated to explain a bottleneck.

## Phase 1: Secure and stabilize the control plane

### Harden the privileged helper

Update `Sources/SwiftSshVPNHelper/main.swift` and `TunnelHelperClient.swift` to:

- Store the authorized user UID during helper installation.
- Require the peer UID to match the authorized user.
- Validate the peer PID against the expected application process or an authorized launch process.
- Tighten socket permissions where the macOS service model permits it.
- Reject `start`, `stop`, and other control requests from unrelated local users.
- Add unauthorized-peer tests.

Retain the existing root-owned run directory, root-owned binaries, and SHA-256 checks.

### Make host-key verification consistent

Use one trust policy for all connection paths:

- Known hosts may connect directly.
- Unknown hosts go through the existing CSSH fingerprint prompt.
- Approved keys are persisted before starting the OpenSSH pool.
- Jump hosts receive equivalent verification.
- Avoid silently accepting a new key through `accept-new` during tunnel startup.

For SSH config import, consider using `/usr/bin/ssh -G <alias>` for effective settings. The custom parser can remain for listing aliases and displaying user-friendly profile data, but OpenSSH should determine the final connection behavior.

### Fix command and proxy transaction behavior

- Build BBR SSH arguments from a structured command builder so all SSH options appear before the destination.
- Distinguish SSH failure, missing passwordless sudo, and remote sysctl failure in the BBR UI.
- Check the exit status of every `networksetup` call.
- Roll back system proxy changes if any operation fails.
- Verify proxy state after applying it.
- Restore the exact captured state for every affected service.

## Phase 2: Replace reactive reconnect with a connection supervisor

Create a transport-independent supervisor responsible for OpenSSH workers and the libssh2 fallback.

It should:

- Track the desired worker count.
- Track worker health, last successful handshake, last successful dial, and failure count.
- Mark workers suspect when `NWPathMonitor` reports a path change.
- Proactively replace stale workers instead of waiting for process termination.
- Keep the local proxy and utun alive while replacement workers start.
- Reconnect libssh2 sessions using the same backoff policy.
- Use exponential backoff with jitter and a maximum retry interval.
- Maintain pool capacity when one worker exits.
- Fail over to another profile only after the configured reconnect policy is exhausted.

The current reconnect trigger requires the OpenSSH pool count to reach zero. That condition should become one input to a health and capacity decision rather than the only trigger.

When strict blocking is enabled, close existing proxy flows when reconnect begins and reject new flows until at least one healthy worker is ready.

## Phase 3: Correct worker accounting and improve flow scheduling

Extend `OpenSshPortPool` accounting to all consumers:

- SOCKS5 TCP flows.
- HTTP CONNECT and HTTP forwarding flows.
- Local `-L` forwards.
- DNS TCP connections.
- UDP relay streams or channels.

In particular, `LocalPortForwarder` should:

- Call `beginFlow` after a successful upstream connection.
- Call `endFlow` on every close path.
- Retry another worker when the first worker cannot establish the upstream connection.
- Reuse the worker queue scratch buffer where the lifetime rules are safe.

Add worker health and recent failure rate to selection decisions. Active-flow count alone can select a worker that has become unhealthy.

## Phase 4: Tune the data path using measurements

The current full VPN path is:

```text
utun
  -> HEV userspace TCP/IP stack
  -> Swift SOCKS5 server
  -> local OpenSSH SOCKS5 listener
  -> SSH TCP connection
  -> VPS
```

The Swift relay already uses per-worker scratch storage and sharded traffic counters. Profile allocations and CPU before replacing the relay.

Benchmark each change separately:

- HEV `multi-queue: true` versus `false`.
- Task-stack sizes below the current 606 KB value.
- TCP buffers below the current 512 KB value.
- MTU values such as 1500, 4096, and 8500.
- One, two, and four SSH workers under single-flow and multi-flow load.
- Dedicated DNS/control worker behavior.
- Larger local socket buffers on high-latency routes.

Keep the existing `Compression=no`, `TCP_NODELAY`, `IPQoS=throughput`, and preferred cipher ordering unless measurements show a regression.

Consider an optional high-throughput mode only after instrumentation. Directing HEV straight to an OpenSSH SOCKS listener could remove a local relay hop, but it would complicate pool balancing, policy enforcement, and traffic accounting.

## Phase 5: Improve DNS and UDP behavior

The current DNS implementation already includes several good reliability features. Extend it with:

- Resolver latency tracking.
- Fastest-healthy-resolver selection.
- IPv6 resolver support.
- Cache hit, timeout, retry, and failover counters.
- Tests for malformed, truncated, NXDOMAIN, CNAME, EDNS, and multi-answer packets.
- Independent recovery of DNS connections from ordinary application traffic.

For UDP:

- Add interoperability tests against the supported `badvpn-udpgw` implementation.
- Measure packet loss, jitter, session churn, and maximum concurrent UDP mappings.
- Add IPv6 local UDP coverage if full VPN IPv6 UDP is required.
- Document that TCP-backed `udpgw` is a compatibility mode and cannot eliminate TCP head-of-line blocking.

If low-latency UDP is a core requirement, evaluate a native UDP or QUIC transport rather than adding more streams over the same SSH TCP connection.

## Phase 6: Functional enhancements

After the reliability and performance work, add:

- Per-worker health and throughput display.
- Connection diagnostics with a specific failure reason.
- Profile capability detection for IPv6, UDP relay, BBR, and agent authentication.
- Configurable reconnect and failover cooldowns.
- More complete SSH config support through `ssh -G`.
- Exportable logs and a support bundle that excludes secrets.
- Separate proxy kill-switch and system kill-switch settings.
- Configurable DNS policy, including IPv6 blocking.
- An optional measured high-throughput profile.
- Better status reporting for partial pool availability.

## Suggested delivery order

| Phase | Main deliverables | Priority |
| --- | --- | --- |
| 0 | macOS CI, release checks, benchmark harness, structured metrics | P0 |
| 1 | Helper authorization, host-key policy, BBR command fix, proxy transaction rollback | P0/P1 |
| 2 | Transport-independent reconnect and worker health | P1 |
| 3 | Complete pool accounting, local-forward retry, shared-buffer review | P1 |
| 4 | HEV and SSH parameter benchmarks, measured data-path tuning | P2 |
| 5 | DNS observability, UDP interoperability, IPv6 UDP coverage | P2 |
| 6 | Diagnostics, profile capabilities, enhanced user-facing controls | P2 |

## Implementation plan

The implementation should be delivered as small, independently reviewable changes. Each slice should preserve the existing connection modes and be validated before the next slice changes runtime behavior.

### Workstream 1: Build, test, and instrumentation foundation

Create a stable baseline before changing tunnel behavior.

#### Step 1. Add macOS CI and release validation

Add a GitHub Actions workflow with:

- macOS 13 or newer.
- `swift build`.
- `swift test`.
- Release build.
- `bash -n Sources/SwiftSshVPN/Resources/vpn-helper.sh`.
- Resource existence and executable-bit checks.
- Universal-binary validation with `lipo -info`.
- App signature verification with `codesign --verify --deep --strict`.

Keep network-dependent VPS tests out of the default unit-test job. Run them in a separate manually triggered or self-hosted integration job.

#### Step 2. Add structured runtime metrics

Introduce a small metrics model rather than adding more strings to the log array. Track:

- SSH worker identifier, state, port, start time, last successful dial, and last error.
- Active flows per worker.
- Dial attempts, dial failures, and cross-worker retries.
- DNS queries, cache hits, timeouts, retries, and resolver latency.
- Reconnect attempts, duration, and final outcome.
- Proxy and UDP byte counters.

Expose a read-only snapshot to the UI. Keep high-frequency counters off the main actor and publish aggregated snapshots on a timer, as the current traffic counters already do.

#### Step 3. Add a benchmark harness

Add scripts or a separate test target for repeatable measurements. The harness should accept:

- Proxy mode.
- SSH pool size.
- Target host and port.
- Number of concurrent flows.
- Test duration.

Output JSON or CSV containing throughput, latency, errors, CPU, memory, and reconnect measurements. Do not make a real VPS a required CI dependency.

Exit criteria:

- CI builds and tests the project on macOS.
- A release build can be inspected and validated automatically.
- A benchmark run produces comparable results for pool sizes 1, 2, and 4.

### Workstream 2: Secure the privileged helper

Implement this before adding more root-controlled behavior.

#### Step 1. Define the authorization record

During helper installation, persist a root-owned authorization record containing:

- The installing user UID.
- The expected application bundle identifier.
- The helper protocol version.
- The installed binary hashes.

The record must be readable by the daemon and writable only by root.

#### Step 2. Strengthen socket peer validation

In `SwiftSshVPNHelper/main.swift`:

- Require `getpeereid` UID to match the authorized UID.
- Reject a peer whose PID cannot be inspected.
- Confirm the peer process belongs to the authorized user.
- Validate the process identity using the available macOS process and code-signing APIs.
- Keep the existing request validation for ports, addresses, CIDRs, and DNS servers.

The helper should also reject a `start` request when the supplied application PID does not belong to the authenticated socket peer.

#### Step 3. Add authorization tests

Test:

- Authorized user can query status.
- Authorized user can start and stop a session.
- A different UID is rejected.
- A request that supplies a different PID is rejected.
- Invalid protocol versions and malformed JSON are rejected.

Exit criteria:

- An unrelated local process cannot control the root helper.
- Helper install and update still work from the application.
- Existing SHA-256 and root-owned resource checks remain enabled.

### Workstream 3: Introduce a transport supervisor

Refactor reconnect behavior before tuning the data plane.

#### Step 1. Extract worker state

Add a `TunnelWorkerState` and `TunnelSupervisor` abstraction around `OpenSshTunnelProcess`.

The supervisor owns:

- Desired worker count.
- Current workers.
- Worker health state.
- Respawn tasks.
- Reconnect backoff.
- Worker generation or attempt identifier.

Keep `VPNManager` responsible for UI state and profile selection, while the supervisor owns worker lifecycle.

#### Step 2. Add proactive path-change recovery

When `NWPathMonitor` reports a physical-interface or path-status change:

1. Mark current workers suspect.
2. Stop workers whose TCP path is tied to the old interface.
3. Keep local SOCKS, HTTP, and utun services alive.
4. Start replacement workers.
5. Clear blocking only after the required worker capacity is healthy.

Apply the same supervisor policy to the libssh2 fallback, while preserving its host-key and interactive-authentication behavior.

#### Step 3. Add failure-aware backoff

Use exponential delays with jitter and a cap. Reset the delay after a successful stable connection rather than after the first process launch. Prevent multiple concurrent respawn tasks from exceeding the configured pool size.

#### Step 4. Test worker lifecycle transitions

Add deterministic tests using a fake worker factory for:

- Initial pool creation.
- One-worker failure and replacement.
- Multiple simultaneous failures.
- Path change while workers are alive.
- Reconnect cancellation.
- Manual disconnect during reconnect.
- Profile failover after retry exhaustion.

Exit criteria:

- Pool capacity returns to the configured target after worker failure.
- Network changes trigger recovery without requiring a manual disconnect.
- libssh2 fallback sessions have a defined reconnect path.
- No reconnect task can resurrect a manually disconnected session.

### Workstream 4: Define and implement kill-switch behavior

Implement the user-visible semantics before changing the UI labels.

#### Step 1. Separate proxy and system modes

Rename the current behavior internally as a proxy kill switch. It should:

- Reject new SOCKS5, HTTP, DNS, and UDP flows during reconnect.
- Close active proxy flows when strict blocking begins.
- Keep local listeners available so clients receive an immediate failure.

Add a separate system kill-switch setting for Full VPN mode.

#### Step 2. Add helper-managed system blocking

Choose one implementation and document it. The preferred design is a privileged PF anchor that:

- Allows loopback.
- Allows the SSH endpoint and required local control traffic.
- Allows explicitly configured bypass networks when policy permits.
- Blocks other outbound traffic while the tunnel is unavailable.

The helper must install the rule transactionally, report success to the app, and remove it during normal shutdown. It must also clean it up after an abandoned session or helper restart.

#### Step 3. Add failure-injection tests

Exercise:

- SSH worker termination.
- HEV termination.
- App termination.
- Helper termination.
- Network interface removal.
- Manual disconnect.

Verify both the intended blocked or allowed behavior and complete cleanup.

Exit criteria:

- The UI distinguishes proxy blocking from system-wide blocking.
- The selected mode has documented fail-open or fail-closed behavior.
- The helper cannot leave stale PF rules or routes behind.

### Workstream 5: Correct pool accounting and scheduling

#### Step 1. Add a scoped flow lease

Introduce a small `PoolFlowLease` type that calls `beginFlow` on initialization and `endFlow` exactly once on close or deinitialization. Use explicit close paths where possible and retain a defensive deinitializer for abnormal teardown.

Use it in:

- `Socks5TcpConnection`.
- `HttpProxyConnection`.
- `ForwardConnection`.
- DNS TCP connections.
- UDP relay connections.

#### Step 2. Add worker failure feedback

Record recent dial failures and connection setup latency per worker. Exclude workers that exceed a failure threshold until a health probe succeeds.

#### Step 3. Fix local-forward retry

When a local port forward cannot connect through its selected worker:

- Retry once on another healthy worker.
- Log the worker and failure reason.
- Release the flow lease on every failure path.

#### Step 4. Reduce per-connection allocations

Review `ForwardConnection`’s per-connection 262 KB scratch allocation. Reuse per-worker scratch only while all asynchronous operations have completed on the owning serial queue. Keep a per-connection buffer when a libssh2 callback outlives the queue operation.

Exit criteria:

- All tunnel consumers affect worker load.
- Worker selection reacts to failures.
- Local forwards retry and clean up without flow-count leaks.
- Memory usage is measured before and after the buffer change.

### Workstream 6: Make SSH configuration and host verification authoritative

#### Step 1. Add an effective-config command path

For imported aliases, invoke `/usr/bin/ssh -G` with the selected alias and parse the effective values needed by the app:

- Host name.
- Port.
- User.
- Identity files.
- Identity agent.
- ProxyJump.
- Known-hosts files.

Use a strict timeout and capture stderr for diagnostics.

#### Step 2. Centralize host-key policy

Create a connection-policy object used by both direct OpenSSH and CSSH setup. It should decide whether the host is known, whether the user must approve a fingerprint, and which known-hosts files are passed to OpenSSH.

Add tests for:

- Known host.
- Unknown host.
- Mismatched host key.
- Non-default port.
- ProxyJump.
- FIDO key and agent authentication.

Exit criteria:

- All connection paths use the same approval rules.
- SSH config imports match `ssh -G` for supported options.
- A new target key is never silently accepted during tunnel startup.

### Workstream 7: Fix system proxy and BBR operations

#### Step 1. Create a checked command runner

Update `SystemProxyManager` so command execution returns:

- Exit status.
- Standard output.
- Standard error.

Treat nonzero status as an operation failure rather than silently continuing.

#### Step 2. Make proxy changes transactional

Apply and verify each service. If any step fails, restore all snapshots captured before the operation. Store the active service list and snapshots by connection attempt so an old connection cannot restore over a newer one.

#### Step 3. Use a structured SSH command builder for BBR

Represent SSH options, destination, and remote command separately. Render options before the destination, then append the remote command. Add unit tests for generated argument arrays rather than testing shell strings.

Exit criteria:

- Failed proxy configuration cannot leave a partial proxy state.
- BBR check and apply work with direct SSH and ControlMaster sessions.
- Error messages identify the failing layer.

### Workstream 8: Benchmark and tune HEV and the relay

Only begin this work after the supervisor and accounting changes are stable.

#### Step 1. Add configurable experimental parameters

Represent HEV settings in an internal configuration model with safe defaults:

- MTU.
- Multi-queue.
- Task stack size.
- TCP buffer size.
- Connect timeout.
- Read/write timeout.

Keep these values hidden behind an advanced setting or a benchmark configuration until validated.

#### Step 2. Run controlled comparisons

Change one variable at a time and compare:

- Single-flow throughput.
- Multi-flow throughput.
- CPU per Mbps.
- Memory per connection.
- Retransmissions and connection failures.
- DNS latency under bulk load.

#### Step 3. Add a measured high-throughput profile

If direct HEV-to-upstream routing is pursued, first add a local pool-aware dispatcher so multiple OpenSSH workers remain usable. Keep the existing Swift proxy path available for policy and diagnostic modes.

Exit criteria:

- Every selected HEV setting has a recorded baseline comparison.
- No tuning change is accepted solely because it appears faster in one test.
- High-throughput mode preserves worker balancing and failure recovery.

### Workstream 9: DNS and UDP completion

#### Step 1. Add DNS observability and resolver selection

Record resolver-specific latency and failures. Prefer a healthy low-latency resolver and fall back after a bounded number of failures. Keep the existing TTL and duplicate-query behavior.

#### Step 2. Expand DNS tests

Add fixtures for:

- NXDOMAIN.
- CNAME chains.
- Multiple answers with different TTLs.
- EDNS OPT records.
- Truncated responses.
- Malformed compression pointers.
- Resolver timeout and reconnection.

#### Step 3. Validate `udpgw`

Build an integration fixture or test VPS that runs `badvpn-udpgw`. Validate:

- IPv4 and IPv6 destinations.
- Multiple client mappings.
- Mapping expiration.
- Keepalive behavior.
- Relay reconnect.
- Payload size boundaries.

Exit criteria:

- DNS failures recover without restarting the VPN.
- UDP relay interoperability is demonstrated against the supported server.
- TCP head-of-line limitations are visible in documentation and diagnostics.

### Workstream 10: Product and operational polish

Add user-facing improvements after the lower-level behavior is stable:

- Per-worker health and throughput view.
- Connection diagnostics.
- Profile capability checks.
- Configurable reconnect and failover cooldowns.
- Log export with credentials and secrets removed.
- Separate proxy and system kill-switch controls.
- DNS and IPv6 policy controls.
- Support bundle generation.

Each feature should consume the structured metrics and supervisor state rather than parsing log strings.

## Proposed change-set sequence

The following sequence keeps each change-set reviewable and limits the number of simultaneous moving parts:

1. Add CI, release checks, and unit-test organization.
2. Add structured metrics without changing routing behavior.
3. Fix BBR argument construction and add command-builder tests.
4. Harden helper peer authorization and add helper protocol tests.
5. Centralize host-key policy and add SSH configuration tests.
6. Extract the transport supervisor with the existing reconnect behavior preserved.
7. Add proactive path-change recovery and libssh2 reconnect.
8. Add explicit proxy kill-switch flow cleanup.
9. Add and validate the helper-managed system kill switch.
10. Add flow leases and complete pool accounting.
11. Add local-forward retry and worker health scoring.
12. Add benchmark harness and HEV experimental settings.
13. Tune HEV and relay settings from benchmark results.
14. Add DNS metrics, resolver selection, and expanded fixtures.
15. Add UDP interoperability tests and document transport limits.
16. Add UI diagnostics and advanced profile controls.

Do not combine helper authorization, PF rules, and transport refactoring in one change-set. Each introduces a separate failure surface and should be independently testable.

## Rollout and rollback strategy

Use feature flags or profile-level settings for behavior that changes routing or failure semantics:

- `autoReconnect` remains enabled by default after supervisor parity is proven.
- Proxy kill switch remains opt-in until existing-flow cleanup is validated.
- System kill switch is opt-in and disabled by default until helper cleanup has been tested across crashes.
- HEV tuning values remain at the current defaults until benchmark results justify a change.
- UDP relay remains opt-in and should expose a clear “TCP-backed UDP relay” description.

Every connection attempt should carry a generation identifier. Cleanup and rollback operations must check that generation before changing shared state. This prevents an old reconnect task or helper callback from tearing down a newer connection.

For each rollout, keep the previous behavior available through the profile setting or a compile-time fallback until:

- Unit tests pass.
- macOS integration tests pass.
- A controlled benchmark shows no unacceptable regression.
- Manual connect, disconnect, sleep/wake, network switch, and helper restart checks pass.

## Acceptance criteria

The work should be considered ready when:

- `swift build` and `swift test` pass on supported macOS versions and architectures.
- Helper install, authorization, start, reconnect, stop, and uninstall are covered by integration tests.
- An unauthorized local process cannot control the root helper.
- Host-key verification is consistent across direct OpenSSH, CSSH fallback, jump hosts, and terminal sessions.
- Network changes recover within a measured target window without requiring manual disconnect/reconnect.
- The configured SSH pool capacity is maintained under worker failure.
- Local port forwards participate in worker load balancing and retry cleanly.
- The selected kill-switch mode has a documented and tested fail-open/fail-closed behavior.
- Performance changes are compared against the Phase 0 baseline with CPU, memory, throughput, latency, and failure-rate measurements.
- UDP behavior is documented with measured limitations.

## Review limitation

This proposal was produced from a read-only source review. The local environment does not contain the Swift toolchain or a macOS runtime, so `swift test` could not be executed here. No project files were changed except for this proposal document.
