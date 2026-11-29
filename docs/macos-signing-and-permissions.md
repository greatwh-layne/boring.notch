# macOS 签名与隐私权限踩坑记录

> 适用范围：本机源码编译、二次开发的 boring.notch（bundle id `theboringteam.boringnotch`）
> 记录时间：2026-11-29
> 结论先行：**签名是权限的地基。签名不稳定、entitlements 不全、证书不被信任，都会表现为“系统设置里明明授权了，程序还是说没权限”。**

---

## 0. 三条铁律

1. **绝不用自制 entitlements 覆盖项目原有的。** 要么完整复制 `CODE_SIGN_ENTITLEMENTS` 指向的文件再追加，要么根本别指定 `--entitlements`（codesign 会保留已有签名里的权限）。
2. **用固定身份签名，不要 ad-hoc。** ad-hoc 的授权一重建就废，自签证书的身份标识是稳定的。
3. **自签证书必须设为「代码签名 → 始终信任」。** 不被信任的证书签出来的 app，TCC 会拒绝服务，而 UI 上的开关还显示为开启。

---

## 1. 为什么签名会影响权限（原理）

macOS 的 TCC（隐私权限数据库）不是按「文件路径」记账，而是按 **bundle id + designated requirement（DR）** 记账。DR 由签名决定：

| 签名方式 | DR 形态 | 二进制重建后 |
|---|---|---|
| ad-hoc (`codesign -s -`) | `identifier "x" and cdhash H"..."` | cdhash 变 → 授权作废，需重新勾选 |
| 自签证书 | `identifier "x" and certificate root = H"..."` | 证书不变 → 授权继续有效 |

所以：**ad-hoc 签名每次重建都会让辅助功能/日历/摄像头授权失效；换成固定证书后，只要证书不变，重建多少次都不用重新授权。**

补充两点容易忽略的：

- 沙盒权限（entitlements）是 **签名的一部分**，内容变了签名就变，权限也随之变化。
- 未被系统信任的证书，`SecTrustEvaluate` 失败，TCC 判定 app 签名不可信 → 拒绝授予服务。此时系统设置里的开关往往是「开」的，但实际无效，这是最容易误判的状态。

---

## 2. 事故记录

### 2.1 启动即崩溃：Library Validation

**症状**：双击无反应，或闪退；崩溃报告里 `fatalDyldError = 1`、`signal = SIGABRT`。

**日志关键行**：

```
Library not loaded: @rpath/MediaRemoteAdapter.framework/Versions/A/MediaRemoteAdapter
Reason: ... not valid for use in process:
        mapping process and mapped file (non-platform) have different Team IDs
```

**根因**：加了 `--options runtime`（hardened runtime）后 Library Validation 生效，要求所有被加载的动态库与主程序同 Team ID。内嵌的 MediaRemoteAdapter / Lottie / Sparkle 都是 ad-hoc 或第三方签名，Team ID 对不上，dyld 直接拒绝加载。

**修复**：主程序签名时带 `com.apple.security.cs.disable-library-validation`；同时保证所有内嵌组件用**同一身份**重新签名（由内向外逐层签，不要指望 `--deep`）。

---

### 2.2 辅助功能已授权，HUD 开关仍然是灰的

**症状**：系统设置 → 隐私与安全性 → 辅助功能 里 `Boring Notch` 已勾选，但 App 里「替换系统 HUD」的开关不可点；列表里也**看不到** `BoringNotchXPCHelper`。

**根因**：两层叠加。

1. 真正需要辅助功能的是**主 app 的 `CGEventTap`**（`MediaKeyInterceptor` 在主进程创建事件监听），TCC 条目自然记在主 app 名下；但开关的 gate 走的是 `XPCHelperClient.isAccessibilityAuthorized()` → XPC helper 里的 `AXIsProcessTrusted()`，检查的是 **helper 自己**。helper 作为内嵌 XPC service，TCC 会把它归到负责进程（主 app），它自己永远不会出现在列表里，于是恒返回 `false`。
2. 当时证书还没被信任（见 2.3）。

