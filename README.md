# SwiftSshVPN

一个无需付费 Apple Developer 账号或 `NetworkExtension` entitlement 的 macOS 原生 SSH 全局 VPN 客户端。

## 工作原理

- **SSH 隧道（`CSSH` / `libssh2`）**：建立持久 SSH 连接，支持私钥自动发现（`~/.ssh/id_*`）、自定义密钥路径、密码 / Keychain 凭据，以及 `known_hosts` 主机密钥校验。
- **本地 SOCKS5 + DNS 代理**：在本地回环端口监听 SOCKS5，TCP 流量通过 SSH `direct-tcpip` 转发，UDP 53 DNS 查询转为 SSH TCP DNS 查询（支持多 DNS 服务器）。
- **系统级 `utun` 接管（`hev-socks5-tunnel`）**：通过内嵌 `hev-socks5-tunnel` 创建 `utun` 虚拟网卡，并使用 `osascript` 提权配置绕过 VPS 的直连路由、接管默认路由（`0.0.0.0/1` 与 `128.0.0.0/1`）及系统 DNS，断开或退出时自动恢复。

## 构建与运行

```bash
./build-app.sh
open build/SwiftSshVPN.app
```

也可以仅通过 Swift Package Manager 编译：

```bash
swift build
```
