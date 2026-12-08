# GoConnect 2.2.5（build 90）发布记录

2026 年 12 月 8 日已发布为 GitHub stable/latest，签名应用内更新源已同步并通过匿名回验。 [GitHub Release](https://github.com/williamhsu218/goconnect/releases/tag/v2.2.5) · [生产更新源](https://raw.githubusercontent.com/williamhsu218/goconnect/updates/appcast.xml)

| 项目 | 值 |
| --- | --- |
| 修复提交 | 24b8c28 |
| 构建提交 | 2aa0db0c13920a59847856f9a515eea959d8279c |
| 标注标签对象 | 3c782d5e9d43483bef7e3588966920b3bf12b7fa |
| 更新源提交 | 140a8a7383d56ae556428c5c0c8fa1a9c1385ee8 |
| GitHub Release ID | 473179660 |
| 平台与签名 | Apple Silicon，macOS 26.0 及以上，Apple Development 团队 RX44JC39GB，Hardened Runtime，未经过 Apple 公证 |

## 验收

- 团队签名构建通过 48 项 Python 测试、247 项 Swift 测试、Go 竞态检查、Mihomo 回归与包内运行组件集成测试。核对了 IPv4-only 直连解析、双栈、公司 DNS、代理解析失败保护及进入 TUN 的 ICMP Echo 丢弃行为。
- 完整检查跳过了需要专用已安装环境的系统路由测试。另用两个正式包进行本机回环对照，2.2.4 和 2.2.5 的签名 App 子进程测试均有相同的 8 个用例因进程识别失败而未通过。真实网页、直连 App、系统 DNS 和 TUN 流量待手动安装后验收。
- 在独立签名的 UpdateQA 环境，2.2.4（89）的 Sparkle 更新器发现并下载 2.2.5（90），验签、安装后自动单实例重启。已核对更新后的全部 175 个文件及链接与目标包一致，隔离数据完整。模拟 VPN 仍在线时成功下载，草稿阻止安装，清除草稿后可手动安装。
- 篡改的更新源在请求安装包前被拒绝。冷启动恢复了自动检查设置，无更新和失败退出后均可继续使用连接操作。
- 从冻结 ZIP 的 App 生成对应的第三方源码，比较归档内 203 个文件与归档前的 SHA-256，并核对 125 个 Go 模块、Mihomo v1.19.34-goconnect2 锁文件、上游归档和补丁。

## 公开回验

草稿阶段核对了标签提交、四个附件的名称、大小和 SHA-256。正式发布后，通过匿名请求确认 stable/latest，完整下载应用 ZIP、appcast.xml 和 SHA256SUMS，三个文件均与冻结附件逐字节一致。第三方源码包的 GitHub 全包 SHA-256 与冻结值一致，另匿名下载并核对首部、中段和尾部三个区间，未重新完整下载。通过 macOS URLSession 和支持压缩响应的 curl 匿名访问固定生产 URL，返回同一份签名 XML，更新源及 enclosure 的 ZIP 均通过 Ed25519 验签。

| 附件 | 字节数 | SHA-256 |
| --- | ---: | --- |
| GoConnect-2.2.5-macos-arm64.zip | 36487901 | ee7d2e01d5b984df3b082e31cac5055012e6733bbfb2e008e3c215626dda51b8 |
| GoConnect-2.2.5-third-party-sources.tar.gz | 227539972 | 66403318d0d586b675a90c267b3c63fb608c7191d39b349afe1b206cfa438f07 |
| appcast.xml | 1477 | 0678e2de03a044deff0933c61fcc7e84870bfcd303d6c5f2d9145e3b91818e46 |
| SHA256SUMS | 285 | 2d29fd86518df6bbda386385c800cdc18eec3230e8d10a20b7b749f2bb29156b |

## 本机状态

本机仍运行 2.2.4（89），隔离更新前后应用进程相同，网络服务保持连接。维护者自行更新后验收本机网络；诊断页如提示升级网络服务，请完成服务升级后再验证直连和 TUN 流量。

冻结 ZIP 与回验记录保存在项目外的私有目录 goconnect-release-2.2.5。本地正式和回滚保留包待实机验收后轮转。 [发布规范](RELEASING.md)
