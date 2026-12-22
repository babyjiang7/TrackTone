# 按歌曲自动切换音效滤镜 —— 开源方案调研

- 调研日期：2026-12-22（UTC+8）
- 状态：只做了调研，未动手写代码

## 结论（TL;DR）

- 想法可行，而且**已经有人做出来了**：EqLume 就是「系统级 EQ + 按当前歌曲自动换 preset」的 macOS 开源实现，代码 MIT，Mac App Store 免费上架。
- 所以现在的命题不是「能不能做」，而是「在它之上做什么」。
- macOS 上不再需要虚拟声卡驱动：用 Core Audio process tap（macOS 14.2+）就能抓系统音频再回放，EqLume 走的就是这条路。
- 最大的三个缺口（也是我们可以切入的点）：① 切换没有平滑过渡；② 「流派 → 固定曲线」太粗，没按「这首歌」来；③ 没有用户反馈闭环。

---

## 1. 直接对标：EqLume

仓库：[gokturkgocen/EqLume](https://github.com/gokturkgocen/EqLume)（2026-12-22 查）

- Swift，代码 MIT；Mac App Store 免费（App ID 6793070613）；README 标 macOS 26 / Apple Silicon
- 建仓 2026-07-03，最近提交 2026-12-15，4★（很小众）
- 一句话：menu-bar app，抓到系统音频 → 过 `AVAudioUnitEQ` → 回放真实输出设备；自动模式下识别当前歌曲流派并切 preset

### 它的实现（读源码 + README 得到）

**音频链路**（`Sources/AudioEngine.swift`）：
- `CATapDescription(stereoGlobalTapButExcludeProcesses: excludes)` → `tapDesc.muteBehavior = .muted` → `AudioHardwareCreateProcessTap(tapDesc, &newTapID)`
- 配合私有 aggregate device，把 tap 当输入
- `AVAudioUnitEQ(numberOfBands: maxBands)` 做参量 EQ；EQ 之后有 0 dBFS 峰值 limiter

**怎么知道在放什么**（`Sources/NowPlayingProviders.swift`）：
- Spotify：AppleScript / Spotify Web API（可预取队列）
- Apple Music：AppleScript（能直接拿 `genre`）
- 浏览器 / YouTube Music：AppleScript + 网页 DOM 读取

**流派 → preset 的解析顺序**（`AutoPresetSelector` / `GenreLookupService` 等）：
1. MusicBrainz（主，社区 genre 投票，免费无 key）
2. iTunes Search API（备，拿主 genre 并用 artist 名校验）
3. 本地 CoreML 分类器兜底（`Resources/DiscogsEffNet.mlmodelc`，音频内容分类，不依赖目录）
4. 都不行 → 默认 pop

**preset 与曲线**：
- 21 套内置 preset（hip-hop、trap、EDM、DnB、R&B、pop、K-pop、rock、metal、jazz、classical、blues、latin、reggae、indie、ambient…）
- 每套 = 一个测量得出的耳机基线（默认按 Moondrop Chu II → Harman in-ear 2019v2，三份 AutoEQ 拟合共识）+ 流派小 delta（几个 dB）
- 按输出设备区分 baseline：3.5 mm 耳机口用 IEM 基线；内置扬声器不处理；其它设备（HDMI/USB DAC/蓝牙）要手动 opt-in，用桌面音箱基线
- 预设用负 preamp offset，不加 makeup gain

**它的空白（我扫源码看到的）**：
- 全仓库没有 crossfade / ramp / 参数平滑（只搜到 SwiftUI 的 `.animation(.smooth(...))` 界面动画）→ preset 切换是硬切，增益突变可能爆音/顿挫
- `AdaptiveCorrection.swift`（针对具体录音的窄带修正）和频谱测量已经写了，但 `STATUS.md` 明说 **没接进音频链路**（"Neither is wired to audio."）
- 内置 DiscogsEffNet 模型是 **CC BY-NC-SA 4.0**（MTG-UPF）→ 带模型分发不能商用；MIT 只覆盖它自己写的 Swift / Python / plist 等
- 本质是 21 个流派 → 固定曲线，和「这一首歌」本身关系很弱

---

## 2. 开源方案地图（按层）

| 层 | 项目 | 许可 | 要点 |
|---|---|---|---|
| 系统音频拦截 | [eqMac 开源版](https://github.com/bitgapp/eqMac) | Apache-2.0 | Swift AudioServerPlugIn 虚拟驱动（基于 Apple Null Audio Server Driver Plug-in 示例，用户态）+ 共享内存隧道 + `AVAudioEngine`；**仓库对应 v1.3.2，不含 Pro，新版闭源（README 自己声明）**；原生部分在 `native/app`、`native/driver`，UI 是远程托管的 Angular |
| | [Background Music](https://github.com/kyleneideck/BackgroundMusic) | GPL-2.0 | 老牌虚拟驱动 + 分应用音量，~19.4k★，2026-06 还有提交 |
| | [BlackHole](https://github.com/ExistentialAudio/BlackHole) | GPL-3.0 | 虚拟声卡驱动（源码 GPL-3.0；官方二进制归 Existential Audio） |
| | Core Audio process tap | 系统 API（macOS 14.2+） | `AudioHardwareCreateProcessTap` / `CATapDescription`，免驱动，**首选**；EqLume 走这条 |
| 当前播放检测 | [Lyrimuse](https://github.com/Yudaotor/lyrimuse) | GPL-3.0 | Swift + Go 引擎的桌面歌词 app（macOS 14+，~596★，非常活跃）；**私有 MediaRemote per-client 读取**：`MRMediaRemoteGetNowPlayingClients` + `...InfoForClient`（5 参数版本）+ `...PlaybackStateForClient`——要借 `/usr/bin/perl` 加载 dylib 才拿得到数据；支持 25 款播放器；还能读 Apple Music 实际播放格式（tier/codec/sampleRate/bitDepth/bitrate/spatialized）和队列（只有 Apple Music 给队列） |
| | EqLume `NowPlayingProviders` | MIT | AppleScript / API / DOM 三种，覆盖三类播放器，简单直接 |
| 歌曲识别兜底 | ShazamKit | 系统框架 | `SHManagedSession`（macOS 14+，默认 Shazam 曲库）；要在 App ID 开 ShazamKit 服务，否则报 error 202；个人团队能否开**未验证** |
| | [SongRec](https://github.com/marin-m/SongRec) | GPL-3.0 | Rust 写的开源 Shazam 客户端（Linux） |
| | [Chromaprint](https://github.com/acoustid/chromaprint) | LGPL-2.1（自身 MIT + FFmpeg LGPL 2.1，整体按 LGPL-2.1 算） | 音频指纹，要自建指纹库或查 AcoustID |
| 特征 / 曲线 | [AutoEq](https://github.com/jaakkopasanen/AutoEq) | MIT | 耳机频响 → 目标曲线，可做 per-device 基线 |
| | [Essentia](https://github.com/MTG/essentia) | AGPL-3.0 | MIR 特征提取 + 一批模型（不少是 CC 许可，注意 NC 限制） |
| DSP | AVAudioUnitEQ / AUv3 | 系统框架 | 参量 EQ 够用，还能挂第三方 AU |
| | [CamillaDSP](https://github.com/HEnquist/camilladsp) | GPL-3.0 | IIR/FIR 引擎、配置热切换；可参考/做离线渲染 |

> 小历史：按流派自动选 EQ 并不新（MusicBee 2011 年就有 "Auto Select by Genre" 在讨论了），新的是「系统级 + 自动识别 + 免驱动」。

---

## 3. 许可红线（重要）

- **eqMac**：开源仓库只到 v1.3.2，Apache-2.0；新版本走私有 fork，闭源。参考实现可以，别以为能拿最新代码。
- **Lyrimuse**：GPL-3.0，抄代码会传染整个项目。
- **EqLume**：代码 MIT 可商用；但打包的 DiscogsEffNet 模型 CC BY-NC-SA 4.0 → 商用要换模型。
- **Background Music / BlackHole / SongRec / CamillaDSP**：GPL-2.0 / GPL-3.0 / GPL-3.0 / GPL-3.0。
- **Essentia**：AGPL-3.0。
- **AutoEq**：MIT；**Chromaprint**：LGPL-2.1；**ShazamKit**：系统框架（走 App ID 服务）。

---

## 4. 可以切入的空白（我的看法）

1. **平滑切换**：EqLume 没有 crossfade / ramp。加 50–200 ms 增益 ramp，或双链路交叉淡化，避免切歌/换 preset 的 pop。
2. **按「这首歌」而不是「流派」**：分析这首歌自身的频谱偏差（低频过载、人声发闷、齿音过亮…），叠加设备基线去修。EqLume 的 `AdaptiveCorrection` 原型还没接线，正说明这个洞大家都在想。
3. **反馈闭环**：用户手动调过一次 → 记住到歌 / 歌手 / 专辑，下次自动套用（「学人」）。
4. **设备的全覆盖 baseline**：把 AutoEq 全量接进来（现在它只内置了一个 Chu II 基线）。
5. **场景/内容类型**：播客 / 视频对白 → 人声增强 preset；这和「按歌」是同一套机制。

### 最小验证（1 小时级）

- Swift 小 demo：Core Audio process tap → `muteBehavior = .muted` → `AVAudioUnitEQ` → 写回输出设备
- 用 AppleScript 轮询 Apple Music / Spotify 的歌名/流派 → 切 preset，切时加 200 ms ramp
- 跑通就证明整条链路可行，再考虑流派识别、UI、许可问题

### 待验证的问题

- Core Audio tap 能否抓到 DRM 内容（Apple Music 无损 / 带保护的流媒体）——未实测
- tap + mute 后系统音量键 / 音量 HUD 的行为
- 硬切 preset 是否真的会爆音（EqLume 未处理，等实测）
- ShazamKit 的个人开发者 App ID 能否开启该服务
- 本机系统（macOS 27.3）上 tap 的权限弹窗和稳定性

---

## 来源（获取时间：2026-12-22）

- https://github.com/gokturkgocen/EqLume （README、LICENSE、STATUS.md、Sources/AudioEngine.swift、Sources/NowPlayingProviders.swift、Sources/AutoPresetSelector.swift）
- https://github.com/bitgapp/eqMac （README、LICENSE、native/ 目录树）
- https://github.com/Yudaotor/lyrimuse （README、lyrimuse/native/nowplaying-clients/nowplaying-clients.m）
- https://github.com/kyleneideck/BackgroundMusic
- https://github.com/ExistentialAudio/BlackHole （LICENSE）
- https://github.com/jaakkopasanen/AutoEq
- https://github.com/marin-m/SongRec
- https://github.com/acoustid/chromaprint （LICENSE.md）
- https://github.com/MTG/essentia
- https://github.com/HEnquist/camilladsp

---

## Demo：最小链路已跑通（2026-12-22）

代码在 `demo/`（SwiftPM 可执行 → `build/EqDemo.app`），说明见 `demo/README.md`。

链路：Core Audio process tap（全局、`.muted`、排除自己）→ ring buffer → `AVAudioSourceNode` → `AVAudioUnitEQ`（10 段）→ PeakLimiter → `AVAudioEngine.outputNode`（钉默认输出设备）；`osascript` 轮询 Music/Spotify 拿歌与流派 → 映射 preset → 250 ms smoothstep ramp。

实测（macOS 27.3 / arm64）：

- tap 格式 `lpcm flags=0x9 ch=2 bits=32 rate=48000 interleaved=true`
- 捕获 ~48 kfr/s，AVAudioEngine 渲染 ~48 kfr/s；自身进程已排除（process object 152）
- Music 正在放的歌被读出：`孙燕姿 – 明天晴天 [genre: 国语流行]` → 中文 genre 未命中 → 默认 `pop`
- `--cycle` 下 band1 gain 逐步插值（-1.00 → +2.00 分 5 步，40 ms 采样）
- 未验证：听感（是否正常出声 / ramp 有无爆音）—— 需人耳确认

### 第二轮（21:24–21:32）：1→2→3

1. **设备变化监听**：主循环 0.5 s 检查 `systemOutputChanged()`（默认输出设备 ID / 采样率变了）→ `chain.restart()`（stop→start，preset+correction 保留）；失败 0.5 s 后重试。`--restart-after N` 测试钩子：4 秒强制重启成功（捕获/渲染恢复，gain 保留）。
2. **流派识别升级**：`Presets.forGenre` 加中文 genre 映射；未命中 → 后台 MusicBrainz（recording → release-group genres → artist genres，503/429 重试一次）→ iTunes Search 兜底（校验 artistName）。`--lookup Radiohead Creep` → "alternative rock" → rock ✓；`--lookup 周杰伦 晴天` → 无结果（MB 当下 503 + iTunes 对不上）。
3. **按歌频谱修正**：`SpectralAnalyzer`（vDSP 32768 点 FFT → 10 段功率 → 相对 −4 dB/oct 目标的偏差 → 0.5×、±2.5 dB、去均值）每 2 s 一次，`setCorrection` 0.8 s ramp。自检：白噪 +2.9 dB/oct、1 kHz 正弦在 1k 带、静音 nil ✓。实测 8 s：dev/corr 日志正常，修正叠加在 preset 上。

遗留：`21:23:11` 起有一个 EqDemo 进程在跑（PPID 1、stdout→/dev/null，像是从 Finder/open 启动的、没带 --seconds 所以不退出）——待确认是谁开的 / 是否 kill。真实默认输出设备切换未实测（本机此刻只有一个输出设备）。

### 第三轮（21:52–22:01）：菜单栏壳 + 真设备切换 + 频谱校准

- **重构**：主循环逻辑抽进 `Runtime.step()`（CLI while 与菜单栏 60 Hz Timer 共用）；Options/日志/LookupMailbox 也挪到 Runtime.swift；`MenuBar.swift` 是 NSStatusItem 壳（`EQ · pop` 状态文字，菜单：当前歌 / 手动 preset / 自动跟随 / 按歌修正 / 暂停 EQ / 退出）；无参数或 Finder 双击 → 菜单栏模式。`DispatchSourceSignal` 让 SIGINT/SIGTERM 能 `NSApp.terminate`。
- **真实设备切换**：新工具 `Sources/OutputSwitch`（`list` / `aggregate-on` / `aggregate-off` / `clean` / `set`），包聚合设备 "EqDemo Test Output" (uid eqdemo.test.output) 并设默认输出。16 s 测试：t=3 切聚合 → 检测 → restarted onto aggregate → 48 kfr/s 恢复；t=7 切回 → 检测 → restart。之后用户又在系统设置里切 3 次 → 菜单栏版 6 次检测/重启全对。测试聚合设备曾残留（`clean` 清掉）。
- 21:23 的旧 EqDemo 实例被 kill（此前它一直在跑）。菜单栏版截图确认 `EQ · pop` 状态栏项；`kill` → `signal 15 → quit`。
- **频谱校准**：加 `--observe-analysis`（只记录不生效）、`--analysis-csv`、`--target-slope`；10 个窗口（4 首歌）偏差中位数 = [-27.8 -9.9 -3.8 +4.7 +6.0 +2.6 +4.9 +7.5 +9.1 +6.3] → 原 −4 dB/oct 假设完全不真实（31.5 Hz 高估 ~28 dB）→ 实测目标曲线 `measuredTargetRel = [-9.8 4.0 6.2 10.7 8.1 0.6 -1.0 -2.5 -4.9 -11.6]` 设为默认（`--target-slope` 可回退斜率模式）。换完后 observe dev 从 ±30 dB → ±单位数 dB。
- 未验证：听感。

### 第四轮（22:08–22:12）：反馈闭环（preset 记忆）

- `Overrides.swift`：`~/Library/Application Support/EqDemo/overrides.json`，`{"tracks": {"artist|title"(小写): "preset"}}`；`OverrideStore.preset(for:)/remember/forget`。
- `selectPreset`：有歌在放 → 记住给这首歌（`⌘ manual preset → "x"（记住给「歌」）`），autoFollow 保持开启；没在放歌才像以前那样关 autoFollow。
- 选歌时（autoFollow）先查记忆 → `♪ … → preset "x"（来自记忆）`，不再查流派；菜单加「忘记这首歌的 preset 记忆」、header 显示 `· 记忆: x`。
- 验证：`--selftest-overrides` OK；给当前歌写 classical 记忆→重启→日志走「来自记忆」；删记忆重启→回 pop。测试记忆已清。
- 顺带的 22:03 两个小尾巴（stop 清 ramp、start snap 到 target）也在这一版里；菜单栏实例 22:11:03 重启后为最新 build。
- 仍欠：听感。

### 22:13–22:15：preset 中文标签

- `Presets.displayNames`（flat 平直 / pop 流行 / rock 摇滚 / edm 电子 / hiphop 嘻哈 / jazz 爵士 / classical 古典 / rnb 节奏布鲁斯 / vocal 人声）；菜单 `流行（pop）`，状态栏 `EQ · 流行`，记忆显示中文；内部 key 仍英文（overrides/日志/CLI），`Presets.named()` 中英都认（`--preset 流行` → pop 实测）。

### 第五轮（22:18–22:25）：分析稳定化 + 开关持久化 + A/B 热键

- **Welch 多窗**：`SpectralAnalyzer` fftSize 32768→16384，hop 8192，maxWindows 6（≈1.4 s，取缓冲尾部），功率域平均；RMS 门限 −55→−45 dBFS；`SpectralResult.windowCount`（日志 `w6`）。
- **EMA + 死区**：`Runtime.smoothCorrection`（α=0.3）+ 与已生效值最大差 <0.5 dB 跳过（日志 `skip (Δmax …)`）；换歌 / 关 analysis 清平滑状态。实测 12 s：raw +2.3 → corr −0.5；出现一次 skip 0.49。
- **SettingsStore**：`~/Library/Application Support/EqDemo/settings.json` {autoFollow, analysisOn}；启动日志 `initial switches: …`；`--selftest-settings` OK。
- **热键**：`HotKey.swift` Carbon RegisterEventHotKey ⌥⌘E → `runtime.setProcessing(!processingDesired)`；日志 `hotkey ⌥⌘E → registered`；用 CGEvent + System Events 各投一次验证：`⌘ processing off` / `⌘ processing on` ✓（CGEvent 的 flags 有点怪，第二次起要靠 System Events）。
- 22:22:20 重启菜单栏实例（最新 build）。NOTE：settings.json 还没写过（只有 toggle autoFollow/analysis 时才写）。

### 第六轮（22:28–22:35）：客观验收（不靠听感）+ preset v1 归零

- 用户：「不应该靠感觉？」→ 1) 离线频响自检 2) 输出侧 meter 3) preset 数据化。
- `--selftest-response`（ResponseSelfTest.swift）：AVAudioEngine manual rendering，**逐 band 单独测**（10 段 1-oct 滤波器重叠，全链在 f_i 的响应不能直接比 band gain）→ 每 band 中心正弦过只开该 band 的 AVAudioUnitEQ，实测增益 vs testGains+preamp（testGains [2,2,1,0,-2,-1,1,2,3,2], preamp −3）→ 误差全 0.00 dB；合并 10 音 peak 0.299 < 1.0 → OK。
- 输出 meter：limiter → mainMixerNode → outputNode（显式 48k），mainMixer installTap 累计 outEnergy/outCount/outPeak/clipCount/outFrames；meter 行新增 `输出 kfr/s | out RMS/峰 dBFS | clip N`。
  - 修 bug：接 mainMixer 后 mainMixerNode 默认输出 44.1k（源回调 44.7 vs 捕获 48.6）→ 显式 connect(mixer, outputNode, format 48k) 后 捕获≈渲染≈输出 48.x。
- preset delta v1 全归零（9 个 preset gains=0/preamp=0，等价实测 target）；`--analysis-csv` 加 genre 列；新增 `tools/preset_stats.py`（按流派 median dev → Δ=clamp(−median,±3) 去均值）。当前只有 pop 样本（≈0）。
- 22:34:12 重启菜单栏实例（新 build），主日志 meter 已是新格式。

### 第七轮（22:39–22:45）：爆音/响度客观验收 + 歌手记忆 + 打包

- `--selftest-click`（ClickSelfTest.swift）：1 kHz 正弦，1k band 0→+6 dB，硬切 vs 250 ms smoothstep ramp；量输出最大相邻样本跳变。
  结果：稳态 0.0262，+6 dB 稳态 ≈0.0524；hard 0.0498（0.95×）、ramp 0.0513（0.98×）→ 都不超 1.35× → 无爆音 OK。
  **意外发现：AVAudioUnitEQ 内部也会平滑增益变化，硬切也不会爆**（断言因此改成「都不超过稳态斜率」）。
- `Loudness.lufs`（BS.1770 K-weighted，48k 系数）→ selftest-response 合并渲染：in −18.17 → out −19.07 LUFS（Δ −0.89 dB，|Δ|≤3 → OK）。
- 歌手级记忆：OverrideStore 加 `artists`（自定义 init(from:) 用 decodeIfPresent 兼容旧文件）；
  菜单「记住：<歌手> 都用「x」」/「忘记这位歌手的 preset 记忆」；查找顺序 track → artist → genre（日志「来自歌手记忆」）；
  `--selftest-overrides` 增加 artist 往返 + legacy 文件兼容 → OK。
- 打包：`AppIcon.icns`（`tools/make_icon.swift`：蓝紫渐变圆角 + 5 白条）；Info.plist 0.2 / build 2 / CFBundleIconFile；
  build.sh 拷 Resources；菜单加「开机自启」（SMAppService.mainApp）；顶层 README.md + LICENSE（MIT）。
- 22:44:12 旧实例收到 SIGTERM 退出（不是我这轮 pkill 的，原因不明）；22:44:37 重起 0.2 实例（PID 73629）。

### 第八轮（22:49–22:56）：eqMac 反馈环修复

- 事故：22:49:54 用户开 eqMac → 默认输出变「MacBook Pro扬声器 (eqMac)」(uid EQMOutputCapture) → EqDemo 重启到它上面 →
  输入电平爆掉（in RMS +1~+2、峰 +9.4 dBFS，out 限幅 0 dBFS）→ 用户 22:50 点退出。
- 根因：`stereoGlobalTapButExcludeProcesses` 是全局 tap = 抓**所有输出设备**的音频。eqMac 把结果播到扬声器，
  那份输出又被全局 tap 抓回来 → 喂进 eqMac 设备 → eqMac → … 反馈环，电平滚大。（也解释了第一天第一次测到 “RMS +4 dBFS”。）
- 修复：改 device-scoped tap `CATapDescription(excludingProcesses: [own], deviceUID: outputUID, stream: 0)`
  （只抓 destined for 默认输出设备）；加安全阀：输入 RMS>0 dBFS 连续 2 窗 → 自动 setProcessing(false) + 日志警告。
- 验证：开 eqMac（先把音量压 10）→ 重启到 eqMac 设备 → in RMS −21.5/−22.4/−22.6 正常 ✓；关 eqMac → 回扬声器重启 ✓；音量还原 69。
- 另：22:44:12 那次 SIGTERM = `run_in_background` 传了 timeout:600000 → 10 分钟到点被杀（不是“原因不明”）。以后后台长驻不传 timeout。
- 中途插曲：用户 22:51:45 又用 Finder 开了旧 build（PID 77901，全局 tap）→ 我 22:52:45 又跑 CLI 测试，两实例互相抓 → 又一次滚大。
  已 kill 旧实例，22:54:48 起新实例（PID 79666，device-scoped）。
- 结论：一次只能跑一个 EqDemo 实例。

### 第九轮（22:57–23:11）：多平台 now-playing（MediaRemote 桥）+ probe 异步

- 用户问「是不是应该像 lyrimuse 一样实现多音乐平台支持？」→ 是。现在只认 Music/Spotify。
- 实测：in-process 调 MediaRemote 私有 API 被挡（dlopen 成功，但 Music 在放时 `isPlaying=false`、info nil）。
- Lyrimuse 路线：per-client API + 在 /usr/bin/perl 里 DynaLoader 加载 dylib（只借接口事实，未抄 GPL 代码）。
  接口：`MRMediaRemoteGetNowPlayingClients` → `…PlaybackStateForClient(client, NULL, queue, ^(uint32))` +
  `…GetNowPlayingInfoForClient(client, NULL, 0, queue, ^(CFDictionaryRef))`（5 参数）；state 1 在放 2 暂停 3 停止 4 中断。
- 写了 `tools/np_bridge/NPBridge.m`（→ np_bridge.dylib）：构造函数读 env NP_BRIDGE → 跑上面三个 → 打 JSON → exit；
  build.sh 里 clang 编译 + 拷进 app Resources；perl 加载一次 ~18 ms。
- NowPlaying.swift：`viaMediaRemote()` 为主（挑第一个 playing 且有 title 的 client；artist 可空；
  sourceName 映射+named；Music 仍用 osascript 补 genre）；`viaAppleScript()` 兜底。
- Runtime：probe 挪后台队列 + ProbeMailbox（只留最新）→ step 里 take() → handleNowPlaying()。修掉主线程被 osascript 卡。
- 实测：Music（`♪ 莫文蔚 – 电台情歌 [Music, genre: Mandopop]`）；QuickTime（`♪ eqdemo-test.wav [QuickTime Player, genre: –] → pop`）；
  桥列表同时看到 Music + WebKit.GPU×2（其中一个 YouTube 元数据 Big Buck Bunny – Blender, paused）。
- 没测成：Safari 里真的在播放的 YouTube（Safari 拦截有声自动播放 → 停在 paused；do JavaScript 需开 Developer 设置；
  System Events 点击时 Safari 被 Discord 挡了 → 点击落到 Discord，已停手）。YouTube 标签已关，音量还原 69。
- 23:08:26 起菜单栏实例（PID 88312，最新 build）。

### 第十轮（23:16–23:21）：preset delta 数据源 → Apple Music 内置 EQ 预设

- 用户问「没有一个标准的数据供使用吗？」→ 有：**Apple Music 内置 23 个 EQ 预设，AppleScript 可读**
  （`EQ preset` 的 band 1…10 = 32/64/125/250/500/1k/2k/4k/8k/16k + preamp，频点跟我们一样）。
  另 VLC 也有 10 段流派预设（freq 60/170/310/600/1k/3k/6k/12k/14k/16k，不同 → 未用）。
- 取 8 个映射：流行乐→pop、摇滚乐→rock、电子乐→edm、嘻哈音乐→hiphop、爵士乐→jazz、古典→classical、
  R&B→rnb、增加声乐→vocal（flat 仍 0）。换算：去均值 + clamp ±3 dB → 写入 Presets.all（v2）。
  pop=[-2.2,-1.7,-0.7,1.3,3,3,1.3,-0.7,-1.7,-2.2]，rock=[2.7,1.7,0.7,-0.8,-2.8,-3,-1.8,0.2,1.2,2.2] 等。
- 验证：--selftest-response OK；CLI 4 s：pop band1 往 −2.2 走；23:20:18 重启菜单栏实例。
- 说明：是 Apple 的听感口味不是测量（有出处、可复现）。

### 收尾（23:22）

- 写 `SUMMARY.md`（做什么 / 验收数字 / 十轮路线 / 没验 / 限制 / 怎么跑）；根 README 链接到它。
- 5 个自检重跑：analyzer / overrides / settings / response / click 全 OK（response: err 0.00 dB, peak 0.299, Δ −0.89 LUFS；click 0.95×/0.98×）。
- 当前实例：PID 96142（23:20:18 起，含 Apple preset 数据）。

### 第十一轮（23:29–23:40）：手动 EQ 窗口 + 5 个新 preset

- 用户「功能继续」。
- 手动 EQ：`EQWindow.swift`（EQWindowController，10 个 NSSlider ±12 dB + 数值标签 + 全部归零/关闭）；
  打开时读 `chain.currentBandGains`（当前实际增益）；拖动 → `runtime.applyManualGains`：
  临时 preset "manual"（中文「手动」）+ 关掉 autoFollow/analysis（否则被覆盖）；选回 preset 会重新开 analysis。
  菜单加「手动 EQ…」；`--eq-window` / `--eq-window-test`（0.5 s 后模拟 band1 → +5 dB，同一 action 路径）。
- 实测：截屏窗口 OK（显示 32Hz +0.2 … 16kHz −4.3）；`--eq-window-test` 日志
  `⌘ 手动 EQ → +5.0 +0.0 …` → `preset: manual | band1 gain: +5.0 dB (corr +0.0)` ✓。测后 settings 改回 true。
- 新 preset（Apple 数据同口径）：dance 舞曲 / acoustic 原声 / piano 钢琴 / latin 拉丁 / speech 诵读；
  加 `Presets.menuOrder`（14 个）；forGenre 加 舞曲→dance、原声→acoustic、钢琴、拉丁、诵读（中英）。
- 尝试 System Events / CGWindowList 点滑杆：EqDemo 的 AX 窗口列表为空、CGWindowList 看不到它的窗口
  （权限），坐标点击又落在 Discord → 放弃，用 --eq-window-test 钩子。
- 23:38:31 重启正常实例（PID 8813，initial switches autoFollow=true analysisOn=true）。

### 第十二轮（23:42–23:51）：手动 EQ 持久化 + preamp + 输出设备基线

- ① 手动曲线持久化：`SettingsStore.Settings` 加 `manualGains`/`manualPreamp`（Optional，旧文件兼容）；
  `applyManualGains` 节流 persist，`stop()` 强制 persist；`start()` 有 manualGains → `↺ restored 手动 EQ from settings: …`
  → setPreset(manual)；`selectPreset` 清掉这两个字段。`--selftest-settings` 加 manual 往返 → OK。
- ② preamp：`EQWindow` 加「前级」滑杆（−12…+6 dB）；`applyManualGains(gains, preamp:)`；日志 `| preamp -3.0`。
- ③ 设备基线：`OutputDeviceProfile.swift` —— `BuiltInSpeakerDevice` 的 dataSource `ispk`/`hdpn`、蓝牙→headphone；
  builtinSpeaker baseline = Apple「小型扬声器」去均值+clamp（[3,3,2.95,1.95,0.7,-0.55,-1.8,-3,-3,-3]），其它 0；
  `effectiveTarget` 加 baseline；`summary` 带 `[builtinSpeaker]`。
- **Bug**：manual 与 baseline 叠加（+5 → +8）→ 修：manual 时 baseline 不计。
- 验证：--eq-window-test → `手动 EQ → … | preamp -3.0`；重启 restored ✓（band1 +5.0）；清 settings 恢复 auto 模式
  → `initial switches autoFollow=true analysisOn=true`，pop band1 = −2.2+3.0+corr ✓。
- 23:50:15 起实例 PID 17506。

### 收尾（23:53–23:55）：SUMMARY 更新 + git init/commit

- `SUMMARY.md` 更新到第十二轮（14 preset、手动 EQ 窗口、设备基线、持久化）。
- 根 `.gitignore`（.DS_Store、.alma-snapshots/、demo/tools/np_bridge/*.dylib；demo/.gitignore 已有 .build/ build/）。
- `git init -b main` → 第一次 commit `4953786`（31 files，4738 insertions）。未推远端。

### 第十三轮（23:57–00:00）：3 个小功能 + 0.3

- 菜单加不可点的「输出：<中文 label>」行（`OutputDeviceProfile.label`）。
- 耳机 baseline：VLC「headphones」10 段预设（60,170,…,16k = 4.8,11.2,5.6,−3.2,−2.4,1.6,4.8,9.6,12.8,14.4）
  → log-f 插值到 ISO → 去均值 → clamp ±3 → `[0.0, 0.3, 3.0, 2.8, −3.0, −3.0, −3.0, −1.9, 2.0, 3.0]`（other 仍 0）。
- 版本 0.3（Info.plist CFBundleShortVersionString 0.3 / CFBundleVersion 3）；README/SUMMARY 版本号同步。
- 重编 + selftest-settings/overrides OK；23:59:05 重启实例 PID 23350。

### 第十四轮（00:05–00:08）：钢琴曲没自动切 piano

- 用户反馈「放钢琴没自动切换」。日志：`♪ 纪钧瀚 – 晴天 (钢琴版) [Music, genre: Instrumental] → preset "pop" (genre 未命中 → 默认 pop)`；
  `⇢ genre lookup: no result (MusicBrainz + iTunes)`；00:02:32 用户手动点了 piano（记忆已写 overrides）。
- 根因：Music 的 genre 是 "Instrumental"，不是「钢琴」→ forGenre 不命中。
- 修：`Presets.forGenre(_ genre:, title:)` 先看标题（含 钢琴 / piano → piano），再看 genre；
  Runtime 传 `title: info.title`；新增 `--selftest-genre-map`（7 条）→ OK。
- 重编重启 00:07:32（PID 30675）；当前歌因有手动记忆显示 `来自记忆 → piano`。

### 第十五轮（00:12–00:15）：规则补厚（不用 LLM）

- 用户问「自动跟随能不能用本地 AI decision 模型」→ 评估：本机 FoundationModels deviceNotEligible；
  LM Studio 装了但没模型权重（8KB 空壳）；结论：不上 LLM，先补规则。
- `forGenre` 标题关键词表：钢琴/piano→piano、吉他/guitar/unplugged→acoustic、
  小提琴/violin/大提琴/cello→classical、remix/混音→edm、纯音乐/器乐→acoustic（标题优先于 genre）。
- genre 映射加：`instrumental` → acoustic（英文）、中文 纯音乐/器乐 → acoustic。
- `--selftest-genre-map` 扩到 11 条 → OK；重编重启 00:14:18（PID 36359）。
- 发现新未命中：`Soundtrack`（Raphael Beau – Dernier vol）→ 默认 pop（待定要不要映射）。
- 后补（00:16）：`Soundtrack` / `score` / `原声带` / `配乐` → classical；selftest-genre-map 13 条 OK；
  重启 00:16:48（PID 38620）。
- 00:18 改默认：都不中 → 不再默认 `pop`，改默认 `flat`（平直，全 0，不乱染色）；
  forGenre 两个默认 return 改 flat，日志文本改「默认 flat」，selftest 加 2 条（nil / Xyzzy → flat）→ 15 条 OK；
  00:19:35 重启 PID 40587（当前 J-Pop → 命中 pop）。

### 第十六轮（00:22–00:26）：暂停 EQ 反而更好听 → 去掉内置扬声器 baseline

- 用户：「暂停 EQ 了效果反而更好 细节更多」。算了一下当时实际增益（classical 那首）：
  preset classical + 扬声器 baseline + corr = [+8.5, +7.5, +5.75, +1.85, −4.5, −5.75, −6.0, −5.0, −2.6, +1.5]
  → bass +8.5 dB、1–4 kHz −6 dB → 闷、丢细节。
- 根因：三层（preset + 小型扬声器 baseline + corr）全相加，太狠。
- 修：`OutputDeviceProfile.baseline` 的 builtinSpeaker 改为全 0（MacBook 扬声器 Apple 已调音）；headphone 的 VLC 曲线留着（同样有叠太狠风险，待实测）。
- 重编重启 00:25:31（PID 44489）；实测 classical band1 gain +5.3 = 2.7 + corr 2.6（无 baseline）✓。


### 第十七轮（00:35–00:38）：暂停/启动 EQ 的爆音 → fade out / fade in

- 用户：「暂停/启动 eq 似乎会触发爆音」。`stop()` 直接 `teardown()`（停 IOProc/engine → 销毁 tap）
  会从波形中间硬切 → 咔。
- 修：`AudioChain.stop()` 先 `fadeOut(0.06)`（globalGain → −60 dB，阻塞 ≤0.1s 走 advanceRamp 再 teardown）；
  `start()` 时 currentPreamp 从 −60 起（pushCurrentGains 后），启动末尾 ramp 80 ms 淡入到 target.preamp。
- 验证：重编重启 00:37:40（PID 53437），启动日志 `[ramp] band1 gain 0.01→0.07→0.18→0.30`（从静音爬升）。
  （音听起来是否还有咔，待用户试确认；unmute 瞬间的切换我们控制不了。）
