# Sprint 19: SSH-and-files-only VPS profiles — Mac validation

## What changed

Each profile has a new **Use as VPN** switch in its settings (section **Use**), on by default.
Profiles saved before this change keep working as VPN profiles.

With **Use as VPN** off, the VPS is for the SSH terminal and file transfer only:

- The main window shows "SSH and files only" in place of the mode picker and has no Connect
  button. The sidebar and menu bar mark the profile with a terminal icon.
- The VPN-only settings (presets, VPN & Proxy, Split Tunneling & DNS) are greyed out.
- It is never connected as a VPN or proxy: not by hand, not by Auto-connect on App Launch, not by
  `swiftsshvpnctl connect` (refused with exit code 1), and not by failover, which skips it.
- `swiftsshvpnctl profiles` lists it as "SSH and files only".
- **SSH Terminal** and **Files** work as before. The main window now has a **Files** button too.
- A VPN running on another VPS is left alone while you use it.

The VPS in use cannot be edited from the sidebar's Edit menu until you disconnect (the pencil
button already worked this way), so a running VPN cannot be switched to SSH-only under itself.
Port forwards run over the VPN connection, so they do not run for an SSH-only profile.

## Round 25 (about 10 minutes)

1. **Mac:** `git fetch && git switch sprint19/ssh-only-profiles && git pull`, then
   `./build-app.sh && open build/SwiftSshVPN.app`.
2. **App:** check every profile still shows its mode picker and Connect button (old profiles stay VPN profiles).
3. **App:** make a test profile, or edit one you don't use as a VPN (not VPS 1 or VPS 2), turn
   **Use as VPN** off and save. Expected: terminal icon in the sidebar, "SSH and files only", no Connect button.
4. **App:** with that profile selected, open **SSH Terminal** and **Files**. Both should reach the VPS.
5. **App:** connect VPS 1, then select the SSH-only profile. Expected: "VPN on a1-ubuntu", no Switch button,
   and the VPN stays on VPS 1 while you use its terminal and files.
6. **Mac:** `vpnctl profiles` shows it as "SSH and files only"; `vpnctl connect <its name>` is refused
   and VPS 1 stays connected.
7. **Upload** the support bundle to `test_results/round25/`, and tell me what you saw in steps 2 to 6.

Failover skipping SSH-only profiles is covered by unit tests (`SshOnlyProfileTests`); the profile
list cannot be reordered in the app, so it is not part of this round.

## Round 25 results (2026-12-16, build `e825966`)

The user ran steps 2 to 6 on the Mac and reported that everything worked as expected. No files
were uploaded for this round.
