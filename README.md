<div align="center">

<img src="web/og.png" alt="Ringgo" width="640">

# Ringgo

**屏幕上圈一下，就搜到了。**
*Circle anything on your screen to search — right on your Mac.*

一个常驻 macOS 菜单栏的「圈选搜索」工具：一个热键定住屏幕，圈一下、划一下、点一下，
就能用 Google 搜索、Lens 识图、翻译、扫码。

[![macOS](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Release](https://img.shields.io/github/v/release/p2o51/Ringgo?color=4285F4)](https://github.com/p2o51/Ringgo/releases/latest)
[![License](https://img.shields.io/badge/license-PolyForm%20Noncommercial-34A853)](LICENSE.md)
![Swift](https://img.shields.io/badge/Swift-SwiftUI%20+%20AppKit-EA4335?logo=swift&logoColor=white)

[下载](https://github.com/p2o51/Ringgo/releases/latest) · [开发文档](docs/DEVELOPMENT.md) · [名字的由来](#-名字的由来)

</div>

---

## 这是什么

Ringgo 把手机上的「Circle to Search」搬到了 Mac。平时它安静地待在菜单栏，
按下热键就**冻结当前屏幕**，你画个圈 / 划一下 / 点一下选中任意文字或图片，
结果在一个悬浮小面板里弹出来——不打断你手头的事。

搜索走的是你自己的 Google，所以在 [Releases](https://github.com/p2o51/Ringgo/releases/latest) 上一直**可以免费获取**。

## ✨ 能做什么

|  |  |
|---|---|
| 🔎 **圈选即搜** | 画圈 / 划过 / 轻点，选中屏幕上的字与图，直接丢给 Google |
| 🈶 **本机认字** | 文字识别在你的 Mac 上跑（Apple Vision），中英日韩都认，离线也行 |
| 🌐 **就地翻译** | 一段字、一张图、整块屏幕，都能翻译。选中的文字默认交给 Google AI 模式，也可以改成本机翻译 |
| 🖼️ **以图搜图** | 圈住任意画面区域，交给 Google Lens |
| 📊 **可视化 · 改图** | 把选中内容画成图表，或让 AI 编辑圈住的图片 |
| ▦ **扫码直达** | 二维码扫一下：开链接、连 Wi-Fi、存联系人、加日程 |
| 💬 **接着追问** | 在结果里补一句，图和问题一起接着问下去 |
| ⌨️ **划词翻译** | 在任何 App 里选中文字，按 `⌥S`，译文就出现在旁边 |
| 📸 **截图与标注** | 按 `⌘⇧X` 框选区域、窗口或整屏，画箭头、打码、写字；在图下面直接识图、翻译、提问 |
| 🎬 **录屏 · GIF · 实况照片** | `⌘⇧6` 框一块区域录下来，存成视频、GIF 或实况照片，能录系统声音和麦克风 |

## ⌨️ 怎么唤起

- **全局热键** — 默认 `⌘⇧S`，可自定义
- **蓄力唤起** — 按住 `⌘⇧` 约 250ms
- **三指双击** — 触控板任意位置（实验性）
- **菜单栏** — 点一下「立即圈选」

主热键与蓄力唤起**无需辅助功能权限**。

## 🔒 隐私

- 圈选和截图只在你按下热键那一下截一帧；录屏只在你按下「开始录制」后才录，录制期间菜单栏一直显示红色计时
- 截图**不会自动上传**，只有你真的去搜时才发出去
- 认字用 Apple 本机模型，数据留在你机器上
- 翻译选中的文字默认用 Google AI 模式，按下热键时那段文字会发给 Google；想全部留在本机，在「设置 › 划词与翻译」里改成 Apple 本机翻译

## ⬇️ 下载安装

到 [**Releases**](https://github.com/p2o51/Ringgo/releases/latest) 下载最新的 `Ringgo-x.y.z.dmg`，打开后拖进「应用程序」即可。

> 需要 **macOS 14 或更高版本**（Apple 芯片与 Intel 通用）。
> 首次打开若被 Gatekeeper 拦下，在图标上右键 →「打开」一次即可。

## 🔨 从源码构建

需要 **Xcode**（不只是 Command Line Tools）。**零第三方依赖**，全部走系统框架。

```bash
# 跑测试
swift test

# 打出 Ringgo.app（release = arm64 + x86_64 通用二进制）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer Scripts/build-app.sh release
# 产物在 build/Ringgo.app

# 覆盖本机现有安装前，必须核对 bundle id 与签名身份
Scripts/check-install-identity.sh build/Ringgo.app /Applications/Ringgo.app
```

技术栈：Swift · SwiftUI + AppKit · Vision · ScreenCaptureKit · WebKit · Translation · Metal。
非沙盒 + Developer ID 直分发（三指双击用系统私有 MultitouchSupport，故不上架 Mac App Store）。

## 🌐 落地页

`web/` 是产品落地页——纯静态、单文件、离线自包含，含 hero 处「四色手势画圈 → 定格成图标」的动画：

```bash
python3 -m http.server --directory web 8000   # 打开 http://localhost:8000
```

## 📄 许可证

源码公开，采用 [**PolyForm Noncommercial License 1.0.0**](LICENSE.md)：
可自由用于**非商业**用途（个人、研究、教学、非营利组织），**商用需另行授权**。

## 🍎 名字的由来

**Ring**（圈）＋ **りんご**（苹果）—— 画一圈，搜苹果生态里的一切。

---

<div align="center">
更细的「做什么 / 长什么样 / 怎么实现」见
<a href="docs/features.md">功能规格</a> ·
<a href="docs/ui-style.md">UI 风格</a> ·
<a href="docs/circle2search-core-mechanisms.md">核心机制</a>
<br><sub>© 2026 Chen Wuyi · Made with 🔵🔴🟡🟢</sub>
</div>
