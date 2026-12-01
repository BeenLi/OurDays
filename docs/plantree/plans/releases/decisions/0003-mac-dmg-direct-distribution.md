# Decision 0003 — Mac 版另出一份公证过的 DMG，用 latest.json 提示更新

- **日期**：2026-12-01　**状态**：Accepted　**PR**：#93

## 背景（原本的工作方式）
- Mac 版（Mac Catalyst）只走 Mac App Store：归档后用 Apple Distribution 签名上传，等 App Review。审核慢的时候，修好的版本要等好几天才能到用户手里。
- 项目开源、没有服务器，但 GitHub 上一直没有能直接下载安装的 Mac 版。

## 决策
1. **同一份代码、同一个 Bundle ID、同一个 CloudKit 容器（Production）**，另外归档一份 Developer ID 签名的版本，打成 DMG 放在 GitHub Release 和 ourdays.cn。和 iPhone、商店版 Mac 的数据照常互通。流程在 `Scripts/release-mac-dmg.sh`：归档 → Developer ID 导出 → 核对 iCloud / 推送 / 沙盒 entitlements → 公证并 staple app → 打 DMG → 签名、公证并 staple DMG → 写 `docs/site/mac/latest.json`。
2. 这份归档额外打开两个开关，只在命令行传，不改工程里的 Release 配置，所以商店版的归档完全不变：`DIRECT_DISTRIBUTION`（打开更新检查）和 `ENABLE_HARDENED_RUNTIME=YES`（公证要求）。
3. **更新提示不接 Sparkle**，自己读一份 JSON：`DirectDistributionUpdater` 启动和回到前台时（最多 6 小时一次）依次读 `https://ourdays.cn/mac/latest.json` 和仓库里的 `docs/site/mac/latest.json`，`build` 比本机大就弹一次窗（点「以后再说」后同一个 build 不再弹），设置「更多」里常驻「检查更新」。点下载只是用浏览器打开 DMG 链接，由用户拖进「应用程序」替换。
4. 下载链接只接受 https 且主机在 `DirectDistributionUpdatePolicy.trustedDownloadHosts` 里（GitHub、ourdays.cn），被改过的 JSON 也指不到别人的 DMG。
5. DMG 版不弹 App Store 评分（没有商品页可评）。

## 备选与理由
- **Sparkle**：Sparkle 的界面和安装器是 AppKit，Mac Catalyst 进程里用不了，要另包一个 AppKit bundle 插件，在沙盒下还要配它的 XPC 安装服务；而项目目前零第三方依赖。好处（静默下载、自动替换）对一年几次的更新来说不值这些代价，以后真需要再换。
- **只放 GitHub Release**：国内下载 GitHub 资源很慢、raw.githubusercontent.com 经常连不上，大部分用户在国内，所以 DMG 和 latest.json 以 ourdays.cn 为主，GitHub 为备份。
- **给 DMG 版换一个 Bundle ID**：可以和商店版并存，但它就成了另一个 App，要新的 App ID、iCloud 授权和推送配置；同一个 Bundle ID 才能保证两种安装方式数据完全一样。代价见下。

## 影响
- 同一台 Mac 上商店版和 DMG 版只能留一个：Bundle ID 相同，后装的会覆盖先装的。下载页写明了这一点。
- 每次发 Mac 新版本，除了提交商店，还要跑一次脚本，把 DMG 传到 GitHub Release 和 ourdays.cn，再更新 latest.json；步骤在 `docs/mac-dmg.md`。
