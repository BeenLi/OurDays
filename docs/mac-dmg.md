# Mac 版 DMG（App Store 之外的下载渠道）

Mac 版除了 Mac App Store，还提供一份 Apple 公证过的 DMG，挂在 [GitHub Release](https://github.com/BeenLi/OurDays/releases/latest) 和 ourdays.cn。两者是同一个 App（同一个 Bundle ID、同一个 iCloud 容器），数据和 iPhone 互通；同一台 Mac 上只能装其中一个。为什么这样做见 [decision 0003](plantree/plans/releases/decisions/0003-mac-dmg-direct-distribution.md)。

## 一次性准备（在出包的 Mac 上）

1. **Developer ID 证书**：Xcode → Settings → Accounts → 团队 3SF92B92JF → Manage Certificates → 「+」→ Developer ID Application。只有账号持有人能建。
2. **公证凭据**：在 account.apple.com 生成一个 App 专用密码，然后：
   ```bash
   xcrun notarytool store-credentials OurDays-notary --apple-id <Apple ID> --team-id 3SF92B92JF
   ```
   密码只存在本机钥匙串里，脚本按 `OurDays-notary` 这个名字取。
3. Developer ID 的 provisioning profile（带 iCloud 和推送）不用手动建：脚本带 `-allowProvisioningUpdates`，Xcode 第一次导出时会自动生成。

## 每次发版

```bash
NOTES_ZH="这一版修了什么" NOTES_EN="What changed" Scripts/release-mac-dmg.sh
```

脚本只在本机出包，不上传任何东西：

1. 用 `DIRECT_DISTRIBUTION` + 强化运行时归档 Release 版 Mac Catalyst（商店版的归档不受影响）。
2. 用 `Scripts/ExportOptions.DeveloperID.plist` 导出 Developer ID 签名的 app。
3. 核对 entitlements：iCloud 容器、Production 环境、CloudKit、推送（production）、沙盒、日历。缺一个就停，避免装上了却不同步。
4. 公证并 staple app，打 DMG（带「应用程序」快捷方式），给 DMG 签名、公证、staple，再用 `spctl` 过一遍 Gatekeeper。
5. 写 `docs/site/mac/latest.json`（版本、build、下载地址、最低 macOS、SHA-256）。

结束时会打印发布命令，按顺序执行：

1. `gh release upload vX.Y build/mac-dmg/OurDays-X.Y.dmg --clobber`（GitHub Release，没有就先建）
2. `scp build/mac-dmg/OurDays-X.Y.dmg tencent:/usr/share/nginx/html/mac/`
3. `scp docs/site/mac/latest.json tencent:/usr/share/nginx/html/mac/latest.json`，并把这个文件提交到 main（GitHub 上的备份源）

先传 DMG 再更新 latest.json，App 就不会提示一个还下载不到的版本。

## 更新提示怎么工作

DMG 版启动和回到前台时（最多每 6 小时一次）读 `https://ourdays.cn/mac/latest.json`，读不到再读仓库里的 `docs/site/mac/latest.json`。`build` 比本机大就弹一次窗，点「下载」用浏览器打开 DMG，把新版拖进「应用程序」覆盖即可；点「以后再说」后同一个 build 不再弹。「我们」→「更多」里有常驻的「检查更新」。App Store 版不编译进这个开关（`DirectDistribution.isEnabled` 为 false），不会检查。

## 只想本地试打包

```bash
Scripts/release-mac-dmg.sh --skip-notarize
```

跳过公证，DMG 只能在本机打开（别的 Mac 会被 Gatekeeper 拦）。
