# SwiftSshVPN comprehensive stability execution plan

## Remaining work after Mac round 17b (2026-12-07)

This section is the current priority list. It merges a source review of `7fcf39e` with the round 4 and round 5 Mac results ([sprint4-mac-validation.md](sprint4-mac-validation.md)). Everything after it is the historical record. The original findings and "still requiring" lists describe the `c8f67a6` baseline, and the sprint sections record what was built and tested since. Do not treat those older lists as work still undone.

### Where things stand

| Area | State | Still open |
|---|---|---|
| SSH keepalive, idle TCP | Keepalive 10 s × 3; hev read-write timeout 60 min (N11; was 10 min) | hev still uses one timeout for TCP and UDP (the app ends UDP associations itself, see DNS). The 30-minute idle test has not run |
| Recovery and failover | Local network faults (no source address, unreachable, no uplink, path changing) never count toward failover; ssh's last error line is kept. Round 5 overnight: no failover through six dark wakes | None |
| Helper | Run-owned lifecycle, shared repair budget; cleanup after a hev crash takes 0.5 s (round 4); the helper-only repair waits for confirmed protection (PR #12, seen working in round 6); the daemon keeps PF loaded through its own restart (`2a6bb07`, round 6b clean) | A daemon restart rebuilds the run instead of adopting it |
| Routes | Bulk installer (5,503 prefixes in 48 ms on the Mac); `refresh_routes` after EADDRNOTAVAIL or ENETUNREACH (round 10b: recovery in 5 to 16 s) | The gateway pin (N10, merged) still needs a soak and a wake during a download |
| DNS | Cause of the DNS-only outages found in round 4: hev's lwIP has 1,024 UDP slots, held per DNS flow for 10 min. `1dd9c4b` ends each UDP association after 30 s; round 5 had no DNS-only outage | PR #12 bounds forwarding and answers SERVFAIL (N2). Round 6: the table still filled once, after an address change with a 20 s outage. PR #13 (N4) shortens switch outages and associations. Round 7: switches that dropped the interface took 22 to 29 s and hev once reached 1,696 UDP. Round 7b, after the fixes on PR #13: switches recover in 3 to 7 s and hev peaked at 950 UDP |
| hev file limit | Raised to 10,240; round 4 saw hev at 3,096 open files | None |
| Observability | Run and episode IDs, disconnect snapshots, per-minute log budget, soak `diag` layers, hev socket counts | DNS queue depth, in-flight queries and oldest query age are not exported |
| Benchmarks | In-app benchmark and `Scripts/benchmark.py` | None: N6 measured the Full VPN path |

The TCP relay already has a high-water mark, reusable scratch buffers, bounded work per read, TCP_NODELAY and sharded traffic accounting. Do not propose those again.

### N1 — Done: Confirm on the Mac (round 5, 2026-12-04)

Round 5 on `b88a9d5` passed: no soak sample read `udp53:fail tcp53:ok`, every outage lasted one sample at a switch or a wake, no failover overnight, and Chrome connections opened after Connect stayed in the tunnel. One target was missed: hev's TCP sockets reached 1,026 twice (a full UDP table) right after network switches, though they fell back within a minute. N2 and N4 address that.

### N2 — P1: Bound the DNS forwarder and answer failures

**Implemented on PR #12 (Sprint 5).** Round 6 ([sprint5-mac-validation.md](sprint5-mac-validation.md)) saw the deadline answer SERVFAIL three times, all during network switches, and no overloads. Each query has one 5 s deadline. Failures and overloads are answered with SERVFAIL. Limits:
- 256 outstanding questions, 32 waiters per question
- 2 connections per resolver, 6 in all, 64 queries per connection

Failure causes are counted separately. The numbers are first estimates; the support bundle now reports pending questions and the oldest one's age, so round 6 can measure the real peaks.

The original findings:


In `DnsTcpPool`, the two-connection limit and the four-query scale threshold do not cap outstanding queries: once two connections exist, the least-loaded one takes any amount of work. The retry path that excludes a worker merges its new connection back into the list, so a resolver can end up with more than two connections. `pendingBeforeReady`, `inFlight` and `DnsPendingQueries` have no limits, and there is no end-to-end deadline: up to three attempts of a 3.5 s dial plus a 2.5 s query.

When forwarding fails, `dnsPending.fail` sends nothing back. Clients wait for their own timeout, then retry from new source ports. Every retry is a new hev UDP session, which is how a network change filled hev's slot table in round 4, and still fills it for under a minute in round 5.

- Add global and per-resolver limits on queries and connections, a bounded wait queue, a cap on waiters per question, and one deadline per query that covers queueing and retries. Enforce the limits across retry paths.
- Answer a valid query that runs out of time or attempts with SERVFAIL (`DnsResponseCache.buildErrorResponse`, not cached). Keep the kill switch's existing SERVFAIL behavior.
- Count cancellation, policy block, overload, resolver timeout and worker failure separately, and keep local cancellations out of resolver health scoring.

**Done when:** tests through the production pool with an injected upstream cover a slow resolver, a dead worker, floods of unique and duplicate queries, and stop/reset. Limits hold, no waiter outlives its deadline, and latency returns to normal after the load ends. Choose the numbers from measured normal peaks.

### N3 — P1: Protect the helper-only repair

**Implemented on PR #12 (Sprint 5).** Round 6 saw the repair wait for protection and hand it to the replacement. The same test found a gap in the daemon: on SIGTERM it released PF itself, and 119 packets left en0. `2a6bb07` keeps PF loaded through a daemon restart while the owning app is alive. Round 6b: the leak capture through the restart was clean, and the rules stayed loaded in every sample. Done.
- After a failed activation, the repair keeps the old helper and retries with backoff while traffic stays blocked.
- If the old run lost ownership, the replacement's start takes protection over first.
- A stale repair touches nothing.

The original finding:


In `restartTunnelHelperOnly`, a failed kill-switch activation is only logged ("system kill switch activation before repair failed"). The old helper is then stopped and replaced anyway. Every other lifecycle path already treats required protection as mandatory. Do this before any new automatic repair, such as N4.

On activation failure, keep the existing protection and helper, or enter an explicit protected error state with retry. Never infer protection from a preference or a flag.

**Done when:** tests inject activation failure, timeout and a stale owner during the repair, and show protection stays in effect and no newer run is stopped. A Mac packet capture through this path is clean.

### N4 — P2: Shorter UDP associations; DNS health check and hev changes only if outages return

**Both items below implemented on PR #13 (Sprint 6) ([sprint6-mac-validation.md](sprint6-mac-validation.md)).**
- A failed pool refresh on a local network fault retries after 2, 3 and 4 s.
- Route rebuilds may repeat after 5 s.
- Associations end after 10 s.

**Round 7 partly passed.**
- **Passed:** switches where the old workers survived recovered in about 5 s, and there was no `udp53:fail tcp53:ok` sample.
- **Still slow:** switches that dropped the interface killed the workers and took 22 to 29 s to reconnect.
  - **The helper's refresh came too early.** The VPS route it adds the moment it sees a change usually keeps a source address that is about to go away. Across rounds 6 and 7, the first SSH attempt after it failed with EADDRNOTAVAIL 31 times out of 34. After a rebuild about a second later, it worked 30 times out of 31.
  - **The reconnect loop backed off** to 8 s through instant local failures.
- **hev near full once:** it reached 1,696 UDP at the end of one such reconnect.

**Fixes on PR #13:**
- The helper adds the VPS route again about 1 s after a network change.
- Local reconnect failures retry every 2 s for 20 s.
- Associations opened while the kill switch blocks close after 2 s.

**Round 7b passed for switches.**
- Switches to the hotspot recovered in 3 to 7 s, including those that dropped the interface.
- hev peaked at 950 UDP, and there was no `udp53:fail tcp53:ok` sample.
- One switch failed because the hotspot carried HTTPS but not SSH to two VPSes for over a minute. The CSSH fallback then waited 2 minutes for a handshake. PR #13 now ends a CSSH session that has not finished its handshake within 30 s.
- Home Wi-Fi takes 10.8 s to open SSH to the VPS even without the VPN, so its 14 to 32 s recoveries are the network's.

- **Round 6 result:** after N2 the table still filled once (2,046 UDP), after a hotspot address change. Each switch stops traffic for about 20 s: fresh workers fail with "Can't assign requested address", nothing retries them for about 10 s, then the liveness probes escalate to a reconnect. Do both:
  - **Shorter outage:** retry fresh workers as soon as the helper's route rebuild completes, instead of waiting for the liveness probes. A shorter outage creates fewer sessions.
  - **Shorter associations:** cut the lifetime from 30 s to about 10 s (`Socks5Server.defaultUdpAssociationLifetime`), or end an association soon after its reply. The app cannot tell which association a datagram belongs to, because hev's ASSOCIATE request carries no address, so ending on reply needs a relay port per association.

Only if DNS-only outages return:

- A low-rate DNS probe that follows the routing policy and the pool generation. Repair the failing layer: reset DNS upstream connections for a forwarder failure, rebind DNS for a system-only failure, and repair hev only when its UDP path is shown broken. Use the existing repair budget and cooldowns. It must never fall back to direct DNS under Strict PF.
- hev changes in `vendor/hev-socks5-tunnel`:
  - more UDP slots (`MEMP_NUM_UDP_PCB` in `third-part/lwip/src/ports/include/lwipopts.h`)
  - a separate UDP read-write timeout
  `build-app.sh` rebuilds hev from the vendor tree on every Mac build, so these reach the user's build directly. CI bundles the checked-in binary, which must be rebuilt for both architectures and committed alongside the change.

### N5 — P2: DNS cache correctness

**Implemented on PR #14 (Sprint 7) ([sprint7-mac-validation.md](sprint7-mac-validation.md)). Round 8: the DNS changes worked, and only 2 of 2,270 replies needed truncation. hev reached 1,894 UDP sockets 2 s into a kill-switch window, so associations opened under the kill switch now close after 0.5 s, and new counters record what opens them.**

- TTL 0 is not cached. Negative answers use the SOA's negative TTL, capped at 5 min, or 5 s without an SOA.
- The cache and coalescing key includes RD, AD, CD, EDNS presence, DO and the EDNS options.
- Replies over the client's UDP size are sent truncated with TC set, and counted as `dnsTruncatedReplies`.

**Round 8b: N5 done (merged as `3852424`).** The new counters found a DNS retry loop under the kill switch, now N9.

The review findings that led to it:

`DnsResponseCache.store`:
- raises a zero TTL to 5 s
- keeps NXDOMAIN for a fixed 15 s
- keeps a NOERROR answer with no records (NODATA) for 300 s, because it falls back to the default TTL when there are no answers

The cache and coalescing key is the question only, so a reply is reused between queries with different CD/DO flags or EDNS buffer sizes.

- Respect TTL 0.
- Use the SOA minimum for negative answers, and cache only briefly without one.
- Either include the flags that matter in the key, or bypass the cache for queries that set them.
- Do not send a reply larger than the client's advertised UDP size.

Existing tests encode the fixed NXDOMAIN policy and need updating.

### N9 — P1: End DNS associations once answered; pace kill-switch answers

**Implemented in Sprint 8 (PR #15, merged) ([sprint8-mac-validation.md](sprint8-mac-validation.md)); passed Mac round 9.**

Round 8b's counters:
- `dnsKillSwitchAnswers` 9,210 against `udpAssociationsWhileBlocked` 9,188, and `udpNonDnsDropped` 0. Under the kill switch, each immediate SERVFAIL was followed at once by a retry from a new port, and each retry was a new hev session, about 100 a second.
- `udpAssociationsPeak` reached 865 (about 1,730 of hev's 2,046 UDP sockets). Outside the kill switch, each DNS association was still kept for its whole 10 s lifetime after its answer.

Changes:
- **A relay socket per association.** Each UDP ASSOCIATE gets its own loopback socket, named in the reply. hev connects its session's socket to it, so the server knows which association a datagram belongs to. The shared relay socket remains as a fallback.
- **End once answered.** When every DNS query on an association has its answer and nothing more arrives for 0.25 s, the server closes the control connection, which ends hev's session. hev reads a reply already queued on its socket before it notices the close, so the answer still arrives. Associations that relayed other UDP (udpgw) keep their lifetime.
- **Paced kill-switch answers.** A query that arrives while the kill switch blocks gets its SERVFAIL after 0.5 s. If the kill switch lifts meanwhile, the query is forwarded instead. Associations opened under the kill switch close after 1 s at most.
- **Counter:** `udpAssociationsEndedAfterAnswer`.

### N6 — P2: Benchmarks that can guide tuning

**Implemented on the `sprint9/benchmarks` branch ([sprint9-benchmarks.md](sprint9-benchmarks.md)): `Scripts/benchmark.py` rewritten, Multi-Queue switch removed; Mac runs bench1 and bench1b done: hev is not a bottleneck, and worker count made no consistent difference next to the network's own variation.**

The in-app benchmark uses the SOCKS server whenever one exists, so it never measures hev, utun or the system resolver. Its three sequential downloads can also reuse one connection, so they say nothing about the worker pool.

`Scripts/benchmark.py` has framing bugs. It reads SOCKS replies with single `recv` calls and a fixed reply size, so a split reply can count reply bytes as payload. It rejects a fragmented greeting, accepts an empty transfer as success, and samples its own process's CPU and memory instead of the app's, ssh's and hev's.

1. Fix the framing: read exactly, parse every reply address type, and check the payload length.
2. Measure labeled paths to one controlled target: Full VPN (system routing), SOCKS, and HTTP CONNECT. Never relax Strict PF to get a baseline.
3. Record the build, the hev hash, the profile and the network for each run. Use warm-up, 20–30 s transfers, and 1, 8 and 32 flows across 1, 2 and 4 workers. Sample the app's, ssh's and hev's CPU, memory and descriptors during the load.

Then tune one dimension at a time: worker count first, then TCP buffer, then MTU.

Facts for the buffer work:
- hev clamps the TCP buffer to `TCP_SND_BUF` (524,224) and raises the task stack to at least 20,480 plus the buffer. A smaller stack setting alone changes nothing.
- Each UDP session runs two tasks at the full stack size.

### N7 — P2: Traffic identity and drain policy

**Done: merged as #17 (`f252438`) ([sprint10-mac-validation.md](sprint10-mac-validation.md)).**
- Every dial, progress and stall path carries a `PoolWorker` (port plus generation).
- Dials in progress count as load.
- Retired workers whose flows still receive data drain for up to 15 s; workers on a dead path still close at the 0.4 s or 1.5 s grace.

Rounds 10 and 10b: retired workers on a live path drained for 1.7 and 2.5 s, and on a dead path closed at 0.5 s. The intended case, a second network taking over while the first still works, never occurred: macOS kept Wi-Fi first when a USB iPhone was plugged in. The rounds found N10 instead, and #17 also carries its first fix.

Ordinary SOCKS, DNS, HTTP CONNECT, udpgw and local-forward dials still update worker health by port alone. A late callback can therefore land on a new worker that reuses the port. Pool refresh gives retired workers at most 0.4 s to drain (1.5 s after sleep), even when their path still works.

- Carry worker identity (port and generation) through every dial, progress and stall path, and count dials in progress as load.
- Choose drain time by retirement reason: replace dead workers immediately, and let healthy ones drain for a measured, bounded time (try 5, 15 and 30 s).

### N8 — P3: Idle efficiency and UDP limits

**Done: merged as #18 (`8ea52ef`) ([sprint11-mac-validation.md](sprint11-mac-validation.md)).** Idle CPU while connected fell from about 175 to about 60 ms/s; the app itself from 87 to 3.6 ms/s.
- The udpgw queue is bounded at 1 MB (`udpRelayQueueDrops`).
- The UDP relay reads into a reused 64 KB buffer and detects oversized datagrams (`udpTruncatedDatagrams`).
- `mac-validate.sh idle` measures the idle cost.
- The watchdog is unchanged until that measurement is in.

The helper watchdog wakes every 250 ms and checks the physical network every 2 s with external commands. Measure idle CPU and wakeups before changing it.

The UDP gateway's `sendRawFrame` has no queue limit. The SOCKS UDP receive loop uses a 4,096-byte buffer and does not detect truncation. Add a queue limit and handle oversized datagrams.

### N10 — P1: The VPS route stops working without a visible network change

**Done: merged as #19 (`27c3bbf`).** What is still to show moved to N11.

**Found in rounds 10 and 10b ([sprint10-mac-validation.md](sprint10-mac-validation.md)).** Plugging an iPhone in by USB, unplugging it, and waking from sleep each made every ssh to the VPS fail with "Network is unreachable". This happened on an iPhone hotspot and on home Wi-Fi alike. The default route kept its interface, gateway and address, so neither the path monitor nor the helper saw a change. The running workers died on their next write, so downloads were cut.

**Fixed so far (#17):** ENETUNREACH now asks the helper to rebuild the VPS route, as EADDRNOTAVAIL does. Round 10b recovered in 5 to 16 s each time, where round 10 needed a manual reconnect (41 to 110 s).

**Round 12 found the cause ([sprint12-mac-validation.md](sprint12-mac-validation.md)).** Each failure followed configd flushing the gateway's ARP entry on the interface; `route get` still showed the VPS route up, but connects failed until the route was deleted and added again. Re-adding the routes at once (round 13) came too late. Every send through the gateway fails while the entry is learned again, whatever the route (round 14). An entry pinned with `arp -s` survives the flush (round 15). So the helper now pins the gateway's ARP entry while connected and removes the pin on disconnect. Round 16 found that a pin kept through an address change blocked ssh for 105 s, so every rebuild now resets it. In round 16b all 4 downloads survived the USB steps and hotspot switches recovered in 4.6 and 6.2 s. In round 17b the pin was reset each time the uplink came back, and cleanup passed; a VPS host route seen 7 s after disconnecting in round 17 did not recur.

**Before round 12:** why the route fails was open. The VPS route is an unscoped host route through the gateway (`route add -host <VPS> <gateway>`), added once and rebuilt only on a change the helper can see. The likely cause is that macOS replaces the interface's routes when it re-evaluates its services, leaving the host route pointing at a gateway route that no longer exists. Sprint 12 first records the moment on the Mac (`mac-validate.sh routewatch`: `route -n monitor`, `route get`, and the immediate result of a connect, twice a second). Then:
- If the routing table shows the host route losing its gateway or interface, have the helper watch for that, through `route -n monitor` or a cheap check every 2 s, and rebuild at once, before ssh's next write.
- If the table looks intact while connects fail, test a route that macOS maintains itself instead: bind the ssh sockets to the physical interface (IP_BOUND_IF) so they use its scoped default route, which configd re-installs on every change.

**Done when:** plugging in or unplugging a USB iPhone and a wake on the same network leave running downloads intact, or cut them for under 2 s, across 10 repetitions; the release-gate soaks still pass.

**Still to show after round 17b:** 4 of 4 downloads survived USB steps with curl output to prove it, and no worker exited at 2 more steps, so 10 repetitions are not reached. A wake on the same network during a download was not tested with the pin (the Mac changed networks on wake in round 16b), and no soak has run with it.

### N11 — P1: Release gates

**Implemented on `sprint13/release-gates` ([sprint13-mac-validation.md](sprint13-mac-validation.md)); round 18 found one more fault, and round 18b is to run.** The review of the release gates against tests and Mac results found:
- A route check that failed twice within 0.25 s during a network change ended the whole VPN (round 15). The helper now waits up to 16 s while only the VPS route is wrong.
- The helper could take its own DNS servers for the original ones. They are now kept in a journal until restored.
- The 30-minute idle gate could not pass with the 10-minute default, now 60 minutes.
- Round 18: a system command hung during a Wi-Fi switch and held the helper for 105 s. Those commands now have a time limit.

Still open:
- **A helper failure while ssh is down still disconnects with an error** (A4.4, not done in Sprint 1). Finding 1 was one way to reach it; a hev crash during a reconnect is another.
- **A Mac on one iPhone by USB and by its hotspot at once**, with USB as the first service, has the same gateway address on two interfaces. The VPS route may then never match the default route, and the helper gives up after 16 s.

- **On a very slow uplink, DNS fails before the tunnel does** (round 18, home Wi-Fi): opening a stream takes longer than the 5 s limit, so names that resolved minutes earlier fail. Answering from expired cache entries when the resolvers do not reply (RFC 8767) would help. Not started.

**Done when:** round 18b passes and the open gates below are ticked or explicitly waived.

### Defer

Do not:
- replace the SSH engine or bypass the Swift relay until profiling blames it
- raise workers, buffers or descriptor limits instead of adding admission control
- tune BBR or ciphers before measuring the path and CPU (BBR support already exists)

ProxyJump in Full VPN and Strict PF with Tailscale stay explicit, deliberate feature work. Daemon-restart adoption reduces disruption, but the current rebuild recovers in about 8 s.

### Release gates

- No DNS-only outage longer than 30 s after the uplink is usable, across the transition matrix: hotspot ↔ Wi-Fi, same-address rejoin, short and 20+ minute sleep, overnight dark wakes. Report the number of transitions and the outage durations.
- DNS, connection and retired-worker limits hold under load, and resources return to baseline afterwards.
- No failover caused only by an offline or settling network, and no restart loop.
- No protection gap in the repair and fault matrix. Disconnect restores DNS, routes and Tailscale.
- Three-hour transition soak and overnight run pass on a recorded build. When hev changes, test both architectures and record which ones ran on the Mac.

## Purpose

This document updates the stability and performance plan after the latest implementation work, through commit `c8f67a6` (`Eliminate hidden tab layout churn and redundant @Published UI updates`). It records what is now implemented, what remains risky, and the tests required before treating the VPN as release-ready.

The recent implementation has addressed much of the earlier plan. The remaining work is concentrated in ownership boundaries, stale asynchronous results, route-policy correctness, durable preference restoration, and production diagnostics. This is an implementation plan, not a claim that macOS PF, route, launchd, Tailscale, or packet behavior has been validated in this Linux review environment.

> **Revision (2026-11-30, second review).** A source review at `c8f67a6` confirmed findings F1–F8 against the code, with the severities adjusted in the table below. It also found five issues the plan did not cover (F9–F13). Three of them (aggressive SSH keepalive, hev's idle-session timeout, and the ProxyJump routing loop) are more likely to cause disconnects users notice than the lifecycle races in changesets A and B. This revision adds:
>
> - **Changeset 0**: small stability fixes, done first, with baseline measurements before and after.
> - **Changeset P**: performance work. The original plan only measured performance.
>
> It also corrects the build status: GitHub Actions CI (build, tests, and release build on macOS 15) passes on `c8f67a6` and the four commits before it.

## Executive outcome

The next implementation cycle should establish these invariants:

1. A stale client or daemon callback cannot stop a newer helper run or remove its PF protection.
2. A required kill switch cannot fail silently while the application reports a usable connection.
3. A liveness result from an old SSH pool cannot mutate a replacement pool or trigger recovery against it.
4. Remote destination failures cannot carry stale local worker-failure history into a later quarantine decision.
5. IPv6 readiness and split-tunnel verification describe the configured policy and the routes that actually exist.
6. Tailscale restoration survives crashes and preserves explicit user changes.
7. Diagnostics identify the helper run, pool generation, and recovery episode involved in a disconnect.
8. A slow upload, a short Wi-Fi gap, or an idle long-lived flow does not by itself end an SSH worker or a tunneled TCP session.
9. Every host the SSH transport actually connects to (VPS or jump host) bypasses utun and is allowed by the kill switch.

Implement the work in six changesets:

| Changeset | Priority | Scope | Completion gate |
| --- | --- | --- | --- |
| 0. Disconnect-cause quick fixes | **P0** | Keepalive, hev idle timeout, ProxyJump bypass, PF enable verification, remote-rejection reset, DNS stall attribution | Baseline taken; idle-flow, upload-saturation, and jump-host checks pass on macOS |
| A. Protected helper lifecycle | P1 | PF ownership, stale stops, daemon restart, failed enforcement | Lifecycle tests and macOS PF/restart checks pass |
| B. Generation-safe SSH recovery | P1 | Probe generations, pool consistency (B2 moved to changeset 0) | Stale-result and replacement tests pass |
| C. Route and Tailscale correctness | P2 | IPv6 readiness, durable restoration (C2 lowered to P3) | Route-policy and user-change tests pass |
| P. Performance | P2 | Fast bulk route installation, hev memory defaults, VPS tuning | Before/after numbers against the changeset 0 baseline |
| D. Diagnostics and release validation | P2 | Run IDs, disconnect metrics, flow accounting, soak testing | CI, packet checks, and extended soak pass |

Changeset 0 goes first. It is small, it targets the most likely causes of disconnects users see, and its baseline is needed to judge every later change. Changesets A and B can then be developed in parallel, but merge them only with the integration tests described below. Do not make another broad architecture rewrite.

The previous rule, "do not tune keepalive values until lifecycle guarantees are verified", is withdrawn. The current values (F9) are themselves a likely cause of worker loss. They should be moved to a conservative setting now and then tuned against measurements.

## Current implementation status

### Implemented or substantially addressed

The following earlier findings are now materially addressed in source and tests, although macOS runtime proof is still required where noted:

- SOCKS dial outcomes distinguish local worker failure, protocol failure, remote rejection, timeout, and cancellation.
- Remote SOCKS rejection no longer directly penalizes a worker or forces an alternate-worker retry.
- Pool escalation uses independent liveness probes with cooldown and a bounded recovery window.
- Dead replacement workers are filtered, and an empty replacement pool is rejected.
- Worker readiness is checked during launch, including launch-time process exits.
- Helper lifecycle mutations are serialized through a dedicated queue.
- Run-scoped stop ownership and `preserveKillSwitch` are represented in the helper protocol.
- Helper socket timeouts distinguish command timeout from server-close behavior.
- PF command input uses temporary-file stdin and concurrent output draining, avoiding the large-input pipe deadlock.
- PF rules use `no state`, reducing disruption to established SSH and utun flows.
- PF rules bind to the concrete live `utunN` interface instead of a literal interface name.
- Large bypass lists use PF tables.
- Stalled post-CONNECT workers are deprioritized or quarantined, and DNS retry rotates away from the failed worker/port.
- Website HTTPS-over-SOCKS5 diagnostics have bounded concurrency and clearer CFNetwork error `310` handling.
- Recommended, China split-tunnel, strict kill-switch, and system-proxy presets plus conflict warnings are available.
- Installer behavior covers missing binaries, stuck launchd jobs, successful installation, and optional `launchctl enable` failure.
- Repeated identical connection counters, byte counters, runtime snapshots, and event snapshots no longer publish redundant `@Published` updates.
- Idle zero-throughput samples stop appending after the series is already flat, reducing redraw and allocation churn while preserving active-traffic samples and the sample cap.
- The browser tab remains mounted across tab switches so its `WKWebView` session is preserved, while stateless log and diagnostics panels no longer incur hidden AppKit layout work.
- `bash -n` and source-level whitespace checks pass for the reviewed changes.

### Still requiring implementation or proof

- PF ownership is not durably reconciled across helper restart, and required PF activation can still be logged and ignored.
- A nil-ID client stop can still be interpreted as an unscoped stop by the helper.
- Liveness probes do not validate pool epoch or worker generation before mutating health.
- A remote rejection does not clear all stale local worker-failure state.
- IPv6 readiness can accept one route when both split routes are required, and it has a false-success path when IPv6 routes are absent.
- Tailscale restoration journal cleanup can still depend on in-memory ownership flags.
- Helper run IDs, authoritative disconnect increments, and retired-worker flow accounting are incomplete.
- The new conditional mounting of `PortForwardsView` can reset its local form state when the user changes tabs; this needs either state hoisting or an explicit UX decision and test.
- The five-second SSH keepalive interval with count two is likely too aggressive (see F9). Move it to a conservative value now (changeset 0), then measure.
- hev's `read-write-timeout` (120 s by default) probably closes idle tunneled TCP sessions (F10).
- ProxyJump profiles do not bypass or allow the jump host in Full VPN mode (F11).
- A PF enable that fails or prints no token is still recorded as an active kill switch (F12).
- A single slow DNS-over-TCP answer is recorded as a stall against the SSH worker (F13).
- Bypass-route installation spawns one `route` process per CIDR (5,499 entries in `china_ipv4.txt`), which is slow for the China preset (P1).
- Swift compilation and unit tests **do** pass in GitHub Actions CI (macOS 15) through `c8f67a6`. macOS networking, PF, launchd, and packet-level runtime tests have still not been run.

## Findings driving the plan

### Verification of F1–F8 at `c8f67a6`

| Finding | Confirmed in code | Revised severity | Evidence |
| --- | --- | --- | --- |
| F1 Helper restart / PF failure fails open | Yes | **High** | `SwiftSshVPNHelper/main.swift:141` flushes the anchor unconditionally at startup; `:644` SIGTERM handler calls `stopActive()` outside `lifecycleQueue`; `VPNManager.swift:1197` only logs `setSystemKillSwitch` failure |
| F2 Stale nil-ID stop | Yes, and wider | Medium | Also, the `killswitch` command with `block == false` (`main.swift:611`) disables PF with no owner check at all |
| F3 Probe not generation-aware | Yes | Medium (rare) | `verifyPoolLivenessAndEscalateIfDead` (`VPNManager.swift:1322`) keeps the `OpenSshPortPool` instance, but escalation reuses that instance via `replaceAll(ports: [])`, so the instance alone does not identify a generation |
| F4 Stale failure history after remote rejection | Yes | Low–medium | `Socks5Dialer.swift:264` resets only `consecutiveTimeouts` |
| F5 IPv6 readiness false result | Yes | Medium | `vpn-helper.sh:768-769` share one `ROUTES6_ADDED` flag; `:479` substitutes `UTUN_IF` when no IPv6 route was added |
| F5 (bypass-aware probes) | Technically yes | **Low** | The first probe candidate is `198.51.100.1` (TEST-NET-3), which no preset bypasses; only a user-entered bypass covering it triggers the false failure |
| F6 Tailscale journal durability | Yes | Medium (Tailscale users only) | `clear_tailscale_state_if_idle` (`vpn-helper.sh:195`) deletes the journal based on in-memory flags |
| F7 Diagnostics incomplete | Yes | Low | `VPNManager.swift:3168` passes `helperRunId: nil`; `incrementDisconnects()` has no production caller |
| F8 Port Forward draft state | Yes | Low (UX) | Doesn't affect stability |

### F9 — SSH keepalive settings likely cause false worker deaths

`OpenSshTunnelProcess.swift:57-58` passes `ServerAliveInterval=5` and `ServerAliveCountMax=2`, so ssh exits after roughly 10–15 s without a keepalive reply. Keepalive requests travel inside the SSH stream, behind any data already queued in the socket send buffer. During a saturating upload on a slow or bufferbloated uplink (e.g. several MB queued at a few Mbit/s), during a Wi-Fi roam, or after a brief radio sleep, a reply can easily take longer than that. The worker then exits, and every flow on it breaks. The application already has its own liveness probes, stall detection, and network-change refresh, so ssh's keepalive does not also need to fire this quickly.

### F10 — hev likely closes idle tunneled TCP sessions after two minutes

`HevTunnelConfig.readWriteTimeoutMs` defaults to 120 000 ms (`HelperProtocol.swift:38`). In the vendored hev-socks5-tunnel 2.9.3, the read/write timeout applies to the whole data-copy (splice) phase of each session (`vendor/hev-socks5-tunnel/src/hev-socks5-session.c:42`). A tunneled TCP connection with no traffic in either direction for 120 s is therefore likely to be closed locally, even though both endpoints still consider it open. Idle SSH sessions, websockets, database connections, IMAP IDLE, and similar long-lived flows would see this as the VPN dropping them. **Confirm on macOS** with an idle interactive `ssh` session through Full VPN.

### F11 — ProxyJump profiles likely create a routing loop in Full VPN mode

With `-J`, ssh's TCP connection goes to the jump host, not to the target VPS. The helper's bypass host route, the PF `pass out … to <VPS> port <sshPort>` rule, and route verification cover only the resolved target IP. `vpn-helper.sh` and `HelperProtocol.swift` have no jump-host handling. Once the `0/1` and `128/1` routes are installed, packets to the jump host are routed into utun and back through the same SSH tunnel. With the system kill switch on, PF also blocks them. Recovery would fail for the same reason. **Confirm on macOS** with a jump-host profile.

### F12 — A failed PF enable can still be recorded as an active kill switch

In `HelperDaemonState.enableSystemKillSwitch` (`main.swift:105-116`), when `pfctl -E` fails or its output has no parseable token, the code still sets `pfKillSwitchActive = true` and returns success. The anchor rules may then be loaded while PF is disabled, so nothing is blocked. A missing token also means the PF enable reference can never be released with `-X`.

### F13 — DNS-over-TCP slowness is recorded as an SSH worker stall

`DnsTcpConnection` records `pool.recordPostConnectStall(on:)` when one in-flight query gets no upstream bytes for 2.5 s (`Socks5Server.swift:1088-1091`). On a 200 ms+ lossy path, or when a resolver is slow on an uncached name, this is a resolver delay, not proof the worker is broken. Those stalls feed quarantine (`isQuarantinedLocked`) and `areAllWorkersSuspectingBlackhole`, which can cause pool escalation and whole-pool reconnects that were not needed.

### F1 — Helper restart and PF failure can still fail open

`HelperDaemonState.cleanupOrphanedKillSwitchAtStartup()` still flushes the managed PF anchor and removes token state at startup without a persisted active-run/process ownership journal. A launchd restart can therefore remove protection from a still-live session.

The SIGTERM handler calls `stopActive()` outside the lifecycle queue, so shutdown can interleave with start, stop, or kill-switch mutation. In addition, `VPNManager.setProxyKillSwitchBlocking` and helper-repair paths log PF activation errors and continue. When a configured system kill switch is required, that failure must be a protected recovery failure, not an advisory warning.

### F2 — A stale nil-ID stop can affect a newer run

`TunnelHelperClient.stop()` can send a stop request with a nil run ID. The helper ownership predicate currently permits nil requested identity to stop whichever run is active. A delayed old client request can therefore stop a newer run.

Existing tests cover mismatched nonempty run IDs but do not exercise a delayed nil-ID request against the actual daemon lifecycle.

### F3 — Liveness probes are not pool-generation aware

`verifyPoolLivenessAndEscalateIfDead` validates the connection attempt, but not the supervisor pool epoch, pool instance, or worker registration generation. A refresh can replace workers while an old probe is awaiting a SOCKS result. The old probe can then record health on a replacement worker or escalate the replacement pool.

### F4 — Remote rejection leaves stale local failure history

The remote-rejection branch increments a diagnostic counter and avoids direct quarantine, but it does not clear `consecutiveFailures`, `lastFailureAt`, or `consecutiveStalls`. A worker with old local failures can therefore be quarantined after an isolated later transport failure.

### F5 — IPv6 and bypass verification can report a false result

The shell helper uses one `ROUTES6_ADDED` flag for both `::/1` and `8000::/1`. If either route succeeds, the verifier can treat IPv6 as ready. If neither succeeds, the verifier can assign the expected utun interface instead of failing or reporting IPv6 as disabled.

The fixed IPv4 verification addresses also do not consult configured bypass CIDRs, so an intentional physical-interface route can be reported as a failure.

### F6 — Tailscale restoration ownership is not fully durable

`clear_tailscale_state_if_idle` can remove the persisted journal based on in-memory `TAILSCALE_*_MANAGED` flags. After a crash or partial initialization, those flags may be zero while a restoration obligation remains. The journal also lacks a version, run owner, and explicit record of the application-applied state needed to distinguish a user change from an application pause.

### F7 — Diagnostics do not yet identify the complete recovery episode

`ConnectionEvent.helperRunId` is still populated with `nil` in production event creation. `RuntimeMetricsCollector.incrementDisconnects()` has no authoritative production caller. Pool-refresh drain still uses manager-wide `activeConnections` rather than flow leases owned by retired workers.

### F8 — UI churn optimization needs state-retention validation

Commit `c8f67a6` correctly removes redundant `@Published` assignments and suppresses repeated idle throughput samples. It also keeps the browser mounted, which preserves the expensive `WKWebView` session.

The other panels are now conditionally mounted. `PortForwardsView` owns its input fields as local `@State`, so switching away from the tab can discard an unfinished local-port, remote-host, or remote-port entry. The implementation should either hoist draft state into `MainView`/a dedicated model or document that drafts are intentionally discarded. Add a UI test for tab switching before calling this behavior complete.

## Change set 0 — Disconnect-cause quick fixes (do first)

Each item is small and self-contained. Take the baseline in 0.0 before merging any of them so the effect can be measured.

### 0.0 Baseline measurement

Before any change, record on a real Mac with a test VPS:

- Time to a usable SOCKS listener, and time to usable Full VPN routing.
- Worker exits and whole-pool reconnects per hour during: idle; a saturating upload (e.g. `iperf3 -R` or a large `scp` upstream); browsing; sleep/wake.
- Whether an idle interactive `ssh` session through Full VPN survives 5, 10, and 30 minutes.
- Throughput of one long transfer and of 8 parallel transfers.
- Resident memory with about 300 concurrent browser connections.
- Connect time and Wi-Fi→Ethernet switch time with the China bypass preset on and off.

Store the results in `docs/` with the commit hash.

### 0.1 Conservative SSH keepalive (F9)

**Status (2026-12-01):** implemented on `fix/sprint0-stability`. Default 10 s × 3; profile settings `sshKeepaliveIntervalSeconds` (3–60) and `sshKeepaliveCountMax` (1–10) in Recovery & Advanced Tuning. Field acceptance test still to run.

Files: `Sources/SwiftSshVPN/SSH/OpenSshTunnelProcess.swift`, `Sources/SwiftSshVPN/Model/VPNProfile.swift`

1. Change the default to `ServerAliveInterval=10` and `ServerAliveCountMax=3` (about 30 s).
2. Make both values profile settings within bounded ranges, so users on lossy links can adjust them.
3. Rely on the existing application liveness probes and network-change refresh for faster detection.

Acceptance: during a saturating upload on a throttled uplink (for example 2 Mbit/s with Network Link Conditioner), worker exits are zero over 10 minutes. A real VPS outage is still detected within about 30–40 s.

### 0.2 Stop hev from closing idle sessions (F10)

**Status (2026-12-01):** F10 confirmed on macOS: an idle `ssh` session (client keepalives off) through Full VPN was reset after about 3 minutes. Implemented on `fix/sprint0-stability`: the default is now 10 minutes and the clamp is raised to 60 minutes. Profiles still carrying the old 120 s default are migrated on load, and the setting is in the profile editor's HEV tuning section. The same hev timer closes idle UDP (DNS) sessions, so the default was not raised to 30+ minutes. The app now raises its open-file soft limit from 256 to up to 10,240. Acceptance is therefore 10 minutes by default and 30 minutes with the setting raised. Before raising the default further, measure open UDP sessions in hev during browsing.

**Verified on macOS (2026-12-01):** with the new build, an idle `ssh` session through Full VPN (client keepalives off, path confirmed on `utun12`) survived 8 minutes. Before the fix it was reset at about 3 minutes. After about 10 minutes of browsing, hev held 113 UDP sockets with the 10-minute timeout, well within limits. A 30-minute default would be expected to hold roughly 300–350.

Files: `Sources/HelperAuthorization/HelperProtocol.swift`, `Sources/SwiftSshVPN/Resources/vpn-helper.sh`

1. First confirm the behavior: an idle `ssh` session through Full VPN is closed after about 120 s with the current default.
2. If confirmed, raise the `readWriteTimeoutMs` default to the current clamp maximum (600 000). Consider raising the clamp (e.g. to 3 600 000) so long-idle flows rely on the endpoints' own keepalives.
3. Keep `connectTimeoutMs` separate; it only governs connection setup.

Acceptance: an idle `ssh` session and an idle websocket survive 30 minutes through Full VPN.

### 0.3 Jump-host bypass and kill-switch allowance (F11)

**Status (2026-12-01):** deferred. The owner does not use ProxyJump, so F11 is a documented limitation until someone does.

Files: `Sources/SwiftSshVPN/App/VPNManager.swift`, `Sources/HelperAuthorization/HelperProtocol.swift`, `Sources/SwiftSshVPNHelper/main.swift`, `Sources/SwiftSshVPN/Resources/vpn-helper.sh`

1. When `proxyJump` is set, resolve the first jump host, using `ssh -G` so `~/.ssh/config` aliases, `HostName`, and `Port` apply. Pass its IP and port to the helper as an extra transport endpoint.
2. The helper adds a bypass host route and a PF `pass out` rule for each transport endpoint, the same way it does for the VPS. Route verification checks each one.
3. If resolution fails, refuse to start Full VPN for that profile with an actionable error, rather than starting a tunnel that loops.
4. Re-apply the endpoint routes on network change, as is already done for the VPS route.

Acceptance: a jump-host profile reaches a connected Full VPN state, survives a Wi-Fi switch, and keeps working with the system kill switch on. A packet capture shows the jump-host connection leaving on the physical interface.

### 0.4 Verify PF is actually enabled (F12)

**Status (2026-12-01):** items 1–2 implemented on `fix/sprint0-stability` (`PfKillSwitchPolicy.evaluateEnable`). A failed enable now fails helper `start`. Item 3 waits for A4: the app's `setProxyKillSwitchBlocking` still only logs a `killswitch` error.

File: `Sources/SwiftSshVPNHelper/main.swift`

1. Check the exit status of `pfctl -E`. If it fails, return an error and do not set `pfKillSwitchActive`.
2. If no token can be parsed, confirm with `pfctl -s info` that the status is `Enabled`. If it isn't, return an error.
3. Feed this error into the A4 protected-failure path.

Acceptance: a simulated `pfctl -E` failure produces no connected state with the system kill switch on.

### 0.5 Reset stale failure history on remote rejection (F4, formerly B2)

**Status (2026-12-01):** implemented with tests on `fix/sprint0-stability`.

File: `Sources/SwiftSshVPN/Proxy/Socks5Dialer.swift`

On `.remoteRejection`, also clear `consecutiveFailures`, `consecutiveStalls`, and `lastFailureAt`, and keep incrementing the cumulative `remoteRejections` counter. Use B2's acceptance tests.

### 0.6 Stop DNS slowness from counting against workers (F13)

**Status (2026-12-01):** items 1–2 implemented on `fix/sprint0-stability` (`OpenSshPortPool.recordDnsStall`). The corroborating signal is an unresolved TCP stall or dial timeout on the same worker. Item 3 (4 s timeout) not done.

File: `Sources/SwiftSshVPN/Proxy/Socks5Server.swift`

1. Do not call `recordPostConnectStall` from the DNS-over-TCP timeout path. Record a separate DNS-stall metric instead.
2. Count a worker as suspect only if a second, independent signal agrees (a TCP flow stall on the same worker, or a failed liveness probe).
3. Optionally raise the per-query timeout to about 4 s on high-RTT links, keeping resolver failover.

Acceptance: injecting 3 s resolver delays for 5 minutes causes no worker quarantine and no pool escalation.

## Change set A — Protected helper lifecycle

### A1. Make client mutation ownership mandatory

Files:

- `Sources/SwiftSshVPN/Proxy/TunnelHelperClient.swift`
- `Sources/HelperAuthorization/HelperProtocol.swift`
- `Sources/SwiftSshVPNHelper/main.swift`

Implementation:

1. Require a nonempty run ID for client-originated `stop` requests.
2. If `TunnelHelperClient` has no run ID, do not send a nil-ID stop. Cancel only the local monitor and return a typed no-active-owner result.
3. Reserve an unscoped stop for an explicit daemon-shutdown/admin path that a normal app client cannot issue.
4. Apply the same owner check to kill-switch disable operations. Today the `killswitch` command with `block == false` (`main.swift:611`) disables PF with no run-ID check at all; it must require the owning run ID.
5. Return a distinct stale/superseded response so the caller can distinguish an ownership mismatch from a helper failure.

Acceptance tests:

- A delayed stop with run ID A cannot stop active run B.
- A delayed stop with no run ID cannot stop active run B.
- A delayed old stop cannot clear PF state belonging to a successor run.
- The current run can disconnect and release only its own PF state.

### A2. Serialize all helper shutdown paths

Implementation:

1. Route SIGTERM handling through the lifecycle queue or lifecycle actor.
2. Make shutdown mutually exclusive with start, stop, and kill-switch mutation.
3. Keep read-only polling outside the mutation queue where possible, but return the run identity observed by each response.
4. Make repeated stop and shutdown operations idempotent.

Acceptance tests:

- SIGTERM concurrent with start leaves one final owner and no interleaved PF cleanup.
- SIGTERM concurrent with stop does not double-remove anchors or tokens.
- Repeated stop requests do not affect a successor run.

### A3. Reconcile PF ownership before clearing state

Implementation:

1. Persist active run ID, helper process identity, control directory, and PF ownership token in a root-owned journal.
2. At daemon startup, inspect journal and process/control-directory state before flushing the anchor.
3. If the previous run is alive, preserve or reconcile its protection.
4. If it is definitely dead, clear only the application-owned anchor and token, then remove the journal.
5. Make cleanup idempotent and verify the postcondition where practical.

Acceptance tests:

- Restarting the daemon with a live VPN process does not remove protection.
- Restarting after a crashed VPN process removes stale application-owned protection.
- A missing or malformed journal fails closed when a configured kill switch is active.
- Unrelated PF anchors are untouched.

### A4. Treat required PF failure as a hard protected-recovery failure

Implementation:

1. If `systemKillSwitch` is enabled and PF activation fails, do not publish connected state or continue ordinary repair.
2. Keep proxy-level blocking active while reporting a protected recovery/error state.
3. During helper repair, confirm successor PF protection before tearing down the old protected run.
4. If PF cannot be confirmed, retain the old protected run where possible or stop traffic and report an actionable error.
5. Treat `preserveKillSwitch` as ownership transfer, not permission to ignore failed activation.
6. Make `VPNManager.setProxyKillSwitchBlocking` (`VPNManager.swift:1180-1201`) wait for the helper's result and act on a failure. It currently runs as a detached task that only logs the error.
7. Build on 0.4: a PF "enable" is confirmed only by a successful `pfctl -E` plus PF status `Enabled`.

Acceptance tests:

- PF enable failure during startup produces no connected state.
- Anchor-load failure during repair leaves protection active and traffic blocked.
- A successor takes ownership only after PF confirmation.
- Manual disconnect explicitly releases application-owned protection.

## Change set B — Generation-safe SSH recovery

### B1. Add generation tokens to liveness probes

Files:

- `Sources/SwiftSshVPN/App/VPNManager.swift`
- `Sources/SwiftSshVPN/Proxy/Socks5Dialer.swift`
- `Sources/SwiftSshVPN/App/TunnelSupervisor.swift`

Implementation:

1. Capture attempt ID, supervisor pool epoch, pool object/generation, and selected worker generation when a probe begins.
2. Before recording success/failure or escalating, require all captured identities to match the current session.
3. Suppress health mutation and recovery when a probe is stale, while recording a structured stale-probe event.
4. Provide a generation-aware pool health API so a reused port cannot receive an old result.
5. Invalidate or cancel probes on replacement, disconnect, and reconnect.

Acceptance tests:

- Replace a pool while a probe is in flight, complete the old probe with failure, and verify that the new pool is unchanged.
- Reuse the same loopback port across generations and verify old results are ignored.
- Disconnect while a probe awaits a result; no reconnect or health mutation occurs.
- A current probe still escalates a genuinely dead current pool.

### B2. Reset stale worker health after remote rejection

> Moved to changeset 0 (item 0.5) because it is a one-line change. The specification and tests below still apply.

Implementation:

1. On `.remoteRejection`, clear `consecutiveFailures`, `lastFailureAt`, and the active consecutive stall state.
2. Keep cumulative `remoteRejections` for diagnosis without using it as an immediate quarantine trigger.
3. Clear the consecutive timeout streak when a worker successfully completes the SOCKS transaction, according to the documented health policy.
4. Keep cumulative totals separate from active quarantine signals.

Acceptance tests:

- Local failure → remote rejection → local failure does not quarantine after the second local failure.
- Timeout → remote rejection → timeout does not use stale timeout history to infer a blackhole.
- Repeated remote rejections alone never quarantine a worker.

### B3. Keep supervisor and proxy pool as one committed state

Implementation:

1. Update supervisor registrations and proxy ports from the same accepted worker list.
2. Reject a replacement without mutating the existing live pool when all candidates are dead.
3. Register respawned workers before publishing them, or use one coordinator method that performs both operations.
4. Remove a proxy port after process exit only when the exiting generation still owns that port.
5. Use per-worker flow leases for retired-worker draining rather than manager-wide connection counts.

Acceptance tests:

- A worker exiting between readiness and insertion is not published.
- An all-dead refresh preserves the old pool.
- A reused port cannot be removed by a late exit from the old generation.
- Supervisor ports and proxy-pool ports match after every deterministic lifecycle transition.

## Change set C — Route and Tailscale correctness

### C1. Make IPv6 readiness reflect policy and actual route installation

Files:

- `Sources/SwiftSshVPN/Resources/vpn-helper.sh`
- Route/helper tests

Implementation:

1. Derive the effective IPv6 requirement from `IPV6_TCP_ENABLED`.
2. Track `::/1` and `8000::/1` independently.
3. Require both routes and a successful IPv6 route lookup when IPv6 is enabled.
4. When IPv6 is intentionally disabled, report it as disabled instead of assigning utun as a substitute success.
5. Include both route states and the observed interface in readiness diagnostics.

Acceptance tests:

- Both IPv6 routes succeed: readiness can pass.
- Either route fails while IPv6 is enabled: readiness fails.
- IPv6 is disabled: readiness does not require IPv6 routing.
- IPv6 lookup resolves to the physical interface: readiness fails.

### C2. Make route probes bypass-aware

> Lowered to **P3**. The first probe address is `198.51.100.1` (TEST-NET-3), which no preset bypasses, so the false failure needs a user-entered bypass that covers it. The minimal fix is to skip any candidate that falls inside the effective bypass list. The full target-selection redesign below can wait.

Implementation:

1. Build verification targets from effective proxy and bypass CIDRs.
2. Select a representative utun-routed target and, when configured, a representative physical-interface bypass target.
3. Do not use a fixed address that is explicitly bypassed as a required utun target.
4. Report target, expected policy, observed interface, and route result.
5. Verify route selection independently of endpoint availability.

Acceptance tests:

- A configured bypass target is accepted on the physical interface.
- A representative non-bypass target resolves to utun.
- The VPS SSH endpoint resolves to the physical interface.
- Missing or ambiguous route output fails readiness with a useful diagnostic.

### C3. Finish durable Tailscale ownership

Implementation:

1. Treat persisted journal data as authoritative recovery input when memory flags are absent.
2. Never delete a journal merely because in-memory managed flags are zero.
3. Persist journal version, owner run ID, original state, application-applied state, and expected temporary state.
4. Preserve a user-selected different exit node or explicit disablement.
5. Restore only when observed state still matches the application’s temporary mutation.
6. Retain and retry the journal on CLI timeout or failure.
7. Apply the same ownership rules to MagicDNS.

Acceptance tests:

- A crash after pausing an exit node restores it only when the change remains application-owned.
- A user-selected different exit node is preserved.
- A user-disabled exit node is not restored.
- CLI timeout leaves a recoverable journal and remains bounded.
- A new run reconciles an old journal without overwriting user state.

## Change set P — Performance

The plan previously had no performance changes, only measurement. These items use the changeset 0 baseline and should each show a measured gain or be reverted.

### P1. Install bypass routes in one process

Problem: `apply_bypass_cidrs` and `remove_bypass_cidrs` (`vpn-helper.sh:492-544`) start one `/sbin/route` process per CIDR (`xargs -P 8 -n 1`). With the China preset that is about 5,500 process launches at connect time, and again (remove plus re-add) on every network switch. This likely adds seconds to connect and to Wi-Fi/Ethernet changes.

Implementation:

1. Add a small root-side route installer, either as a subcommand of `SwiftSshVPNHelper` or a tiny bundled tool. It reads a CIDR file and adds or deletes routes through one `PF_ROUTE` routing socket (`RTM_ADD` / `RTM_DELETE`) in a single process.
2. When building the bundle, merge adjacent and overlapping prefixes in `china_ipv4.txt` to shrink the route count.
3. On network switch, if only the gateway changed, update existing routes with `RTM_CHANGE` instead of deleting and re-adding them.
4. Keep the per-route shell path as a fallback if the installer fails, and log which path was used.

Acceptance: connect time with the China preset, and network-switch time, drop to within a few hundred milliseconds of the no-bypass case. Route counts match the input set, and cleanup removes all of them.

### P2. Measure hev's per-session memory settings

`HevTunnelConfig` defaults to `taskStackSize = 606 208` and `tcpBufferSize = 524 288` (`HelperProtocol.swift:35-36`); hev's own defaults are about 84 KB and 64 KB. With hundreds of concurrent sessions this is a lot of memory.

1. Measure resident memory and throughput at 64 KB, 128 KB, and 256 KB buffers, and at smaller stack sizes. Check that the lwIP fixes in the vendored copy still hold at smaller stacks.
2. Keep the smallest values that give no measurable throughput loss, and document why.

### P3. Server-side TCP tuning

The local tunnel ends TCP on the Mac, so the SSH TCP connection is the only link that sees loss, and its congestion control sets throughput on long or lossy routes.

1. Verify that the existing BBR helper command (see commit `4ea7af1`) is offered in the UI, applies `net.core.default_qdisc=fq` and `net.ipv4.tcp_congestion_control=bbr`, and reports the resulting state.
2. Document the recommended `tcp_rmem` / `tcp_wmem` maximums for high-latency paths.

Acceptance: before/after throughput on a long-RTT test path is recorded.

### P4. Optional: bypass the Swift relay for TCP

Keep this deferred until P1–P3 and changesets A–C are done. A "max throughput" mode could point hev's TCP traffic directly at an OpenSSH `-D` port and keep DNS on a local resolver. It removes one loopback hop and one copy, but loses the app's per-flow accounting, the multi-worker balancing, and the kill-switch gating in the Swift relay. Only pursue it if measurements show the relay is a bottleneck.

## Change set D — Diagnostics and release validation

### D1. Correlate helper events and recovery episodes

Implementation:

1. Expose the active helper run ID through a synchronized read-only client property.
2. Populate `ConnectionEvent.helperRunId` for helper, PF, route, heartbeat, and recovery events.
3. Add a recovery episode ID for one coordinated repair.
4. Increment disconnect metrics once at the authoritative state transition.
5. Record stale callback/probe suppression as structured events.
6. Include helper run ID, pool epoch, worker generations, escalation budget, and PF ownership status in support bundles without secrets.

Acceptance tests:

- Start, heartbeat loss, repair, and stop correlate to the correct helper run.
- A stale callback shows its old identity and its suppression.
- Repeated callbacks increment one disconnect transition only once.
- Support bundles contain identifiers but no credentials, tokens, or private keys.

### D2. Use per-worker flow leases for drain accounting

Implementation:

1. Attach a lease to the selected worker for SOCKS, HTTP, DNS, UDP, and forwarding flows.
2. Count only leases belonging to retired workers.
3. Close or migrate retired-worker flows according to each transport’s supported behavior.
4. Use the retired-flow count for drain decisions and metrics, not manager-wide `activeConnections`.

Acceptance tests:

- An unrelated active flow does not delay retirement of an idle worker.
- A flow on a retired worker is counted and handled according to policy.
- HTTP, DNS, UDP, and forwarding paths release leases on close and error.

### D3. Validate website diagnostics without turning them into benchmarks

Keep the new website checks scoped to connectivity diagnosis. They should distinguish VPN transport failures from DNS, TLS, redirect, and site-specific HTTP errors.

Follow-up work:

1. Report DNS, TCP/TLS, and HTTP stages separately where practical.
2. Use a bounded small `GET` fallback for sites that reject `HEAD`, or report the rejection explicitly.
3. Keep redirects disabled or report redirect status clearly.
4. Add a deterministic local test server for status, redirect, and timeout behavior.

### D4. Validate UI redraw and tab-state behavior

Implementation:

1. Keep the equality guards around counters, runtime snapshots, event snapshots, and flat zero-throughput samples.
2. Confirm that a nonzero sample, a transition back to zero, and the bounded sample window still update exactly as intended.
3. Preserve `WKWebView` state across Browser tab switches.
4. Decide whether Port Forward drafts should survive tab switches. If yes, hoist `localPort`, `remoteHost`, and `remotePort` out of `PortForwardsView`; if no, show the behavior clearly and test it.
5. Exercise profile changes and connect/disconnect transitions while switching tabs to ensure conditional mounting does not duplicate listeners or lose active forward state.

Acceptance tests:

- Repeated identical idle metrics do not trigger new published values or sample entries.
- Active throughput and recovery to idle still produce the expected samples.
- Browser navigation/session state survives switching among all detail tabs.
- Port Forward draft state either survives a tab switch or is deliberately reset with documented behavior.
- Active port forwards remain synchronized with `VPNManager.activeForwardIds` after tab switches.

## Testing and validation strategy

### Unit and deterministic tests

Add tests for:

- Mandatory run-ID mutation rules and nil-ID rejection.
- SIGTERM/lifecycle queue ordering through an injectable coordinator.
- PF activation failure and protected replacement policy.
- Pool epoch capture and stale liveness-result suppression.
- Worker health reset after remote rejection.
- IPv6 route-state matrix and bypass-aware target selection.
- Tailscale journal transitions and explicit user preference changes.
- Helper run-ID propagation and one-time disconnect counting.
- Per-worker flow-lease draining.

Tests must exercise production coordinators or injected implementations used by production. Predicate-only tests and disconnected mocks are insufficient for lifecycle races.

### macOS integration tests

Run on supported macOS versions with controlled profiles and a test VPS:

| Scenario | Expected result |
| --- | --- |
| Helper daemon restart while VPN is active | PF protection and ownership are reconciled safely |
| PF activation failure during startup | No connected state; traffic remains blocked when configured |
| HEV failure during protected repair | No unintended physical-interface egress |
| Delayed nil-ID stop after successor start | Successor remains active |
| Probe completes after pool refresh | Old result is ignored |
| Repeated destination refusals with healthy streams | No whole-pool reconnect |
| All workers genuinely blackholed | Bounded probe and reconnect; budget works |
| Wi-Fi/Ethernet switch and sleep/wake | Routes and SSH workers recover without overlap |
| IPv6 enabled with missing route | Startup fails or remains protected, never reports ready |
| Configured bypass route | Verification accepts intended physical route |
| Tailscale exit-node change during VPN | The exit node you picked while connected is kept |
| Tailscale CLI unavailable during cleanup | Cleanup is bounded and journal remains recoverable |
| Website diagnostic through SOCKS5 | Reachability and HTTP policy errors are distinguished |

### Packet and route validation

Use `route -n get`, `netstat -rn`, packet capture, and controlled endpoints to verify:

- VPS SSH packets bypass utun.
- Required IPv4 and IPv6 traffic uses utun.
- Configured bypass traffic uses the physical interface.
- DNS follows the configured policy.
- No traffic escapes while the system kill switch is engaged during recovery.
- Cleanup restores pre-session DNS and route state.

Do not treat a successful command exit code or UI state as packet-level proof.

## Performance validation

Take the reproducible baseline in changeset 0 (item 0.0) **before** any further changes, then re-measure after changeset 0, after changeset P, and after changesets A–C:

- SSH connection success rate and time to usable SOCKS listener.
- Time to usable full-VPN routing.
- Recovery latency after worker loss.
- Whole-pool reconnect count and SSH launch count.
- Interrupted streams during refresh.
- Website DNS/TCP/TLS/HTTP latency.
- Long-lived transfer throughput.
- CPU and memory use.
- UDP and port-forwarding success rate.

Use idle sessions, many short connections, long transfers, DNS-heavy traffic, IPv4-only and IPv6 traffic, network switching, sleep/wake, and Tailscale enabled/disabled. Also include:

- A saturating upload on a throttled uplink, to check keepalive false positives (F9).
- An idle long-lived TCP session of at least 30 minutes (F10).
- A jump-host profile (F11).
- Injected resolver latency (F13).
- Connect and network-switch time with the China preset (P1).

The keepalive is moved to a conservative 10 s × 3 in changeset 0. Tune it further only against these measurements.

Website diagnostics should remain bounded and must not be used as throughput benchmarks.

## Release gates

Reviewed in Sprint 13 (2026-12-07). A ticked gate names its evidence; an open one says what is missing.

- [ ] Baseline and post-change measurements are recorded in `docs/` with commit hashes (benchmarks are in [sprint9-benchmarks.md](sprint9-benchmarks.md); the baseline before Sprint 0 was never recorded, so this can only be waived).
- [ ] Worker exits during a saturating throttled upload are zero over 10 minutes (round 18, `mac-validate.sh upload`).
- [ ] An idle tunneled TCP session survives 30 minutes in Full VPN (round 18, `mac-validate.sh idletcp`).
- [ ] Jump-host profiles bypass utun and pass the kill switch for every transport endpoint (deferred: ProxyJump is not used in Full VPN).
- [x] A PF enable is confirmed by exit status and PF status, never assumed (`testPfEnableRequiresSuccessfulExitAndTokenOrConfirmedStatus`).
- [x] DNS resolver delays alone never quarantine a worker or escalate the pool (`testDnsStallsAloneDoNotQuarantineOrSuspectWorkers`).
- [x] Bulk bypass-route installation and network-switch refresh meet the P1 timing target (5,503 prefixes in 48 ms on the Mac (Sprint 2)).
- [x] Client-originated stop and kill-switch mutations always carry valid ownership identity (`testClientNeverSendsUnscopedStop`, `testKillSwitchChangeRequiresOwningRun`).
- [x] Stale stop and kill-switch requests have no system side effects (`testHelperRunOwnershipPreventsStalePollOrStopFromAffectingNewRun`, `testKillSwitchOwnershipPreservesActiveRunAgainstStaleStop`).
- [x] Helper restart reconciles PF and active-run state before cleanup (`testStartupRecoveryDecisions`; leak capture through a restart clean in round 6b).
- [ ] Required kill-switch activation failure fails closed (start and reconnect do; A4.4 is open (N11)).
- [x] SIGTERM cleanup uses the serialized lifecycle path (Sprint 1 (A2); round 6b).
- [x] Liveness probes reject stale pool and worker generations (`testPoolProbeCurrencyRequiresSameAttemptEpochAndMaintainableState`, `testStaleGenerationResultsDoNotTouchAReusedPort`).
- [x] Remote rejection clears stale active worker-failure state (`testRemoteRejectionClearsStaleFailureHistory`).
- [x] Supervisor registrations and published proxy ports remain consistent (`testSupervisorAndPoolStayInStepAcrossReplacement`).
- [x] IPv6 readiness reflects actual route installation and policy (`testIpv6ReadinessRequiresBothRoutesOnlyWhenIpv6CanLeak`; seen on the Mac 2026-12-02).
- [x] Route probes respect configured bypass CIDRs (`testIpv4InCidrFileMatchesConfiguredBypassPrefixes`).
- [x] Tailscale journal recovery preserves explicit user changes (`testUserSelectedDifferentExitNodeIsPreserved`; round 4).
- [x] Helper run IDs and recovery episode IDs appear in support diagnostics (`testEventsCarryHelperRunAndRecoveryEpisodeAndOldEventsStillDecode`; support bundles).
- [x] Disconnect and retired-flow metrics are accurate (`testEachOutageCountsOneDisconnectHoweverManyCallbacksReportIt`, `testRetiredWorkersDrainByTheirOwnLeases`).
- [x] Swift build and tests pass on macOS CI (green through `c8f67a6`; keep green).
- [x] Shell syntax and resource validation pass (CI).
- [ ] macOS PF, route, restart, and packet-leakage tests pass (passed in rounds 2 to 6b on earlier builds; repeat on the release build).
- [ ] Extended soak testing shows no unbounded recovery loop or orphan resource (180 minutes passed in round 5; repeat with the gateway pin in round 18).

## Suggested implementation sequence

### Sprint 0: Baseline and disconnect-cause fixes

**Status (2026-12-01):** 0.1, 0.2, 0.4 (items 1–2), 0.5 and 0.6 (items 1–2) were merged via PR #6 and tested by the owner on macOS. 0.3 is deferred because ProxyJump is unused. The 0.0 baseline was not formally recorded.

Take the 0.0 baseline. On macOS, confirm F10 (idle `ssh` dropped at about 120 s) and F11 (jump-host loop). Then implement 0.1–0.6 and re-measure. This sprint is expected to reduce disconnects users notice more than any later sprint.

### Sprint 1: Safety invariants

**Status (2026-12-01):** implemented on `fix/sprint1-helper-safety` (helper protocol version 9).

- **A1:** every client `stop` and `killswitch` must name the owning run. The helper tracks `pfOwnerRunId` alongside the active run, so a run that preserved protection, or whose start failed after taking it over, can still release it. A stale request gets a `superseded` response and changes nothing. The client never sends a stop without a run ID.
- **A2:** SIGTERM shutdown runs on the lifecycle queue. Unscoped stops exist only inside the helper (shutdown, and a new `start` superseding the old run). Repeated stops are idempotent.
- **A3:** a root-only journal (`/var/run/swiftsshvpn/helper_journal.json`) records the run, its PID, the app's PID and PF ownership. At startup the daemon adopts a live run instead of flushing its protection. If the run is dead but its app is alive, the daemon keeps protection so the app can hand it over. With an unreadable journal and rules loaded, it fails closed until the next start. Otherwise it cleans up. A missing journal is treated as nothing owned, which is also the upgrade path from older helpers.
- **A4:** reconnect loops (OpenSSH and CSSH) confirm the system kill switch through the helper before each attempt. If it isn't confirmed, they keep traffic blocked and retry instead of reconnecting. Kill-switch failures are recorded as `system_kill_switch_unconfirmed` events.

Not covered: unit tests drive the ownership and recovery decisions as pure functions, but the helper daemon itself (SIGTERM ordering, real PF, adoption of a live process) still needs verification on macOS. A4.4 (keep blocking after an unrecoverable repair, instead of disconnecting with an error) is not done.

**Verified on macOS (2026-12-01):** with System Kill Switch on, the owner tested three things. Connect, browse and disconnect worked, and the network was normal afterwards. Restarting the helper with `launchctl kickstart -k` while connected left the VPN working, because the new daemon adopted the run. Turning Wi-Fi off and on reconnected automatically.

Implement A1–A4, including the `killswitch`-disable owner check and the awaited kill-switch result in `setProxyKillSwitchBlocking`. Add lifecycle dependency injection and tests for stale nil-ID stops, daemon restart, SIGTERM ordering, and PF failure. Block normal connected state when required kill-switch activation fails.

### Sprint 2: SSH generation correctness, and performance

**Status (2026-12-01):** B1, B3 and P1 implemented on `perf/sprint2-pool-and-routes`. P2 still needs measuring on a Mac.

- **B1:** the liveness probe captures the attempt ID, supervisor pool epoch and the probed worker's port generation. A result that arrives after the pool was refreshed, reconnected or disconnected changes no worker health and does not escalate; it records a `pool_probe_stale` event instead. The pool's `record*` methods take an optional `generation`, so a result for an old worker cannot land on a new worker that reuses its port.
- **B3:**
  - A respawned worker that dies after its readiness check is never published.
  - Retired workers drain by their own flow leases: `replaceAll` keeps a retiring port's lease count until its flows end, instead of waiting on the manager-wide connection count.
  - Late exits from a replaced worker cannot remove a reused port; this case is now covered by tests.
  - Items 1–2 were already in place and are now tested.
- **P1:** `SwiftSshVPNHelper --routes add|delete --file F [--gateway G]` adds or deletes every prefix through one `PF_ROUTE` socket. `vpn-helper.sh` uses it for bypass routes and logs a one-line summary with the count and elapsed milliseconds. It falls back to the per-route `xargs` path when no gateway is set (interface routes), for scoped IPv6 gateways, or if the tool can't run.
  - P1.2 (CIDR merging) was dropped: the bundled `china_ipv4.txt` is already fully merged (5,499 entries before and after).
  - P1.3 (`RTM_CHANGE`) was dropped for the reason given in `switch_vps_bypass_route`: macOS keeps the old source address on a changed route, so delete-and-add stays.

**Verified on macOS (2026-12-01):** with the China preset, the route batch added 5,503 prefixes in 48 ms with 0 failures. On a Wi-Fi-to-hotspot switch it deleted and re-added the bypass routes, and disconnecting removed every route (5,531 routing-table lines down to 16).

**Found during testing, fixed on the same branch.** Rejoining an iPhone hotspot (the gateway is always 172.20.10.1) can give the Mac a new IP address. The helper only watched the interface and gateway, so it did not rebuild the VPS host route. Every SSH attempt then failed with `Can't assign requested address`, and after three attempts the app failed over to a backup VPS. Changes:

1. The watchdog also compares the interface's IPv4 address (`ipconfig getifaddr`) and refreshes when it changes. It waits while the address is empty mid-rejoin.
2. The OpenSSH exit error now includes the last stderr line.
3. Both reconnect loops treat `Can't assign requested address` as a local network fault: they retry without counting it toward failover, and record a `reconnect_local_network_fault` event.

The owner confirmed on macOS (2026-12-01) that the VPN recovers on the same VPS after the hotspot is turned off and back on.

**Also added in this PR:** Diagnostics now works with the VPN off, so other routes can be benchmarked. Website checks run over the system network when no tunnel is up, and are labelled with their route. A new Throughput Benchmark measures egress IP and Cloudflare colo, latency, a 10 MB download and a 2 MB upload, over whichever route is active. It keeps the last 10 runs, so a VPN run and a Tailscale exit-node run can be compared directly.

Implement B1 and B3 (B2 was done in 0.5): pool-generation tokens, stale-probe suppression, and deterministic replacement/exit interleaving tests. In parallel, implement P1 (single-process route installation) and P2 (hev memory measurement), since they touch different files.

### Sprint 3: Routing and preference ownership

**Status (2026-12-02):** C1, the minimal C2 fix, C3 and P3 implemented and verified on a Mac (PR #9).

- **C1:** `::/1` and `8000::/1` are tracked separately (`ROUTES6_LOW_ADDED` and `ROUTES6_HIGH_ADDED`). `ipv6_readiness` fails verification when the physical network has IPv6 and either route is missing, or when a sample IPv6 lookup does not resolve to utun. Without IPv6 on the physical network it reports "n/a" instead of substituting utun as a pass. Both route states appear in the verification log line.
  - Deviation from the plan: readiness depends on whether the physical network has IPv6, not on `IPV6_TCP_ENABLED`. IPv6 is routed into utun even when hev does not carry IPv6 TCP, so those connections fail fast inside the tunnel instead of leaking out.
- **C2 (minimal):** probe addresses inside the effective bypass list are skipped (`ipv4_in_cidr_file`). If every candidate is bypassed, the traffic probe is reported as skipped.
- **C3:**
  - The Tailscale journal is loaded into memory at start (`load_tailscale_journal`), so later writes can no longer erase an earlier run's obligations. Two bugs were reproduced against `main` and fixed: disabling MagicDNS at start overwrote a saved exit node, and restoring MagicDNS deleted the journal while an exit-node restore was still owed.
  - The journal now records `VERSION` and `OWNER`.
  - MagicDNS restoration looks up the CLI itself, so an obligation inherited from a crashed run can be completed.
  - A user-chosen exit node still wins over the journal, and a failed or hung CLI keeps the journal, bounded at about 4 s per call.
  - Not possible: telling a user's explicit "exit node off" apart from the app's pause, because Tailscale records both the same way.
  - Found in Mac testing (2026-12-02): the exit node never came back after disconnect. This bug is also on `main`.
    - Cause: `debug prefs` reports the stable node ID (`ExitNodeID`), but `tailscale set --exit-node=` accepts only an IP or a MagicDNS name, so restoring by ID always failed.
    - Fix: `tailscale_ipv4_for_node` resolves the ID to the node's Tailscale IPv4 from `status --json`. That IP is journaled as `SAVED_EXIT_NODE_IP` (journal version 3). Restore resolves the ID again and falls back to the saved IP, so journals from older builds that hold only an ID are recovered too.
    - The fake CLI in the tests now rejects stable IDs, as the real one does.
- **Mac verification (2026-12-02):**
  - C1: route verification logged `v6 ok (::/1 + 8000::/1 -> utun12)` on an IPv6 network.
  - C3: the leftover ID-only journal from the failed run was loaded at the next connect ("Loaded unfinished Tailscale journal … exit_node=nkHQsH8FRg11CNTRL"). The pause logged the resolved IP (`ip=100.118.221.71`), and the exit node came back after disconnect.
  - P3: Check and Apply ran against the VPS.
  - The before/after benchmarks were taken with the VPN off, over the Tailscale exit node. A WireGuard exit node only forwards packets and does not terminate TCP, so they do not measure the VPS BBR change. BBR comparisons need the VPN connected.
- **P3:**
  - **Check:** reports congestion control, qdisc, the available algorithms, TCP buffer maximums and the kernel.
  - **Apply:** loads `tcp_bbr`, refuses with a clear reason if the kernel has no BBR, persists fq + bbr, 32 MB buffer maximums and the module load, then confirms that bbr + fq are actually active.
  - Recommended buffers: a 32 MB maximum covers about 1 Gbit/s at 250 ms RTT (bandwidth-delay product). Raise it only for faster or longer paths.

The shell functions are covered by `HelperScriptTests`, which extracts the functions from `vpn-helper.sh` and drives them against a fake Tailscale CLI.

Implement C1 and C3, plus the minimal C2 fix. Test IPv6 route matrices, Tailscale crash recovery, and explicit user changes on macOS. Complete P3 (VPS tuning verification).

### Sprint 4: Observability and release evidence

Implement D1–D4, run the integration matrix, compare performance against the Sprint 0 baseline, perform packet-leakage checks, and conduct an extended soak.

**Status (2026-12-02):** D1–D4 merged (PR #10) and partly verified on a Mac (below). Two rounds of the integration matrix, packet checks and soak have run on a Mac. The first found two bugs, fixed on PR #11. The second confirmed both fixes and passed the Strict PF leak test. It found a needless failover after a wake (fixed on PR #11), and long outages with a healthy-looking tunnel, whose cause the third round will pin down. The procedure is in [sprint4-mac-validation.md](sprint4-mac-validation.md), automated by `Scripts/mac-validate.sh`.

- **D1:**
  - `TunnelHelperClient` exposes `diagnosticsRunId` (kept after stop, so late events still name the run) and `systemKillSwitchStatus`. Both are lock-protected reads.
  - Every `ConnectionEvent` now carries `helperRunId` and a new `recoveryEpisodeId`.
  - An episode opens at the reconnect loops, pool refresh, pool escalation and helper repair. Later stages of the same repair reuse it, for example a refresh that escalates to a reconnect. It closes with an outcome: `recovered`, `refreshed`, `kept_existing_workers`, `abandoned`, `failed` or `stopped`.
  - `disconnects` was never incremented before. It now counts once per outage: when the state leaves `connected` for `reconnecting` or `error`. User disconnects are not counted, and repeated callbacks cannot count twice.
  - Stale worker exits, prompts, helper stops and pool probes are recorded as `stale_callback_ignored` / `pool_probe_stale` events, with the identity they carried.
  - Support bundles gain a `runtime` section with these fields, and no credentials: attempt, helper run, PF status, pool epoch, worker generations, open episode, escalation budget.
- **D2:** already in place since Sprint 2 (retired workers drain by their own leases). A test now confirms that an unrelated flow on a fresh worker does not delay the drain, and that an idle retired port is forgotten immediately.
- **D3:**
  - Website checks report the failed stage: DNS, connect, TLS, timeout, tunnel (SOCKS) or HTTP.
  - Successful checks report per-stage timings from `URLSessionTaskMetrics`.
  - A HEAD rejected with 405/501 is retried once as a bounded GET (`Range: bytes=0-0`, body never read).
  - Redirects are reported with their target and not followed.
  - A loopback HTTP server in the tests covers status, HEAD fallback, redirect, timeout and refused connections.
- **D4:**
  - The Port Forward "Add" fields (`PortForwardDraft`) are owned by `MainView`, so values typed but not yet added survive tab switches.
  - The browser tab stays mounted, as before.
  - Equal metric snapshots compare equal, so the sampler skips publishing them.
- **Benchmark (from Sprint 3 testing):**
  - Each benchmark runs 3 rounds and reports the median download and upload with the range, and the best latency.
  - Through the VPN it also reports "tunnel open": the best time to open a stream through SOCKS → SSH → VPS → Cloudflare. This was prompted by the 40–100 ms extra latency seen against a Tailscale exit node on the same VPS.
  - It also reports "VPS RTT": the best plain TCP connect time to the VPS's SSH port, over the bypass host route. Tunnel open minus VPS RTT is what the tunnel itself adds. The first version compared tunnel open with request latency instead, but both cost one round trip through SSH, so they always matched.
  - Website test runs are kept (the last 10, like benchmarks), so Copy Results copies VPN and direct or exit-node runs together. Support bundles include the benchmark and website test histories.
- **Mac verification (2026-12-02), e2-ubuntu, Recommended profile:**
  - Two runs: latency 137 ms with tunnel open 135 ms (down 47.4 Mbps, range 34.6–47.7; up 6.4 Mbps, range 2.8–8.6), and latency 247 ms with tunnel open 298 ms on a congested moment.
    - Latency matches tunnel open, so a warm request costs no more than one SSH round trip. Nagle-style delay inside the data path is ruled out.
    - The remaining gap to the Tailscale exit node is either the network round trip to the VPS itself or SSH channel setup. The new VPS RTT figure separates the two.
  - The support bundle `runtime` section was present: helper run ID, pool epoch 3, two worker generations, `systemKillSwitch: not_requested`.
  - Tailscale peers stayed reachable with the Recommended profile.
  - **Found:** the System Kill Switch (Strict PF) blocks all Tailscale traffic: tailnet packets on Tailscale's utun, and its encrypted transport on the physical interface. Planned as a separate change: an allowance for Tailscale's traffic, timestamps in the helper log, and re-authorizing a rebuilt app at launch when the helper still has an active run.
- **Mac validation, first round (2026-12-02, build from `b2552d7`):** sessions 1–3 of [sprint4-mac-validation.md](sprint4-mac-validation.md) ran. Details and per-session results are in that document. Two app bugs were found and fixed on PR #11:
  - **Stale bypass routes after a network rejoin.** After an iPhone hotspot rejoin, and after a switch to home Wi-Fi, every SSH reconnect failed with `Can't assign requested address` (EADDRNOTAVAIL). The first case lasted 3 minutes, until a manual reconnect. The second lasted 19 minutes and never recovered. The helper only rebuilds routes when the interface, gateway or address value changes. When macOS replaces the address with the same value, the VPS host route keeps pointing at the old address object. Fix: a `refresh_routes` helper command (protocol 10). The app sends it, at most every 10 s, when a reconnect or fresh worker fails with EADDRNOTAVAIL. `vpn-helper.sh` then deletes and re-adds its bypass routes and DNS bindings even if nothing looks changed.
  - **Only one helper repair per connection.** `kill-hev` used the only repair, so a helper restart 8 s later disconnected the VPN. Helper repairs now share a budget of 3 per 10 minutes, so a long session survives several faults but a crash loop still ends in a disconnect.
  - The script's own false failures are fixed as well. It took the VPS address from the wrong `@` argument, so every SSH packet counted as a leak. It counted ICMPv6 to the on-link router as a leak. It printed stale helper-log lines.
- **Mac validation, second round (2026-12-02, build from `347649d`):**
  - Both first-round fixes held. EADDRNOTAVAIL reconnects after a network switch recovered in 7–15 s, and `kill-hev` followed by `restart-helper` no longer disconnects. The Strict PF capture stayed clean through a forced repair.
  - **Fixed on PR #11:** after a 33-minute sleep, two reconnect attempts failed with `Network is unreachable` before Wi-Fi was back. They counted as server failures and failed the session over to a slower backup VPS. ENETUNREACH and ENETDOWN are now local faults that never count toward failover.
  - **Open:** two outages of 13 and 19 minutes, after network switches back to the hotspot. The app saw nothing wrong: its SOCKS path worked, but traffic through the tunnel interface failed, and both cleared on their own. The soak now tests DNS, the utun/hev path and the SOCKS path separately when a sample fails.
  - **Fixed on PR #11, from the app log:** after a hev crash, the helper's cleanup took 20 s. Its `route delete … -interface utunN` calls fell back to a host-name lookup, because the utun had already gone with hev. The cleanup now skips them when the interface is gone. The SOCKS server's log budget (30 trace and 40 error lines per connection) is now per minute, so failures late in a session reach the log.
  - **Open:** a helper daemon restart does not adopt the live run; the app rebuilds it within 1–12 s. launchd probably ends the daemon's process group, run included.
  - **Explained:** in the Recommended profile, connections opened before Connect stay on Wi-Fi until they close. Only the Strict PF profile blocks them. The leak check now tells those apart from new connections.
- **Mac validation, third round (2026-12-02/03, build from `3564234`, one commit behind):**
  - The Strict PF leak check passed again while the helper was restarted. After a 22-minute sleep, the app stayed on the same VPS.
  - **Narrowed:** the long outages are DNS only. New TCP connections through the tunnel worked while name lookups failed, for 24 and 17 minutes. The lead: hev runs with launchd's limit of 256 open files, and holds two per DNS session for its 10-minute timeout. The helper now raises hev's limit to 10,240. The soak records hev's open files and splits the DNS check into UDP, TCP and resolver-config layers, so round 4 can confirm or rule out the lead.
  - **Fixed on PR #11:** overnight, two dark-wake reconnects failed over to backup servers. ssh exited with status 255 and no message, which the app dropped, while the network was down or had just come back. The app now reads ssh's output to the end, and an attempt never counts toward failover when the path has no uplink or changed within 15 s of it.
  - **Fixed on PR #11:** the leak check's attribution step crashed on macOS awk, so its verdict could not be trusted. Every awk program in the script now parses with the one true awk.
- **Mac validation, fourth round (2026-12-03, build from `7fcf39e`):**
  - **Confirmed:** the helper's cleanup after a hev crash takes 0.5 s (was 20 s). The Tailscale exit node chosen during the VPN survives Disconnect.
  - **Found:** the long DNS outages were not hev's file limit (hev reached 3,096 open files). The vendored hev's lwIP has 1,024 UDP slots, and holds one per DNS flow for its 10-minute timeout. After a network change, retries filled the table, and new UDP flows were dropped silently while TCP worked. hev held 1,023 sessions throughout the 9-minute outage.
  - **Fixed on PR #11 (`1dd9c4b`):** the SOCKS server ends each UDP association after 30 s, which frees hev's slot. Round 5 soaks it.
  - **Open:** Chrome sent 7 packets to Google over IPv6 outside the tunnel, with no SYN marker, so either a new TCP connection or UDP (QUIC). The leak check now prints the protocol, and round 5 restarts Chrome after Connect to tell the two apart.
- **Mac validation, fifth round (2026-12-03/04, build from `b88a9d5`):**
  - **Confirmed:** the UDP slot fix. No DNS-only outage in a 3-hour soak with 6 network changes; every outage lasted one sample, at a switch or a wake. hev's table still filled twice for under a minute right after a switch (N2, N4).
  - **Confirmed:** dark-wake failover is fixed. The app stayed on the Tokyo VPS through six dark-wake reconnects overnight.
  - **Explained:** round 4's Chrome leak was connections opened before Connect. With Chrome restarted after Connect, nothing left outside the tunnel. The one flagged packet was the kernel's ICMPv6 port-unreachable reply to a stray QUIC packet.
  - **Script fixes:** the leak check sets ICMP error replies apart and labels QUIC as UDP; cleanup waits up to 30 s for the Tailscale exit node to carry traffic again; the soak notes when sudo expires during a sleep.

### Command-line control (built 2026-12-09, with Sprint 15 part 2)

Later sprints have their own documents (`sprint5-mac-validation.md` to `sprint15-part2-mac-validation.md`). Planned for after Sprint 15, but built on its branch at the user's request so round 21 can try it: a command-line tool, so that a test can be run by a script or another assistant on the Mac without clicking through the app. Steps are test 5 of round 21.

- **Commands:** `swiftsshvpnctl status`, `profiles`, `connect <profile name>`, `disconnect`, `bundle <file>`, `log [N]`, `upload` and `download`, and `wait connected|disconnected|transfer`. `--wait S` makes a command wait for its result; `--json` prints JSON.
- **Off by default.** A setting in the app turns it on.
- **Only the Mac user's own account can use it.** It talks to the app over a local socket, `control.sock` in the app's Application Support folder, with mode 0600; the app also checks each caller's user id. Not a URL scheme: any web page could open one and, for example, disconnect the VPN.
- **It cannot change anything else:** not profiles, credentials or the kill switch settings.
- **Done when:** a Mac round connects, switches VPS, disconnects and exports a bundle from Terminal alone, and the tool is refused while the setting is off.
- **Status:** done in rounds 21 and 21b. `Scripts/autotest.sh` runs a whole round through the tool.

### Sprint 16: the 3-hour soak, run by itself

`Scripts/autotest.sh soak` keeps the VPN on for 3 hours and changes VPS once an hour, recording traffic every second and the app's resources every 30 s. It explains every gap in traffic from the app's log, and checks for traffic outside the VPN and for growth in memory or open files. Steps and pass rules: `docs/sprint16-mac-validation.md` (round 22).

**Done when:** round 22 passes, or its findings are written down here as the next sprint.

### Sprint 17: give up sooner on workers left behind by a network change

Round 21b: after a hotspot switch to a network that could not reach VPS 1, the app kept the old workers through three failed refreshes, 38 s. Failover began 71 s after the switch.

**Built (2026-12-10):** when fresh workers time out reaching the VPS, the existing workers are probed at once, before the retry, so the result stays current. Dead workers start the full reconnect then; live or slow ones are kept, as on a settling network (Sprint 13). Instant local faults still only retry. New test `Scripts/autotest.sh netfail`. Steps: `docs/sprint17-mac-validation.md` (round 23).

**Done when:** in round 23, VPS 2 is in use within 65 s of the switch (round 21b: 84 s), with no traffic outside the VPN, and the plain failover is no slower than in round 21.

**Status (2026-12-10): done.** Round 23c: VPS 2 in use 49 s after the switch, the full reconnect at 14 s, nothing outside the VPN. Rounds 23 and 23b also found that reconnect timeouts were excused as the network settling for up to 15 s after each path event, three in a row after one switch. A timeout is now excused only once per network change, and a fresh worker's timeout uses up that once.

### Sprint 18: change VPS by hand without traffic leaving the VPN

Round 22: each change of VPS by hand disconnected first, and traffic took the Mac's own route for a few seconds. A change by hand between two Full VPN profiles now keeps the tunnel up with traffic blocked, as a failover does; it looks up the next VPS's address first, while names still resolve. Used by `swiftsshvpnctl connect` and a new **Switch to** button in the window. New test `Scripts/autotest.sh vpsswitch`. Steps: `docs/sprint18-mac-validation.md` (round 24).

**Done when:** in round 24, four changes leave no traffic outside the VPN, each within 30 s, and the window's Switch button works.

**Status (2026-12-10): done.** Round 24: four changes through the tool took 2 to 5 s each, kept utun25 up, and let no traffic outside the VPN; the window's Switch button worked both ways.

### Sprint 19: SSH-and-files-only profiles (done)

A profile setting, **Use as VPN** (on by default). Off: the VPS is used only for the SSH terminal and
file transfer. It is refused by every connect path (window, menu bar, auto-connect, `swiftsshvpnctl`)
and skipped by failover. Steps: `docs/sprint19-mac-validation.md`.

### Sprint 20: large files over several SFTP connections

OpenSSH lets one connection have 2 MB in flight, so one SFTP stream is capped at about
2 MB ÷ round trip: round 26 measured 4.8 MB/s for an SFTP download on a Wi-Fi that carried
11.6 MB/s over four connections. The Files window now copies a file of 16 MB or more over up to
four SFTP connections at once, each its own login. Pieces are handed out in order and none more
than 16 MB past the first unwritten byte, so an interrupted copy still continues near where it
stopped. Uploads use it too. Profiles with a security key keep one connection (each login would
need a touch). Steps: `docs/sprint20-mac-validation.md`.

### Sprint 21: Mac test rounds in one command (merged, PR #31)

Scripts only: a settings file for the Mac tests (Wi-Fi names and passwords, upload target,
profiles), the switch tests going back to the start network by themselves, a `sleep` test
(sleep and wake by `pmset`, VPN back within 60 s, no leak), and `Scripts/mac-round.sh`
(update, rebuild only when needed, run, upload). Rounds 28 to 28d: `docs/sprint21-mac-validation.md`.

### Sprint 22: a transfer's first connection survives a network change (merged, PR #32)

Rounds 28 and 28b: an upload started a few seconds after a Wi-Fi change stopped at once with
"Can't assign requested address", because only a job that had already connected reconnected.
Now the first connection is tried again for up to 30 s (`firstConnectLimit`) when ssh's error
shows the Mac's own network was changing: no address, no route, network down, or a name that
could not be resolved. A server that refuses, times out or rejects the login still stops the
job at once. Unit tests only; no Mac round is needed.

### Sprint 23: jump hosts done properly; profile export and import (merged, PR #33)

From the review in `docs/jump-host-from-gosshvpn.md`:

1. A jump profile never falls back to the built-in (libssh2) client, which would connect to
   the VPS directly, past the jump host. A clear error names the jump host instead.
2. Full VPN, the system kill switch, held-tunnel failover and the address cache use the first
   hop (the jump host), not the VPS. The VPS's name is never looked up on the Mac.
3. Jump host fields (host, port, user, key; defaults from the VPS) build one hardened
   `ProxyCommand` for the tunnel, the terminal and SFTP: the app's known_hosts, host-key check,
   key, batch mode, no password sent to the jump host. The jump host's key is shown for
   approval like a VPS's. The free-text `-J` stays for chains. The password helper now refuses
   any prompt that names a jump host.
4. Runner tests `jump` (Full VPN + kill switch through a1 to its own 127.0.0.1:22, workers
   killed, SFTP) and `profiles`.

Profile export and import: a JSON file with the profiles and their servers' known_hosts
lines; no passwords, passphrases or key files. In the profile list's menu and as
`swiftsshvpnctl export`/`import`; profiles are matched by name (skip, replace keeping the saved
password, or keep both).
Import takes several files or a folder (every export directly in it); both dialogs open in
`~/.ssh` with a "Go to ~/.ssh" button.

Mac check (2027-01-01, build `bb60451`): a structured jump profile (a GCP VPS through e2-ubuntu,
each with its own key) connected in Full VPN and traffic left from the VPS; a one-profile export
carried both hosts' keys.

## Review evidence and limitations

Reviewed history through `c8f67a6`, including:

- `6f363e0` — HTTPS-over-SOCKS5 website diagnostics.
- `72f8803` — route readiness, installer failure handling, and Tailscale journaling.
- `20306c6` — dial classification, supervisor authority, helper serialization, PF ownership, and heartbeat handling.
- `1a50add` — PF pipe deadlock and helper timeout handling.
- `7dcd6bb` — concrete live-utun PF binding.
- `0f07761` — stateless PF kill-switch pass rules.
- `fb40e76` — configuration presets and conflict warnings.
- `67f6a4c` — stalled-worker deprioritization, faster failover, and DNS retry-port rotation.
- `0b55c49` — bounded website diagnostics and CFNetwork `310` explanation.
- `c8f67a6` — reduced redundant UI publication/layout churn and added throughput-sample coverage.

Static review checks completed:

- `git diff --check` passed for the reviewed changes.
- `bash -n Sources/SwiftSshVPN/Resources/vpn-helper.sh` passed.
- The macOS CI workflow is configured for Swift build and test execution on macOS 15.
- An isolated mocked shell exercise demonstrated that Tailscale restoration must not rely solely on in-memory flags.

Second review (2026-11-30) at `c8f67a6`:

- Read `SwiftSshVPNHelper/main.swift`, the PF policy in `HelperProtocol.swift`, the pool/health/scratch code in `Socks5Dialer.swift`, the DNS-over-TCP path in `Socks5Server.swift`, `OpenSshTunnelProcess.swift`, the pool-maintenance paths in `VPNManager.swift`, and the routing, verification, Tailscale, and watchdog sections of `vpn-helper.sh`.
- Traced hev's read/write timeout in `vendor/hev-socks5-tunnel/src/hev-socks5-session.c` (version 2.9.3).
- Confirmed via `gh run list` that CI is green for the five most recent pushes to `main`, through `c8f67a6`.
- F10 and F11 are inferred from source and need confirmation on macOS (see Sprint 0).

Not completed in this environment:

- Local Swift compilation or unit-test execution (CI covers this on macOS 15).
- macOS route, launchd, PF, Tailscale, and packet-capture behavior.
- Full production manager/helper orchestration under process exits and network changes.

Those runtime checks are release requirements, not optional follow-up work.
