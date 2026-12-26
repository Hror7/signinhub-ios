# SigninHub iOS（签到中心）

开源项目 [SigninHub](https://github.com/Ayanguser/SigninHub)（作者 Ayanguser，
CC BY-NC-SA 4.0）的 iOS 移植版，个人非商业使用。目标设备 iOS 16.2，
通过 TrollStore（巨魔）安装未签名 IPA。部署目标 iOS 15.0。

界面与 Swift 代码为重新实现（WKWebView + 自有 Web UI + JS 桥），
签到协议逻辑参考原项目 Android 源码。凭据只存本机 iOS 钥匙串，
配置与签到记录存 App 沙盒 JSON，不上传任何服务器。

## 已实现

- 首页卡片、一键签到、单平台签到/测试、今日状态
- 多账号（每家可加多个账号，独立凭据、独立记录）
- 签到记录、统计（连签天数/累计成功/累计积分/本月天数）、26 周热力图
- 网页登录采集 Cookie / localStorage token（保存凭据按钮）
- 每日提醒通知、BGAppRefreshTask 后台刷新尝试、打开 App 自动补签
- 凭据自动续期回写：Trae session 换 token、Qoder drt- 续期、智谱 refresh

### 平台签到协议（按原源码实现）

| 平台 | 状态 | 说明 |
|---|---|---|
| WorkBuddy | ✅ | checkin-activity-status + daily-checkin；国际版无活动如实提示 |
| Trae Solo | ✅ | status + claim，session 自动换 token，9074 风控文案 |
| Qoder | ✅ | campaigns 领取，drt- 自动续期回写 |
| MiniMax Code | ✅ | x-signature / yy 签名，status + claim |
| 华为码道 | ✅ 简化版 | delivery → 事件上报 → claim → confirm → 回读；会话 30~60 分钟过期需重登 |
| 智谱清言 | ⚠️ 需填 APP_SECRET | 签名算法已实现，密钥常量在原仓库 `ZhipuCheckin.kt`，填入配置一次即可 |
| 百度搭子 DuMate | ✅ | loginBonusInfo + loginBonus，Cookie + csrftoken |
| 豆包 | ❌ | 原项目已搁置（WebView 签名风控），返回明确未实现 |
| TeleAgent / 小浣熊 / Loomy / AStudio | ❌ | 当前源码快照无实现，返回明确未实现，不伪造成功 |

WorkBuddy 成长中心/资产页暂未移植（接口返回明确错误），签到不受影响。

### iOS 做不到的安卓功能

精确闹钟、开机自启、保活、应用内 OTA 自安装、无障碍/电池设置——
对应桥方法已改为无操作或明确提示。替代方案：

1. 每日提醒通知（配置页设时间）
2. 后台刷新（系统调度，不保证准点）
3. **推荐**：「快捷指令」→ 自动化 → 每天固定时间 → 打开本 App。
   打开后会自动补签当天未签的平台。

## 用 GitHub Actions 编译 IPA

本地不需要 Mac：

1. 在 GitHub 新建一个仓库（建议私有），把本目录全部文件推上去。
2. 打开仓库的 **Actions** 页，运行 **Build IPA (unsigned, TrollStore)**
   工作流（推 main 分支也会自动跑）。
3. 跑完后在该次运行的 **Artifacts** 里下载 `SigninHub-ipa`，
   解压得到 `SigninHub.ipa`。

工作流在 macos runner 上用 `CODE_SIGNING_ALLOWED=NO` 编译 Release，
把 `Payload/*.app` 打包成未签名 IPA。

有 Mac 的话也可以直接用 Xcode 打开 `SigninHubiOS.xcodeproj` 编译。

## 用 TrollStore 安装（iOS 16.2）

1. 把 `SigninHub.ipa` 传到 iPhone（隔空投送/文件 App/微信文件均可）。
2. 用 TrollStore 打开该 IPA 安装（或在 TrollStore 里点 + 选择文件）。
3. 打开「签到中心」，允许通知权限。
4. 到「配置」页逐家添加账号：点「网页登录」在站内登录后点右上角
   「保存凭据」，或手动粘贴 token/Cookie。
5. 回首页点「测试」逐家验证，通了再用一键签到。
6. 建议按上文设一个快捷指令自动化，每天定时打开 App 补签。

覆盖安装新版本时数据不丢（同 bundle id 直接装）。

## 逐平台测试要点

- **WorkBuddy**：accessToken 必填；国际版账号会提示无签到活动，属正常。
- **Trae**：优先填 session（约 14 天）让它自动换 token；设备号生成后
  不要改；报 9074 是风控，等 12~24 小时，不要反复点测试。
- **Qoder**：优先填 drt- refreshToken（约一年）；活动每日 10:00 刷新，
  10 点前签可能显示无可领活动。
- **MiniMax**：网页登录后保存凭据会自动抓 `_token`；401 就是 token 过期重登。
- **华为**：会话过期很快，签到前先网页登录采集一次成功率最高。
- **智谱**：先填 APP_SECRET（原仓库 `ZhipuCheckin.kt` 里的常量），
  Cookie 必须是登录态（游客态会明确报错）。
- **百度搭子**：Cookie 必须含 BDUSS 与 bce-user-info。

## 许可

CC BY-NC-SA 4.0，署名原作者 Ayanguser，非商业，相同方式共享。
见 [NOTICE.md](NOTICE.md)。
