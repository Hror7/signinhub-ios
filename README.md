# 签到中心 · SigninHub for iOS

SigninHub(原安卓版:`github.com/Ayanguser/SigninHub`,CC BY-NC-SA 4.0)的 iOS 移植版。
原生壳(SwiftUI + WKWebView)承载同一套 PWA 前端(`Resources/Web`),本地路由与
9 家平台签到协议用 Swift 重写,数据全部留在本机。

> 许可证沿用上游 **CC BY-NC-SA 4.0(署名-非商用-相同方式共享)**:
> 禁止任何商业用途;衍生须署名原作者并以相同许可开源。

---

## 构建(免签名 IPA)

**Windows/Linux 上无法编译 iOS 应用**——必须用 Apple 工具链。两条路:

### A. GitHub Actions(推荐,零本地环境)

1. 把本目录(`SigninHub-iOS/`)推到你自己的 GitHub 仓库;
2. Actions 里 `build-ipa` 工作流自动跑:macOS runner 上 `xcodegen` 生成工程 →
   `xcodebuild ... CODE_SIGNING_ALLOWED=NO` 免签名编译 → 打包 `SigninHub-unsigned.ipa`;
3. 构建完成后在 Actions 页面的 Artifacts 里下载 IPA。

### B. 本地 Mac

```bash
brew install xcodegen
xcodegen generate
xcodebuild -project SigninHub.xcodeproj -scheme SigninHub \
  -sdk iphoneos -configuration Release -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" build
mkdir -p Payload && cp -R build/Release-iphoneos/SigninHub.app Payload/
zip -qry SigninHub-unsigned.ipa Payload && rm -r Payload
```

### 安装(给未签名 IPA 签名)

| 方式 | 说明 |
|---|---|
| Sideloadly / AltStore / SideStore | 用免费 Apple ID 签,7 天续签 |
| TrollStore | 免签直装(需对应 iOS 版本) |
| 自有开发者证书 | `codesign` / Xcode 重签,`ldid` 亦可 |

---

## 架构(与安卓版逐层对应)

```
SigninHub-iOS/
├─ project.yml               XcodeGen 工程定义(免签名配置)
├─ Resources/Web/            PWA 前端(index.html / app.js / app.css,与安卓 assets 同源)
├─ Sources/
│  ├─ App/                   SwiftUI 入口 / WKWebView 壳 / fetch shim + SignHubApi 桥 / uiPatch
│  ├─ Core/
│  │  ├─ LocalApi.swift      /api/* 路由(对应 LocalApi.kt,契约逐字段对齐)
│  │  ├─ Settings.swift      AppSettings + 加密存取(对应 Settings.kt)
│  │  ├─ HistoryStore.swift  签到记录(对应 HistoryStore.kt;JSON 文件版)
│  │  ├─ CheckinGate.swift   同账号互斥闸门(对应 CheckinGate.kt)
│  │  ├─ SecretBox.swift     Keychain + AES-GCM 凭据加密(对应 SecretBox.kt)
│  │  ├─ MultiAccounts.swift 五家多账号存储(对应 MultiAccounts.kt / WbMulti.kt)
│  │  ├─ Notify.swift        webhook 推送(对应 Notify.kt)
│  │  ├─ AutoCheckin.swift   自动签到执行体与调度(对应 CheckinRunner/AutoCheckinScheduler)
│  │  └─ (JSONKit/SHHTTP/LocalEnv/CheckinResult 基础件)
│  ├─ Providers/
│  │  ├─ LocalCheckin.swift      Trae / Qoder / MiniMax 签到协议(对应 LocalCheckin.kt)
│  │  ├─ WorkBuddy.swift         WB 签到/资产/成长中心(对应 WbMulti/WbAssets/WbGrowth.kt)
│  │  └─ HuaweiZhipuQianfan.swift 华为/智谱/百度千帆(对应各 *Checkin.kt)
│  └─ Login/                  App 内网页登录(Cookie 采集)+ 多账号管理 UI
└─ .github/workflows/build-ipa.yml
```

桥协议与安卓完全同构:页面 `fetch('/api/…')` → shim → `SignHubApi.requestAsync` →
`LocalApi.handle` → `__signhubResolve` 回灌;前端 `app.js` 零改动。

---

## 与安卓版的差异(iOS 平台限制或 v1 简化)

1. **后台准点签到**:安卓用精确闹钟 + 前台服务;iOS 不允许。
   iOS 版策略:App 在前台时到点自动签;后台时到点发本地通知提醒打开 App,
   另注册 BGAppRefreshTask 尽力补跑(系统可能推迟数分钟)。
2. **登录回填**:Trae/华为/智谱/百度/MiniMax 支持 App 内网页登录自动采集 Cookie;
   **WorkBuddy 与 Qoder 的 device-flow 授权登录尚未移植**——在设置页手动粘贴
   token/refreshToken 使用(安卓 README 也支持此路径)。
3. **华为静默重登**:安卓用隐藏 WebView 走 302;iOS v1 为纯 HTTP 尝试,失败时
   提示重新登录。
4. **凭据加密**:安卓 Keystore+AES/GCM;iOS Keychain 存密钥 + CryptoKit AES-GCM,
   格式独立(`enc:v1:` 前缀),不与安卓数据互通。
5. 豆包(V2.75 起搁置)与安卓版一致,不启用。

## 首次使用

1. 安装并打开 App → 「配置」→ 各平台「登录主账号」(或手动粘贴凭据);
2. 点「测试签到」确认凭据可用(不写记录);
3. 打开「每日自动签到」并允许通知权限。

## 环境要求

- Xcode 15+(iOS 16 SDK),构建目标 iOS 16.0;
- XcodeGen(仅生成工程时需要)。
