# GoConnect 2.2.15 发布与验收记录

2026-12-30（北京时间） · Build 100 · [正式发布](https://github.com/williamhsu218/goconnect/releases/tag/v2.2.15) · [更新说明](RELEASE_2.2.15.md) · [签名更新源](https://raw.githubusercontent.com/williamhsu218/goconnect/updates/appcast.xml)

**GitHub Latest 与应用内稳定更新均已核对为 2.2.15（100）。** 验收机保留 2.2.14（99），本次未替换正式应用或网络服务。

## 主要变化

- 移除本机历史用量统计，保留实时网速、本次会话收发量、订阅用量及 VPS 共享估算。新版不读写或删除原有历史数据库。使用新版期间的历史不会补记。
- 修复启用 FakeIP 时内置 GeoSite CN 和 GeoIP CN 下载失败的问题。只对两条固定的 HTTPS 清单地址核对本机 DNS 映射、实际路由及隧道地址，并将下载连接绑定到确认过的隧道。保留证书校验、禁止重定向和响应大小限制。其他自定义网址仍须解析为公网地址。

## 源码与构建

- 注释标签 `v2.2.15` 的对象为 `0c1f13c5ce2789a39752e5d79564bc304f327a4a`，指向[源码提交](https://github.com/williamhsu218/goconnect/commit/b017f349590eb19c2863e5e6d23e42d001bfef4e) `b017f349590eb19c2863e5e6d23e42d001bfef4e`。源码树为 `d915fb915d455e08f3a272a48917856692534473`。在该提交的干净独立目录运行 `./script/build_and_run.sh --verify --team-sign --export`。此前用于功能验收的候选包与发布提交仅有说明文档差异，以下哈希以本次重新构建、签名和验收的附件为准。
- Apple Silicon，完整包最低 macOS 26.0。团队 `RX44JC39GB`，Apple Development 签名、Hardened Runtime，未经 Apple 公证。核对 27 个签名对象和 22 个 Mach-O 文件。Sparkle 2.10.1、公钥与正式更新地址保持兼容，强制验证更新清单及解压前的安装包签名，默认关闭自动检查，不自动安装。
- Mihomo `v1.19.34-goconnect4` 与上版核对了 CDHash 和独立副本去签名后的内核内容。按本次发布包核查 16 个组件、125 个 Go 模块和源码归档中的 203 个文件，覆盖上游来源、哈希、锁文件、补丁、构建脚本和许可证。

## 测试范围

| 项目 | 实际结果 |
| --- | --- |
| 构建检查 | Python 57 项。Swift 默认通过 304 项，另行运行须联网的预设下载测试并通过。Go vet、竞态检查通过，配套运行组件测试通过 47 个顶层用例，集成测试通过 13 个顶层用例。 |
| 用量与数据 | 使用相同 Swift 源码的隔离界面和临时数据核对导航、网速、会话用量、订阅共享估算、刷新选项和旧文件保护。复核正式版主程序不再直接链接 Charts 或 SQLite。 |
| 规则集下载 | 四档映射池均经隔离测试。当前 VPN 的实际 FakeIP 环境下，发布包中的下载器取得两份清单，导入 108,644 条域名规则、5,404 条地址规则。用独立配置完成预览、确认、保存、重读、预检和本机代理启停。 |
| 隔离升级 | 从 2.2.14（99）到 2.2.15（100）。旧正式包与已安装版本的文件、链接一致。使用独立 QA 标识、回环更新源、临时数据和重新签名的副本，实际完成发现、下载、验签、安装和单实例重启。更新后逐项比对 173 个文件和链接。 |
| 更新保护 | 模拟活跃连接及未保存草稿。下载期间维持连接，草稿阻止安装，清除草稿后仍需确认。验证自动检查冷启动、无更新及更新后可重新连接。两个版本均拒绝被修改的签名清单，拒绝后没有额外下载。 |

安装后接管系统、公司网络、需额外权限的原生进程归属及相关分流子用例未运行。未在已安装新版上做真实浏览器系统解析或生产更新弹窗长时间停留验收。本次修复针对下载器，未更改系统解析策略。AnyConnect UDP 历史偶发超时沿用已接受的非阻断范围。

## GitHub 附件与更新源

草稿核对四个附件的名称、长度和 SHA-256 后再公开。匿名读回版本页元数据、Latest、标签及目标提交，完整下载四个附件并与本地冻结文件逐一核对。复验校验清单、更新 XML 及应用 ZIP 的 Ed25519 签名。

| 附件 | 字节数 | SHA-256 |
| --- | ---: | --- |
| [GoConnect-2.2.15-macos-arm64.zip](https://github.com/williamhsu218/goconnect/releases/download/v2.2.15/GoConnect-2.2.15-macos-arm64.zip) | 36,995,468 | `4b8305c5751fd773ad3cf33cd1cc5d490381baf176c7b906086ee035194314e8` |
| [GoConnect-2.2.15-third-party-sources.tar.gz](https://github.com/williamhsu218/goconnect/releases/download/v2.2.15/GoConnect-2.2.15-third-party-sources.tar.gz) | 227,547,207 | `89e332a87801cf2724f0115fe94b48cb3a39caf256439cb69fa8d918ffc1d4b8` |
| [appcast.xml](https://github.com/williamhsu218/goconnect/releases/download/v2.2.15/appcast.xml) | 1,651 | `b9419fb2ff86ca23053c85053bf08d2a5ce2a871e30e3b274975475a669f0008` |
| [SHA256SUMS](https://github.com/williamhsu218/goconnect/releases/download/v2.2.15/SHA256SUMS) | 287 | `a175328fb13c2d6e78354939bc2871fb4f79336746d8458e8f77ac1c87385c65` |

重新读取并验签原 2.2.14（99）清单后，`updates` 分支从 [e2b01322ee7c23908ebcb4f20da8e64387ee5a2a](https://github.com/williamhsu218/goconnect/commit/e2b01322ee7c23908ebcb4f20da8e64387ee5a2a) 前进至 [4d2865f19895180b66ad7d3978177d34c337a700](https://github.com/williamhsu218/goconnect/commit/4d2865f19895180b66ad7d3978177d34c337a700)。从客户端[固定地址](https://raw.githubusercontent.com/williamhsu218/goconnect/updates/appcast.xml)匿名取得的 XML 与发布附件逐字节一致。版本、最低系统、稳定渠道、下载地址、长度和两项签名均已复核。

## 安装与回退

保留 2.2.15（100）正式包和 2.2.14（99）回滚包。应用回退不会还原用户数据。连接期间可检查与下载更新，确认安装重启时才会断开 VPN。请先保存草稿，更新后按诊断提示升级网络服务。构建、隔离升级、签名和公开回验证据保存在仓库外私有目录 `GoConnect-QA/release-2.2.15-100-hMjoyHeg`。