**修复**：

- `XPCHelperClient` 改为**以主 app 的信任状态为准**：`isAccessibilityAuthorized()` / `ensureAccessibilityAuthorization()` 先查主进程的 `AXIsProcessTrusted()`，helper 只作兜底。
- `requestAccessibilityAuthorization()` 改为主 app 内直接调 `AXIsProcessTrustedWithOptions(prompt: true)`，保证弹出的系统条目与列表里的名字一致。

**教训**：**XPC service 不能代表主 app 判断 TCC 权限。** 谁真正使用这个权限，就让谁来检查。

---

### 2.3 日历已授权，访问仍被拒（三重根因）

**症状**：系统设置 → 日历 里 `Boring Notch` 是开的，App 里日程仍为空；把开关关掉再打开也没用。

**根因一：entitlements 被覆盖。**
重签时用了自制的精简 entitlements（只有 3 个 hardened runtime 开关），把项目原有的 `boringNotch/boringNotch.entitlements` 整个盖掉了。原文件包含：

```
com.apple.security.app-sandbox
com.apple.security.personal-information.calendars
com.apple.security.device.camera
com.apple.security.automation.apple-events
com.apple.security.temporary-exception.apple-events
com.apple.security.temporary-exception.mach-lookup.global-name
com.apple.security.network.client / server
com.apple.security.files.*
```

在 ad-hoc 签名下这些条目不被真正校验，所以坏掉也看不出来；换成自签证书后系统开始认真检查，缺一项就拒一项（日历、摄像头、Apple Music 控制同时失效）。

**根因二：缺少 FullAccess 用途描述。**
代码用的是 macOS 14+ 的 `store.requestFullAccessToEvents()`，但 Info.plist 里只有旧键 `NSCalendarsUsageDescription`，缺：

```
NSCalendarsFullAccessUsageDescription
NSRemindersFullAccessUsageDescription
```

缺这两个键，请求会被静默打回，连授权弹窗都不会出现。

**根因三：证书未被信任。**
`security find-identity -p codesigning -v` 返回 `0 valid identities found`。TCC 无法通过信任评估 → 拒绝提供服务，而开关仍显示为开。

**修复**：

1. `scripts/BoringNotch.entitlements` 重写为「项目原始权限 + 三个 runtime 键」，不再凭空生成。
2. `project.pbxproj` 两处配置补上 `INFOPLIST_KEY_NSCalendarsFullAccessUsageDescription` / `INFOPLIST_KEY_NSRemindersFullAccessUsageDescription`；已安装包与 DerivedData 产物里的 Info.plist 同步补齐。
3. 信任证书：
   ```bash
   security add-trusted-cert -r trustRoot -p codeSign \
     -k ~/Library/Keychains/login.keychain-db \
     ~/Library/Application\ Support/BoringNotchSigning/cert.pem
   ```
   之后 `security find-identity -p codesigning -v` 应为 `1 valid identities found`。

---

### 2.4 沙盒的副作用（换证书后才暴露）

**现象**：补全 entitlements（其中含 `app-sandbox = true`）并换成自签证书后，沙盒**真正生效**了：`~/Library/Containers/theboringteam.boringnotch/` 被创建，`~/Library/Preferences/theboringteam.boringnotch.plist` 被系统**移进**容器，App 里所有设置看起来“被重置”。

**为什么以前没事**：ad-hoc 签名没有 team id，沙盒本来就没真正启用，app 一直以“事实上的非沙盒”运行。

**为什么必须回退**：沙盒进程读不到 `~/.multica/config.json`，Multica 卡片会直接失效；同时外部 CLI 调用也受限。

**处理**：

