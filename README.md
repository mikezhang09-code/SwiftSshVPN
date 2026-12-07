# SwiftSshVPN

一个无需付费 Apple Developer 账号或 `NetworkExtension` entitlement 的 macOS 原生 SSH 全局 VPN 客户端。

## 工作原理

- **SSH 隧道（OpenSSH Pool / `CSSH`）**：优先使用并发 OpenSSH `-D` 池（1–4 条复用隧道 + 自动补位与断线重连），支持 `~/.ssh/config` 导入、跳板机 `-J / ProxyJump`、`IdentityAgent`（含 1Password Agent）、FIDO `sk-*` 硬件密钥、私钥自动发现（`~/.ssh/id_*`）、Keychain 凭据与 `known_hosts` 校验。
- **本地 SOCKS5 + HTTP CONNECT + DNS-over-TCP 代理**：同时监听本地 SOCKS5 与 HTTP `CONNECT` / `/proxy.pac`，TCP 流量按最小负载调度，UDP 53 DNS 查询转为可配置上游的多连接流水线 DNS-over-TCP（含 TTL 缓存与故障转移）。
- **三种接入模式**：`Full VPN (utun)`（通过常驻 LaunchDaemon 免每次输密码 + LAN / 大陆 APNIC CN / 自定义 CIDR 分流 + 自动托管 Tailscale MagicDNS + 可选 PF 系统级 Kill Switch）、`System Proxy (No Root)`（免 root 一键接管系统代理与 PAC）、以及 `Local Proxy Only`。
- **文件传输（SFTP）**：SSH 窗口中的 **Files** 按钮打开双栏窗口，在 Mac 与 VPS 之间互传文件和文件夹；使用独立的 SSH 连接（不连 VPN 也可用），支持断线续传与同名文件处理。
- **可观测性与恢复**：支持多 worker 健康度/DNS 解析器延迟指标、脱敏 Support Bundle 导出、`ssh -G` 权威配置解析、代理级 Kill Switch（断线重连期间主动关闭已有活跃代理流并阻断 DNS/UDP）及无 `DIRECT` 回退的默认 PAC 策略。

## 构建与运行

```bash
# 直接打包（自动编译 Universal arm64 + x86_64 hev-socks5-tunnel 及主程序/Helper）
./build-app.sh
open build/SwiftSshVPN.app
```

也可以仅通过 Swift Package Manager 编译、测试或运行本地环回基准测试：

```bash
swift build
swift test
python3 Scripts/benchmark.py --self-test --pool-sizes 1,2,4 --format json
```

## VPS 端 BBR 拥塞控制建议（推荐）

由于 `SwiftSshVPN` 在 Mac 本地终结客户端 TCP，真正跨越公网受丢包影响的只有 Mac ↔ VPS 的 SSH TCP 连接。在 Linux VPS 上启用 `fq` + `BBR` 可显著提升跨境高延迟链路吞吐，可在应用内点击状态栏的 **速度表（BBR）** 图标一键检测/应用，或在 VPS 上手动执行：

```bash
sudo tee /etc/sysctl.d/99-swiftsshvpn-bbr.conf << 'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_rmem=4096 87380 33554432
net.ipv4.tcp_wmem=4096 65536 33554432
EOF
sudo sysctl --system
```

## 可选：VPS 全 UDP 转发（`badvpn-udpgw` 自动探测）

默认仅将 `UDP/53`（DNS）转为 DNS-over-TCP 转发，其他 UDP（如 QUIC）静默丢弃以促成浏览器快速回退 TCP。如需使用 WebRTC、游戏或其他非 DNS UDP 协议，可在 Profile 编辑器中开启 **`Full UDP Relay (auto-detect udpgw on VPS)`**（默认关闭），并在 VPS 本机启动 `badvpn-udpgw`：

```bash
badvpn-udpgw --listen-addr 127.0.0.1:7300 --max-clients 128 --max-connections-for-client 64
```

开启开关后，`SwiftSshVPN` 连接时会自动探测远端 `127.0.0.1:7300`：检测到则自动开启全 UDP 转发；未检测到则自动回退到纯 DNS-over-TCP 模式，不影响正常连接。

> **架构限制说明**：通过 `badvpn-udpgw` 转发的 UDP 流量仍然封装在 Mac ↔ VPS 的持久化 TCP SSH 通道之上（compatibility mode），当广域网出现 TCP 丢包时，仍会受 TCP 队头阻塞（head-of-line blocking）与重传抖动影响，无法替代原生 UDP/QUIC 隧道。
