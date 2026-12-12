# GoConnect 2.2.7（build 92）发布记录

2026 年 12 月 13 日发布为 [GitHub 正式最新版](https://github.com/williamhsu218/goconnect/releases/tag/v2.2.7)。[生产更新源](https://raw.githubusercontent.com/williamhsu218/goconnect/updates/appcast.xml) 已同步，公开回验通过。详见[更新说明](RELEASE_2.2.7.md)。

| 项目 | 结果 |
| --- | --- |
| 构建提交与 v2.2.7 标签指向 | `fc4be1186753a114393185599c74c3654307df9b` |
| 标注标签对象 | `ba7c5a75fcae2719f9a47ab9900f685da3b5f86d` |
| updates 提交 | `c1863eb79eb3309cd1a3d954c878af1e764c9ff2` |
| GitHub Release ID | 479837789 |
| 平台 | Apple Silicon，macOS 26.0 及以上 |

## 修复和构建检查

- 分流服务异常退出时会单独报告清理结果。确认清理完成后，应用等待主副传输进程退出，再允许重连。缺少确认仍保留保护。仅当本机 DNS 检查超时且会话和 DNS 配置仍有效时，才复查一次。
- 48 项 Python 测试、254 项 Swift 测试、Go 竞态检查和打包组件集成测试通过。隔离测试覆盖清理失败、线路重连、DNS 超时、错误应答和会话撤销。真实 TUN、已安装特权服务和需显式签名身份的子进程检查按环境条件跳过。
- 27 个签名目标均使用 Apple Development 团队 RX44JC39GB 和 Hardened Runtime，未经过 Apple 公证。正式包使用 stable 渠道，默认关闭自动检查，下载和安装由用户确认。
- 根据本次 ZIP 生成第三方源码包，核对 203 个文件、125 个 Go 模块、Sparkle 源码、Mihomo v1.19.34-goconnect2 的上游归档、锁文件、补丁和构建脚本。

## 隔离更新检查

独立签名的 UpdateQA 只使用临时数据和本机回环更新源。Sparkle 从 2.2.6（91）发现、下载和验证 2.2.7（92）。模拟 VPN 在线时完成下载，未保存的测试草稿阻止安装。清除草稿并确认后安装成功，新进程以单实例重启，175 个文件及链接与目标逐项一致。测试数据保留，新版可操作连接开关。

自动检查设置在冷启动后保留，无更新或取消错误提示后仍能操作连接。篡改更新源被拒绝，测试服务没有收到对应 ZIP 请求。生产包与旧客户端使用相同的 Ed25519 公钥。

## 公开回验

核对草稿与四个冻结附件后公开发布。匿名请求确认 GitHub 最新正式版、标签提交和发布说明，完整下载四个附件并逐字节比对。生产更新源以快进方式同步。curl 与 macOS URLSession 均从客户端固定地址读到相同的签名 XML。更新源与 ZIP 的 Ed25519 签名、版本、最低系统要求、地址和长度均已复验。

| 附件 | 字节数 | SHA-256 |
| --- | ---: | --- |
| GoConnect-2.2.7-macos-arm64.zip | 36525361 | `0776fed4c3d9a54e07d7d1133d6e41a20cb4196b72041dd6c8aa88ffa51acdd9` |
| GoConnect-2.2.7-third-party-sources.tar.gz | 227539914 | `0b4b479e400eb3460f276fa538acda100532f6a099ef6458ea2f24a2122ceacb` |
| appcast.xml | 1593 | `38c36fb73d9a6fc22f1cc7c36d19833fa2f6fbdc6625ba6232f67be1f4a4231f` |
| SHA256SUMS | 285 | `419cccbb14b4c811aba3f84980079ed5abf300d1d7f11e4a876d2629c716aa0e` |

## 本机范围

本机仍运行 2.2.6（91）。正式应用、VPN 会话及主配置、副连接配置和订阅文件在监测期间保持不变。手动更新后如「诊断」页提示升级网络服务，请按提示操作。真实双 VPN 的异常断开、重连、系统 DNS 和长时间运行留待手动更新后验收。

冻结的 2.2.7 与 2.2.6 应用 ZIP、签名更新源和校验回执保存在项目外私有目录 `goconnect-release-2.2.7`。本地正式与回滚保留包待实机验收后轮转。参见[发布规范](RELEASING.md)。