- `scripts/BoringNotch.entitlements` 里**显式不启用** `app-sandbox`，日历权限改由 TCC + UsageDescription 控制。
- 被移进容器的偏好设置已拷回 `~/Library/Preferences/`（30 个键，`multicaWorkspaceIDs`、`hudReplacement` 等都在）。

**教训**：**改签名方式会改变沙盒是否生效，这会连带影响数据目录位置。** 数据“丢失”时先去 `~/Library/Containers/<bundle-id>/Data/Library/Preferences/` 找一找。

---

## 3. 现在的工具链

### 3.1 签名身份

| 项目 | 值 |
|---|---|
| 证书名称 | `Boring Notch Local Signing` |
| Subject | `CN=Boring Notch Local Signing, OU=LAYNEZHANG` |
| 有效期 | 至 2036-11-26 |
| 证书根 hash | `d05c5d7991a7fd7ca2f6a5d20b5e1be5a2c06ffc` |
| 证书材料 | `build/signing/{cert.pem,key.pem,cs.cnf}`（`build/` 不进版本库，含私钥） |
| 备份位置 | `~/Library/Application Support/BoringNotchSigning/`（`key.pem` 权限 600） |

> `key.pem` 丢失就只能重建证书，DR 会变，所有授权需要重来一次。建议另存到密码管理器。

#### 从零重建签名身份

```bash
cd build && mkdir -p signing && cd signing
cp ../../scripts/cs.cnf .
openssl req -x509 -newkey rsa:2048 -keyout key.pem -out cert.pem \
  -days 3650 -nodes -config cs.cnf
# 注意必须用 -legacy：OpenSSL 3 默认的 p12 加密 macOS 的 security 不认
openssl pkcs12 -export -legacy -inkey key.pem -in cert.pem \
  -out cert.p12 -passout pass:bnlocal -name "Boring Notch Local Signing"
security import cert.p12 -k ~/Library/Keychains/login.keychain-db \
  -P bnlocal -T /usr/bin/codesign -T /usr/bin/security
security add-trusted-cert -r trustRoot -p codeSign \
  -k ~/Library/Keychains/login.keychain-db cert.pem
security find-identity -p codesigning -v   # 应显示 1 valid identities found
rm cert.p12                                 # 已导入，含私钥的 p12 不必留存
```

### 3.2 脚本

| 脚本 | 作用 |
|---|---|
| `scripts/resign.sh <app>` | 按「内层二进制 → framework → XPC → 主二进制 → bundle」逐层重签，主 app 用 `scripts/BoringNotch.entitlements`，helper 用它自己的 entitlements；末尾校验签名、DR 与 entitlements |
| `scripts/manual_build.py [--install]` | 不依赖 `xcodebuild` 的编译+链接+签名，产物 `build/manual/Boring Notch.app` |
| `scripts/launchd-build.sh` | 完整 `xcodebuild` 构建 + 安装，签名步骤调用 `resign.sh` |

> `build/` 目录整体在 `.gitignore` 里（构建产物），所以脚本的真实文件放在 `scripts/`，
> `build/resign.sh`、`build/manual_build.py` 等都是指向 `scripts/` 的软链，两种路径都能直接用。

身份解析顺序：`$BN_SIGN_IDENTITY` → `Boring Notch Local Signing` → 回退 ad-hoc（会打印警告）。

### 3.3 两个权限文件

- `boringNotch/boringNotch.entitlements`：项目原始权限（沙盒、日历、摄像头、AppleEvents…），**上游维护，不要改**。
- `scripts/BoringNotch.entitlements`：本机重签实际使用的版本 = 原始权限 + 三个 `com.apple.security.cs.*` 键，且刻意不含 `app-sandbox`。**项目原始文件若变更，这里要同步。**

---

## 4. 排查手册

