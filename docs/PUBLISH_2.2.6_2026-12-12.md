# GoConnect 2.2.6（build 91）发布记录

2026 年 12 月 12 日已发布为 [GitHub 正式最新版](https://github.com/williamhsu218/goconnect/releases/tag/v2.2.6)，[签名更新源](https://raw.githubusercontent.com/williamhsu218/goconnect/updates/appcast.xml) 已同步并通过匿名回验。主 VPN 在线时可以选择其他已保存的公司副线路，详见[使用说明](COMPANY_LINE_SELECTION_2026-12-12.md)。

| 项目 | 值 |
| --- | --- |
| 构建提交与 v2.2.6 标签指向 | `ed25fb7721fd335087d34b955daa9eb4fc92b93a` |
| 标注标签对象 | `b07ff56310424e2767007b61fb806a1160a36e13` |
| updates 提交 | `d3b20fa12be2fffdb923fe4675510475008f7da1` |
| GitHub Release ID | 479031243 |
| 平台 | Apple Silicon，macOS 26.0 及以上 |

## 构建与隔离验收

- 从上述提交执行团队签名构建。48 项 Python 测试、253 项 Swift 测试、Go 竞态检测、Mihomo 回归和打包运行时测试通过。27 个签名目标均使用 Apple Development 团队 RX44JC39GB，启用 Hardened Runtime，未经过 Apple 公证。旧版与新版更新公钥一致。
- 本地回环测试中，OpenConnect 通过同一个受限代理完成默认网关、备用网关、默认网关三次认证。Mihomo 测试确认公司连接多次接入和阻断期间，主线路的 TCP 流保持可用。安装服务、真实 TUN 和需要指定签名环境的子进程检查等按条件跳过。
- 独立签名的 UpdateQA 使用临时数据和本机回环更新源。Sparkle 从 2.2.5（90）实际发现、下载和验签 2.2.6（91）。模拟 VPN 仍在线时下载完成，未保存的测试草稿阻止安装。清除测试草稿并确认后，应用安装并以新进程单实例重启，175 个文件及链接与目标逐项一致，隔离数据完整，新版本可操作连接开关。
- 自动检查设置在冷启动后保留，无更新或取消错误提示后仍可操作连接。篡改更新源被拒绝，服务端未收到对应 ZIP 请求。生产包默认关闭自动检查，下载和安装需用户确认。
- 依据冻结 ZIP 展开的应用生成第三方源码包，逐项核对 203 个归档文件及 125 个 Go 模块，校验 Sparkle 源码和 Mihomo v1.19.34-goconnect2 上游归档、锁文件、补丁与构建脚本。

## 公开回验

先核对草稿标签、说明及四个附件的名称、字节数和 SHA-256。发布后确认 GitHub 正式版状态、最新版跳转及标注标签对应的源码提交。匿名完整下载以下四个附件，逐字节比较均一致。公开回验通过后，复核旧更新源签名和 build，再以快进方式推送已签名的 XML。

| 附件 | 字节数 | SHA-256 |
| --- | ---: | --- |
| GoConnect-2.2.6-macos-arm64.zip | 36521511 | `5aa387238a2e33bd4482fd569c8c471c6e9f127fd503ff4154a747ee87413b01` |
| GoConnect-2.2.6-third-party-sources.tar.gz | 227539865 | `6e729fe6beb7deb9843c43f89efc4b4ce0eb9bd2fe3f1a756004a17cd53e9021` |
| appcast.xml | 1582 | `c62062b937d4da289c54cdac7a935d1099a02d75337f9f66fb61a24b0a4477c2` |
| SHA256SUMS | 285 | `835fc731a239835d521f98bc5093595e7396f4352341da9cbf36fef30b72f879` |

curl 与 macOS URLSession 匿名读取客户端固定地址，均与发布附件逐字节一致。更新源和 ZIP 的 Ed25519 签名均通过验证。正式渠道、版本 2.2.6、build 91、最低系统版本、下载地址与包长均匹配。

## 本机状态与待验收项

发布完成时，本机仍运行 2.2.5（90）。主副 VPN 和服务进程未更换，主配置、公司副连接配置及订阅文件内容未变。维护者手动更新后再验收真实公司线路切换、系统分流及内网访问。如「诊断」提示网络服务需要升级，请先按提示升级。

冻结的应用 ZIP、上一正式版 ZIP 和原始回执保存在项目外私有目录 `goconnect-release-2.2.6`。本地正式与回滚保留包待实机验收后轮转。参见[发布规范](RELEASING.md)。
