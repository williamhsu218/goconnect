# GoConnect 2.2.14 发布与验收记录

2026-12-29（北京时间） · Build 99 · [正式发布](https://github.com/williamhsu218/goconnect/releases/tag/v2.2.14) · [更新说明](RELEASE_2.2.14.md) · [签名更新源](https://raw.githubusercontent.com/williamhsu218/goconnect/updates/appcast.xml)

**GitHub Latest 和应用内稳定更新均为 2.2.14（99）。** 验收机继续运行 2.2.12（97）。本次未在验收机的正式应用上安装更新或切换线路。

## 首页共享流量与自动刷新

- 在「设置 → 通用 → VPS 共享用量」选择自动刷新间隔，默认关闭。可选每 1、5、10、15、30 或 60 分钟。开启后，应用运行期间即使未连接 VPN，也会向首页匹配的 HTTPS 订阅查询用量。
- 自动刷新只读取响应头，保留节点、订阅列表和所选线路。失败时保留上次有效数据，首页仍可手动刷新。服务器需支持 HEAD 和共享估算字段。整机收发量可能包含其他设备和服务，实际计费以服务商账单为准。
- 在独立界面中使用模拟订阅，实选 1 分钟，前两次更新相隔 61 秒，首页剩余流量由 819 GiB 变为 818 GiB。选择关闭后继续观察 66 秒，订阅数据保持不变。验证设置保存、并发去重、失效数据保留、切换来源及更新互斥。
- 使用本版 Swift 请求读取代码和订阅服务的用量处理程序在本机 HTTP 回环核对 HEAD。有效估算可读，404、重定向及 503 均被拒绝。该项使用模拟数据。此前的共享用量验证覆盖在线订阅与离线节点匹配、手动刷新和数据读回。未对用户正式订阅开启自动刷新。

## 构建与功能验收

| 项目 | 核对结果 |
| --- | --- |
| 源码 | 注释标签 `v2.2.14` 的对象为 `46b6b4d90b7ae3598b1d474586313d376c5356bd`，指向 [`33481e5aa9cbb5653ba90a532306b3c58ba8397f`](https://github.com/williamhsu218/goconnect/commit/33481e5aa9cbb5653ba90a532306b3c58ba8397f)。源码树为 `f0382ba780f65197a5a82b9f89cbfb49433fbbfc`。在该提交的独立干净工作目录执行 `./script/build_and_run.sh --verify --team-sign --export`。 |
| 安装包 | Apple Silicon，macOS 26.0 及以上。团队 `RX44JC39GB` 的 Apple Development 签名，启用 Hardened Runtime，未经 Apple 公证。核对 27 个签名目标及 22 个 Mach-O 文件。应用检查更新默认关闭，使用既有公钥、稳定渠道和固定地址，强制签名清单并在解压前验证 ZIP。 |
| 自动化 | Python 57 项通过。Swift 324 项通过，另 1 项使用打包后的网络组件单独通过。Go 竞态检查与 vet 通过，运行时和集成测试分别通过 46、13 个顶层用例。 |
| 网络 | 实际获取并校验 108,629 条域名和 5,404 条地址。WebRTC 单层、双层本机回环各通过 40 次，两组反向对照均未回传。Mihomo `v1.19.34-goconnect4` 与 2.2.13 的临时副本去除签名后可执行内容相同。 |
| 第三方材料 | 按最终 ZIP 中的依赖生成第三方源码包。核对 203 个文件、125 个 Go 模块和 16 项组件来源，包含对应的 Mihomo 上游源码、锁文件、补丁及构建材料。 |

## 两条隔离升级路径

使用独立应用标识、临时数据、重新团队签名的测试副本和签名回环更新源。2.2.12（97）和 2.2.13（98）均实际识别 2.2.14（99），各完成一次下载、验签、安装与单实例重启。两次重启后进程标识均已变化，173 个文件和链接与各自待安装副本一致。另对照正式包和隔离升级结果的 22 个 Mach-O 文件，去除临时副本签名后内容相同。

两组均验证冷启动自动检查偏好、无更新和篡改清单拒绝。测试应用模拟 VPN 在线和未保存草稿，检查与下载期间保持连接，草稿阻止最终安装。清除草稿后仍等待确认，重启后可再次操作。隔离应用已退出，测试偏好已恢复。正式应用、服务及会话进程在各次只读采样中一致。

## GitHub 与更新源回验

草稿核对四个附件的尺寸与完整 SHA-256 后，公开为正式版。匿名核对版本页与 Latest 指向相同发布、标签指向已验收提交。重新匿名下载四个附件，与冻结文件逐一比对，复核校验清单、整个 XML 和应用 ZIP 的 Ed25519 签名。

| 附件 | 字节数 | SHA-256 |
| --- | ---: | --- |
| [GoConnect-2.2.14-macos-arm64.zip](https://github.com/williamhsu218/goconnect/releases/download/v2.2.14/GoConnect-2.2.14-macos-arm64.zip) | 37,173,257 | `ce786919844bd22b50a9ffb2cc71c6cfd803de223fd44aea3257a9ee73a3628f` |
| [GoConnect-2.2.14-third-party-sources.tar.gz](https://github.com/williamhsu218/goconnect/releases/download/v2.2.14/GoConnect-2.2.14-third-party-sources.tar.gz) | 227,547,105 | `862128b3b873b200e5f26703863a694abe718c3a7e9b73f42702af9cdfcb6421` |
| [appcast.xml](https://github.com/williamhsu218/goconnect/releases/download/v2.2.14/appcast.xml) | 1,641 | `d72157363321caa98a3c6a5a13443bc8962f4eef1847f2539d27603487b4fb41` |
| [SHA256SUMS](https://github.com/williamhsu218/goconnect/releases/download/v2.2.14/SHA256SUMS) | 287 | `9f71ede91de757072797f743ff3b481327687ff7cdc1d81fab7cd970e434d45c` |

确认上一份生产清单仍为 2.2.13（98）且签名有效后，`updates` 分支由 [`822524581cd2a3344c04a55964ce9a28c934025e`](https://github.com/williamhsu218/goconnect/commit/822524581cd2a3344c04a55964ce9a28c934025e) 前进至 [`e2b01322ee7c23908ebcb4f20da8e64387ee5a2a`](https://github.com/williamhsu218/goconnect/commit/e2b01322ee7c23908ebcb4f20da8e64387ee5a2a)。从客户端使用的[固定地址](https://raw.githubusercontent.com/williamhsu218/goconnect/updates/appcast.xml)匿名读回的 XML 与发布附件逐字节相同。复核版本、最低系统、稳定渠道、下载地址、长度和两项签名。

## 验收范围与回退

- 本次未替换正式应用或网络服务。未在已安装新版上进行连接中的更新弹窗长停留、实际订阅定时请求、手机端显示或服务商账单比对。未执行需要额外权限或接管系统的进程分流、公司网络和 TUN 场景。AnyConnect UDP 历史偶发超时沿用已接受的非阻断范围。
- 保留 2.2.14（99）正式包和 2.2.13（98）回滚包。安装包回退不恢复用户数据。确认安装更新前请先保存草稿，安装会断开 VPN，更新后根据「诊断」提示升级网络服务。
- 构建、界面、隔离升级与公开回验记录保存在仓库外的私有目录 `GoConnect-QA/release-2.2.14-99-aosx9pXT`。