| 症状 | 先查什么 | 判据 / 处理 |
|---|---|---|
| 双击无反应、闪退 | `ls -lt ~/Library/Logs/DiagnosticReports/`，看最新 `.ips` 的 `termination.reasons` | 出现 `Library not loaded` / `different Team IDs` → Library Validation，补 `disable-library-validation` 并统一身份重签 |
| 系统已授权但功能不可用 | `codesign -dvvv <app> \| grep Authority`；`security find-identity -p codesigning -v` | 显示 `adhoc` 或 `0 valid identities` → 改用固定证书并信任 |
| 授权开关开了但实际被拒 | `codesign -d --entitlements - <app>` | 缺 `personal-information.calendars` 等关键项 → 恢复完整 entitlements |
| 日历不弹窗、直接失败 | `plutil -p <app>/Contents/Info.plist \| grep -i calendar` | 缺 `NSCalendarsFullAccessUsageDescription` → 补键重建 |
| 权限列表里找不到 XPC helper | 检查代码里是谁在调用 `AXIsProcessTrusted()` | helper 不应代表主 app 判断，改为主进程判断 |
| 设置“全部重置” | `ls ~/Library/Containers/<bundle-id>/Data/Library/Preferences/` | 沙盒状态变化导致 prefs 迁移，拷回 `~/Library/Preferences/` |
| 想确认签名是否稳定 | `codesign -d -r- <app>` | DR 出现 `cdhash` → 不稳定；出现 `certificate root = H"..."` → 稳定 |

常用检查命令：

```bash
# 签名与身份
codesign -dvvv "/Applications/Boring Notch.app" 2>&1 | grep -E "Identifier|Authority|flags="
codesign -d -r- "/Applications/Boring Notch.app" 2>&1 | tail -1

# entitlements
codesign -d --entitlements - "/Applications/Boring Notch.app" 2>/dev/null

# 完整校验（含嵌套组件）
codesign --verify --deep --strict --verbose=2 "/Applications/Boring Notch.app"

# 信任状态
security find-identity -p codesigning -v
```

---

## 5. 本次改动的文件清单

| 文件 | 改动 |
|---|---|
| `scripts/resign.sh` | 新增：逐层重签，固定身份，entitlements 分派，末尾自检 |
| `scripts/BoringNotch.entitlements` | 新增：原始权限 + 三个 runtime 键，不含 app-sandbox |
| `build/signing/` | 新增：自签证书材料（`cs.cnf` / `cert.pem` / `key.pem`） |
| `scripts/manual_build.py` | 改：签名调用 `resign.sh`；去掉会被安全策略拦截的递归删除；修 `import time` 作用域问题 |
| `scripts/launchd-build.sh` | 改：签名步骤改为调用 `resign.sh`；安装后不再二次重签（`ditto` 已保留签名） |
| `boringNotch/XPCHelperClient/XPCHelperClient.swift` | 改：辅助功能判定以主 app 为准，helper 兜底 |
| `boringNotch.xcodeproj/project.pbxproj` | 改：补 `NSCalendarsFullAccessUsageDescription` / `NSRemindersFullAccessUsageDescription` |

---

## 6. 禁忌清单

1. **不要**用 `codesign --deep -s - -i <identifier>`：`-i` 会把内嵌 XPC helper 的 identifier 覆盖成主 app 的，helper 的权限判定随之错乱。
2. **不要**在重签时随意指定 `--entitlements`：不指定时 codesign 会保留原有权限，指定就必须给全。
3. **不要**用 `--timestamp` 给自签证书签名：自签没有可信时间戳服务，用 `--timestamp=none`。
4. **不要**指望 `killall` / `pkill` / AppleScript 在受限环境里能退出 app（本机助手沙箱下全部无效，只能手动退出）。
5. **不要**在 app 运行中直接覆盖 `/Applications` 里的二进制并立刻拉起：容易出现旧进程被复活的假崩溃。
6. **不要**删除 `~/.multica/` 或 `~/Library/Application Support/BoringNotchSigning/`——前者是 Multica 卡片的数据源，后者是签名身份的唯一副本。
