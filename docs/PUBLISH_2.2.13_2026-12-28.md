# GoConnect 2.2.13 发布与验收记录

2026 年 12 月 28 日 · Build 98 · [正式发布](https://github.com/williamhsu218/goconnect/releases/tag/v2.2.13) · [签名更新源](https://raw.githubusercontent.com/williamhsu218/goconnect/updates/appcast.xml) · [更新说明](RELEASE_2.2.13.md)

**GitHub 最新正式版与应用内更新源均已核对为 2.2.13（98）。** 本次仅发布。验收机保留 2.2.12（97）及其网络服务。隔离升级前后和发布时只读检查原有连接，应用、服务与会话进程一致，状态为全局连接。

## 构建与签名

- 源码提交 [`f56890dd5fecc7ab3cc0c9e8b639c8d779a8d3f0`](https://github.com/williamhsu218/goconnect/commit/f56890dd5fecc7ab3cc0c9e8b639c8d779a8d3f0)，源码树 `f45235da8e05f106d8147e5ad8eb857f79656d65`。附注标签 `v2.2.13` 的对象为 `399bce939d138772dcb1888a660039e7e0436778`，解引用后指向上述源码提交。
- 在该提交的干净工作目录执行 `./script/build_and_run.sh --verify --team-sign --export`。核对 27 个签名目标、22 个 Mach-O 文件及最低系统版本。适用于 Apple Silicon 和 macOS 26.0 及以上版本。使用团队 `RX44JC39GB` 的 Apple Development 签名和 Hardened Runtime，未经 Apple 公证。
- 沿用 2.2.12 的公钥、正式渠道与固定更新地址，要求签名清单并在解压前验证 ZIP。自动检查默认关闭，下载与最终安装均需用户确认。
- 按签名 ZIP 展开的组件生成本版第三方源码包，校验 203 个文件、125 个 Go 模块、16 项组件来源和 Mihomo 的锁文件、上游归档、补丁与构建材料。签名核心 `v1.19.34-goconnect4` 的 SHA-256 为 `d745cce780f0ddec1a53dd1a69101bb13c1924159a4a554fb7d8d7df98965288`。

## 隔离验证

| 检查 | 结果 |
| --- | --- |
| 构建与回归 | 54 项 Python 测试通过。Swift 主套件通过 316 项，另用签名包内的运行组件补测公开规则集，合计 317 项通过。Go 竞态与静态检查通过，打包后通过 46 组运行测试、13 组集成测试。 |
| 检测与恢复 | 本机模拟 HY2 旧连接停止收发后，新连接可通过原 SOCKS 端口访问测试站点。错误密码和重复重建均被拒绝。备用检测优先、分流租约保持、重建后再确认等用例通过。详见 [P1 隔离验收](P1_NETWORK_STABILITY_2026-12-28.md)。 |
| 规则与通信 | 普通用户权限下获取公开规则并核对 108,629 条域名和 5,404 条地址。单层、双层 WebRTC 回环各 40 次往返通过，两组关闭端口复用的对照均如预期未回传。 |
| 更新保护 | 使用独立应用标识、临时数据与回环签名源。旧版冷启动保留自动检查设置，检查同版本后仍可操作。模拟 VPN 在线并有草稿时发现新版，实际下载一次并验签。草稿阻止安装，清除后仍等待确认。 |
| 实际隔离升级 | Sparkle 将独立副本从 build 97 升至 98，新进程单实例重启，173 个文件和链接与目标测试包一致。仅在临时副本中移除签名后，22 个可执行文件与正式包一致。模拟连接可重新启用。两版均拒绝被篡改的清单，未因此下载 ZIP。测试偏好已恢复。 |

## GitHub 与更新源

发布编号 `500369972`。上传曾遇到 HTTP 408 和连接超时，在原 VPN 下核实同一草稿的已收附件，只补传缺少的文件。草稿核对四个附件的名称、状态、字节数和 GitHub 提供的 SHA-256，同时核对标签及发布说明。公开后匿名确认正式版、最新版本、标签和目标源码，完整下载四个附件，与本地冻结文件逐项比对。签名清单和 ZIP 另经 Sparkle 验签。

| 附件 | 字节 | SHA-256 |
| --- | ---: | --- |
| [GoConnect-2.2.13-macos-arm64.zip](https://github.com/williamhsu218/goconnect/releases/download/v2.2.13/GoConnect-2.2.13-macos-arm64.zip) | 37,107,329 | `f7942e4ccf56455bd08fa15df6c7b0705019bb94e6a1aa32de5a5ebe202e160e` |
| [GoConnect-2.2.13-third-party-sources.tar.gz](https://github.com/williamhsu218/goconnect/releases/download/v2.2.13/GoConnect-2.2.13-third-party-sources.tar.gz) | 227,547,255 | `dc4de325485be4c9ad81d3a99b88075dfc6b9ad5a758bd8c2a4e2e673ea936fc` |
| [appcast.xml](https://github.com/williamhsu218/goconnect/releases/download/v2.2.13/appcast.xml) | 1,619 | `ebe9d05b528c46cdc5e9db2b27f129b02126e5027c35dc3165b1ceacd14b3dc5` |
| [SHA256SUMS](https://github.com/williamhsu218/goconnect/releases/download/v2.2.13/SHA256SUMS) | 287 | `24f1b90ea3a841ff8654999d65a6e2673a47ac903cbb4cd0ca926249e92cda97` |

公开附件验收后，重新核对旧更新源和 build 97 的签名，再将同一份签名 XML 从 [`597d8a606bbc6ca45288beeb75dbfe07e8540aec`](https://github.com/williamhsu218/goconnect/commit/597d8a606bbc6ca45288beeb75dbfe07e8540aec) 快进至 [`822524581cd2a3344c04a55964ce9a28c934025e`](https://github.com/williamhsu218/goconnect/commit/822524581cd2a3344c04a55964ce9a28c934025e)。从客户端固定地址匿名读回的内容与发布附件逐字节一致。核对 build 98 高于 97、最低系统 26.0、正式渠道、ZIP 地址、长度和签名。

## 范围与回退

- 本次明确豁免安装后真实线路故障恢复、实际 VLESS 节点测速和连接中的原生更新弹窗长停留检查。未验证真实网络下的恢复时长与现有长连接表现，未运行需要接管系统的公司网络和分流场景。历史 AnyConnect UDP 偶发超时仍按已接受的限制处理。
- 本版未更改应用进程归属规则。签名不同，在临时副本中剥离签名后，Mihomo 可执行内容与 2.2.12 完全一致。已核对[上一版的进程分流记录](PUBLISH_2.2.12_2026-12-24.md)，本次未重新运行需管理员权限的进程分流专项。测试辅助进程入口不计作独立功能。
- 保留正式包 2.2.13（98）和回滚包 2.2.12（97）。未替换生产应用、用户配置或网络服务。安装时先保存草稿，确认安装会断开 VPN，之后按诊断提示升级配套网络服务。应用回滚不恢复用户数据或网络服务。
- 构建结果、隔离更新记录、校验清单与匿名下载回执保存在仓库外的私有验收目录 `GoConnect-QA/release-2.2.13-98-PfQ1716m`。
