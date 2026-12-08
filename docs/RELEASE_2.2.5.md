# GoConnect 2.2.5（build 90）

## TUN 与直连稳定性

- 阻止进入 GoConnect TUN 的 ICMP Echo 被再次转发，防止 Ping 请求在隧道里循环。由该隧道接管的地址可能不再回应 Ping。
- 原网络没有 IPv6 默认路由时，直连出口使用 IPv4，并且明确设为直连的公网域名只返回 IPv4 地址，减少访问不可达 IPv6 地址造成的等待。局域网和公司专用 DNS 保留真实 IPv6 记录，代理继续使用原有 DoH。
- 已在隔离环境验证 IPv4-only 和双栈下的解析及分流行为。本机实际网页加载、直连应用和 TUN 流量由维护者手动更新后验收。

## 安装与更新

适用于 Apple Silicon Mac，要求 macOS 26.0 或更高版本。应用采用 Apple Development 团队签名（RX44JC39GB）和 Hardened Runtime，尚未经过 Apple 公证。Sparkle 分别验证更新源和安装包的 Ed25519 签名。

可以保持 VPN 连接检查和下载更新。请先保存线路草稿，再确认安装重启。更新后如“诊断”页提示升级网络服务，可按页面提示操作。
