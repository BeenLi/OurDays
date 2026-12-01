# Mac 版 DMG（App Store 之外的下载渠道）

Mac 版除了 Mac App Store，还提供一份 Apple 公证过的 DMG，挂在 [GitHub Release](https://github.com/BeenLi/OurDays/releases/latest) 和 ourdays.cn。两者是同一个 App（同一个 Bundle ID、同一个 iCloud 容器），数据和 iPhone 互通；同一台 Mac 上只能装其中一个。为什么这样做见 [decision 0003](plantree/plans/releases/decisions/0003-mac-dmg-direct-distribution.md)。

## 一次性准备（在出包的 Mac 上）

两种凭据任选其一：

**A. 云端 Developer ID 证书 + API 密钥公证（推荐）**：Xcode 里登录的 Admin 账号在 App Store Connect 勾了「访问云端管理的 Developer ID 证书」，导出时 Xcode 就用 Apple 云端托管的证书给 app 签名；公证用一把 App Store Connect API 密钥（`.p8` 放在 `~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8`，运行时带上 `ASC_KEY_ID` 和 `ASC_ISSUER_ID`）。API 密钥本身没有云端签名权限，所以默认只拿它公证；`ASC_SIGN_WITH_KEY=1` 才让签名也走密钥。本机没有 Developer ID 私钥，所以 DMG 外壳不签名；Gatekeeper 检查的是里面那个公证并 staple 过的 app。

**B. 本机 Developer ID 证书 + 公证凭据**：
1. 用**账户持有人**的 Apple ID 登录 Xcode → Settings → Accounts → Manage Certificates → 「+」→ Developer ID Application（Admin 建不了）。建好后导出 .p12 备份。
2. 在 account.apple.com 生成 App 专用密码，然后：
   ```bash
   xcrun notarytool store-credentials OurDays-notary --apple-id <Apple ID> --team-id 3SF92B92JF
   ```
有本机证书时，DMG 本身也会签名、公证、staple。

Developer ID 的 provisioning profile（带 iCloud 和推送）不用手动建：脚本带 `-allowProvisioningUpdates`，导出时 Xcode 会自动生成。

## 每次发版

```bash
ASC_KEY_ID=<KEY_ID> ASC_ISSUER_ID=<ISSUER_ID> \
NOTES_ZH="这一版修了什么" NOTES_EN="What changed" Scripts/release-mac-dmg.sh
```

脚本只在本机出包，不上传任何东西：

1. 用 `DIRECT_DISTRIBUTION` + 强化运行时归档 Release 版 Mac Catalyst（商店版的归档不受影响）。
2. 用 `Scripts/ExportOptions.DeveloperID.plist` 导出 Developer ID 签名的 app。
3. 核对 entitlements：iCloud 容器、Production 环境、CloudKit、推送（production）、沙盒、日历。缺一个就停，避免装上了却不同步。
4. 公证并 staple app，打 DMG（带「应用程序」快捷方式）；有本机证书时再给 DMG 签名、公证、staple；最后用 `spctl` 过一遍 Gatekeeper。
5. 写 `docs/site/mac/latest.json`（版本、build、下载地址、最低 macOS、SHA-256）。

结束时会打印发布命令，按顺序执行：

1. `gh release upload vX.Y build/mac-dmg/OurDays-X.Y.dmg --clobber`（GitHub Release，没有就先建）
2. `scp build/mac-dmg/OurDays-X.Y.dmg tencent:/usr/share/nginx/html/mac/`，再在服务器上复制一份成 `mac/OurDays.dmg`（README 和官网按钮用的固定链接）
3. `scp docs/site/mac/latest.json tencent:/usr/share/nginx/html/mac/latest.json`，并把这个文件提交到 main（GitHub 上的备份源）

先传 DMG 再更新 latest.json，App 就不会提示一个还下载不到的版本。

## 更新提示怎么工作

DMG 版启动和回到前台时（最多每 6 小时一次）读 `https://ourdays.cn/mac/latest.json`，读不到再读仓库里的 `docs/site/mac/latest.json`。`build` 比本机大就弹一次窗，点「下载」用浏览器打开 DMG，把新版拖进「应用程序」覆盖即可；点「以后再说」后同一个 build 不再弹。「我们」→「更多」里有常驻的「检查更新」。App Store 版不编译进这个开关（`DirectDistribution.isEnabled` 为 false），不会检查。

## 只想本地试打包

```bash
Scripts/release-mac-dmg.sh --skip-notarize
```

跳过公证，DMG 只能在本机打开（别的 Mac 会被 Gatekeeper 拦）。
