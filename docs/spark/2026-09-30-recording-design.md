# 录制:视频 / GIF / 实况照片(F25)设计记录

> 2026-09-30。目标:补齐 CleanShot X 的录屏能力,之后不再需要 CleanShot。
> 截图模式设计稿(2026-07-16)§12 把录屏列为「v3 独立 spec」,本文即该 spec 的落地记录。

## 1. 用户拍板

| 问题 | 结论 |
|---|---|
| 格式什么时候选 | 框完区域后在控制条上选(CleanShot 同款),记住上次选择 |
| 声音 | 麦克风、系统声音都支持,控制条两个开关,默认都关;macOS 15 以下只能录系统声音 |
| 默认快捷键 | ⌘⇧6(紧挨系统 ⌘⇧5 录屏,几乎没人占;设置里可改) |
| 实况照片去向 | 设置里可选:存进「照片」(默认)/ 单文件 Motion Photo / 两者 |
| 入口 | 全局热键 + 菜单栏图标;录制中菜单栏出现单独的红色停止钮 |

**实况照片的两种格式**(对话中澄清):苹果实况照片底层永远是 JPEG/HEIC + MOV 两个文件,
靠 MakerApple 17 号字段 = MOV 元数据 `com.apple.quicktime.content.identifier` 配对,
外加 MOV 里一条 `com.apple.quicktime.still-image-time` 定时元数据标关键帧;只有存进「照片」
才是一个实况照片资源。「一个图片文件、元数据里带一段视频」是 Google/三星的 **Motion Photo**
(JPEG 末尾直接拼 MP4,XMP `Container:Directory` 标长度),苹果「照片」只显示静态图。

## 2. 交互

1. ⌘⇧6 / 菜单「录制屏幕…」→ 冻结覆盖层(复用截图:拖拽 = 区域、点击 = 窗口框、⏎ = 全屏,不闪白)。
2. 选完 → **就绪**:覆盖层退场,实时屏幕上框外压暗 + 虚线框,选区下方控制条拿键盘焦点(⏎ 开始 / Esc 取消);
   焦点暂留 Ringgo,开始或取消时还给原应用。
3. **录制中**:红框 + 控制条(计时 · 暂停 · 重录 · 丢弃 · 停止)+ 菜单栏红色计时钮(单击停止);
   再按 ⌘⇧6 = 停止。控制条不抢键盘焦点(非激活面板 + becomesKeyOnlyIfNeeded)。
4. **收尾**:控制条显示「正在生成 …」→ 产物进托盘 → 会话结束。

## 3. 架构

```
AppCoordinator ──(OverlayMode.record)──► OverlayWindowController.presentShot(hint:flash:false)
      │ prepareRecording(region)
      ▼
RecordingController(状态机 idle→ready→starting→recording→finishing)
  ├─ 外框窗 RecordingFrameView / 控制条面板 RecordingControlBar / NSStatusItem
  ├─ ScreenRecorder:SCStream(sourceRect,排除 Ringgo 全部窗口)→ AVAssetWriter 母带
  │     暂停 = RecordingTimeline(按区间丢弃 + 平移时间戳);静止结尾补最后一帧
  └─ RecordingExporter:母带 → MP4(多音轨混一)/ GIF(同帧合并)/ 实况照片 / Motion Photo
            │
            ▼
QuickAccessTray(TrayShotItem.recording)──点击──► RecordingPreviewManager(AVPlayerView 剪辑)
```

- 纯逻辑进 C2SCore 并单测:`RecordingMath`(输出尺寸取偶、H.264 长边 4096 上限、控制条摆位、
  GIF 厘秒时长累计取整)、`RecordingTimeline`、`MotionPhoto`(XMP + APP1 插入 + 拼接)。
- 母带:视频格式直接写 MP4;GIF / 实况录 30fps H.264 MOV 作中间件。
- 音频:系统声音与麦克风都走 SCStream(同一主机时钟,音画天然对齐),各写一条 AAC 音轨;
  交付视频时若有两条,`remux` 用 `AVAssetReaderAudioMixOutput` 混成一条(画面直拷不重编码)。
- 权限:Info.plist 加麦克风 / 照片(仅添加)用途串;新增 `Resources/Ringgo.entitlements`
  (audio-input、photos-library),`build-app.sh` 本机与 Developer ID 两条签名线都带。

## 4. 验证

- 单测:C2SCore 13 条(尺寸、摆位、GIF 时长、暂停时间轴、Motion Photo 结构)+ 托盘录制项 3 条。
- 导出链路(合成母带,2026-09-30):两条音轨 → 一条;GIF 45 帧合并为 26 帧、总时长 3.00s;
  配对 MOV 含内容 ID + still-image-time 轨,JPEG MakerApple 17 与之一致;Motion Photo 的 JPEG 段以
  EOI 收尾、尾部 MP4 可独立解码。
- 录制引擎(SCStream 实录)需在解锁的屏幕上跑;控制条布局经离屏渲染核对。

## 5. 后续(本期不做)

- 就绪态拖动调整选区、开始前倒计时、录制中显示按键。
- GIF / 实况照片的剪辑(目前只有视频能剪)。
- 录制历史(同托盘:运行期状态)。
