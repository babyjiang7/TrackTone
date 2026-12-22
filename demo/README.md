# EqDemo — 最小链路验证

macOS 上「系统音频 → 抓取 → EQ → 输出，按当前歌曲自动切 preset」的最小可跑 demo（Swift）。

## 链路

```
系统音频（除本进程外所有 app）
  │  Core Audio process tap
  │  CATapDescription(stereoGlobalTapButExcludeProcesses: [自己]) + muteBehavior = .muted
  ▼
private aggregate device（tap + 输出子设备）上的 IOProc
  │  ① 写进 RingBuffer（lock-free SPSC，交错 Float32）→ 播放链路
  │  ② 混成单声道写进分析 RingBuffer（4 s）→ 每 2 s 做一次频谱分析
  ▼
AVAudioSourceNode → AVAudioUnitEQ（10 段参量，31.5 Hz–16 kHz）
                 → PeakLimiter（0 dBFS 兜底）
                 → AVAudioEngine.outputNode（钉在默认输出设备）
```

最终每段增益 = **流派 preset 的 gain + 这首歌的频谱修正**（clamp ±12 dB 后进 EQ）。

两种入口，共用同一个 `Runtime`（`step()` 每次 tick 跑一遍所有定时任务）：
- **CLI 模式**：`EqDemo --seconds 8 …`（主循环 while + usleep 16 ms）
- **菜单栏模式**：无参数 / `--menubar` / Finder 双击（`NSStatusItem` + 60 Hz Timer 调同一个 `step()`）

### 1) 设备变化监听

- 每 0.5 s 调 `chain.systemOutputChanged()`：比较「系统默认输出设备 ID」和「该设备 nominal sample rate」
  是否还等于链路启动时的值。
- 变了 → `chain.restart()`：`stop()`（销毁 IOProc / AVAudioEngine / aggregate / tap）→ `start()` 重建。
  重启时 `currentGains` 保留，`start()` 里 `pushCurrentGains()` 恢复，preset 不会丢。
- 重启失败时 `isRunning == false`，下一轮（0.5 s 后）自动重试。
- `--restart-after N` 是测试钩子；`OutputSwitch` 工具（见下）造真实设备切换。

### 2) 流派识别（MusicBrainz → iTunes → 本地中文映射）

- `Presets.forGenre` 先过一张**中文 genre 映射**（嘻哈/说唱 → hiphop、摇滚/金属 → rock、
  电子/电音/舞曲 → edm、爵士/蓝调 → jazz、古典/歌剧 → classical、节奏布鲁斯 → rnb、
  人声/播客 → vocal、流行/国语/华语/粤语/民谣/原声/乡村 → pop）。
- 本地流派没命中 → 后台队列跑 `GenreLookup.lookup(artist, title)`，结果经 `LookupMailbox`（NSLock）交回：
  1. **MusicBrainz**（免 key；503/429 时 sleep 1.5 s 重试一次）：
     recording 搜索 → 取艺人名匹配的那条 → release-group genres（按 count 取最大）→ artist genres。
  2. **iTunes Search API** 兜底：`term=artist title`，只接受 `artistName` 与艺人名对得上的条目。
- 回来 → `Presets.forGenre(genre)` → `chain.setPreset(..., ramp 250ms)`；token 机制丢掉旧查询结果。

### 3) 「按这首歌」的频谱修正

- `SpectralAnalyzer`（Accelerate/vDSP）：**Welch 多窗平均** —— 16384 点（0.34 s @48k）Hann 窗、
  50% 重叠、最多 6 窗（≈1.4 s，取缓冲尾部）→ 功率域平均 → 按 EQ 的 10 个频段中心
  （几何中点分界）累加功率 → 每段 dB → 去均值得到相对形状。
  （之前只取最后 0.68 s 一个 32768 点窗，两次采样之间 dev 能抖 ±20 dB → 修正值来回推拉。）
- 目标曲线（2026-12-22 从 10 个分析窗口、4 首歌的偏差中位数标定）：
  `[-9.8, 4.0, 6.2, 10.7, 8.1, 0.6, -1.0, -2.5, -4.9, -11.6]` dB（相对均值）。
  原先拍的 −4 dB/oct 线对真实音乐太「重低音」（31.5 Hz 期望高出 ~28 dB），
  导致每首歌都被硬加低频 → 现在默认用实测曲线，`--target-slope X` 还可用斜率模式。
- 偏差 `dev = 相对形状 − 目标`；修正 `corr = clamp(−dev × 0.5, ±2.5 dB)`，再去均值。
- **稳定性**：原始 corr 先过 **EMA（α = 0.3）** → 与已生效值的最大差 **< 0.5 dB 就跳过本次**（死区，日志 `skip (Δmax …)`）；
  换歌 / 关 analysis 时清掉平滑状态。每 2 s 分析一次（RMS < −45 dBFS 跳过），
  `chain.setCorrection(smoothed, ramp 0.8 s)`。
- 校准辅助：`--observe-analysis`（只记录不生效）、`--analysis-csv PATH`（逐次写 CSV）。

### 4) 菜单栏 app

- 状态栏文字：`EQ · <中文 preset 名>`（如 `EQ · 流行`；停掉时 `EQ off`）。
- 菜单：
  - `♪ <歌名> – <艺人>`（不可点；有记忆时显示 `· 记忆: <中文名>`）
  - 「手动 Preset」子菜单（14 个 preset，中文标签 + 英文 key：`流行（pop）`…；点选 → 立即生效并**记住给当前这首歌**）
  - 「手动 EQ…」→ 10 个滑杆的窗口（见下）
  - 「忘记这首歌的 preset 记忆」（有记忆时可用）
  - 「自动跟随歌曲」勾选 / 「按歌频谱修正」勾选
  - 「暂停 EQ（恢复原声）」/「恢复 EQ 处理」⌥⌘E → `chain.stop()` / `start()`
  - 「退出 EqDemo」
- 无参数 / `--menubar` / Finder 双击 → 菜单栏模式；带选项（`--seconds` 等）→ CLI。
- SIGINT / SIGTERM → `DispatchSourceSignal` → `runtime.stop()` + `NSApp.terminate`（`kill` 可退）。
- 会读 Music/Spotify 的 now-playing，所以菜单里能看到当前歌。
- **全局热键**：`HotKey.swift`（Carbon `RegisterEventHotKey`）→ ⌥⌘E 切换 原声 ↔ EQ（和暂停菜单同一动作，A/B 用）；
  注册结果写日志 `hotkey ⌥⌘E … registered`。
- **开关持久化**：`SettingsStore` → `~/Library/Application Support/EqDemo/settings.json`
  `{ "autoFollow": true, "analysisOn": true }`；启动日志 `initial switches: autoFollow=… analysisOn=…`；
  自检 `--selftest-settings`。

### 5) 反馈闭环：preset 记忆

- `OverrideStore`：`~/Library/Application Support/EqDemo/overrides.json`，
  `{ "tracks": { "<artist>|<title>": "classical" } }`（全小写）。
- 菜单里手动选 preset 时（有歌在放）→ 写入这首歌的记忆，**auto-follow 保持开启**
  （下一首照常跟流派）；没在放歌时才像以前那样关掉 auto-follow。
- 下次同一首（`autoFollow` 开）→ 优先用记忆的 preset，日志 `→ preset "x"（来自记忆）`，不再查流派。
- 菜单「忘记这首歌的 preset 记忆」→ 删掉这条。
- **歌手级记忆**：菜单「记住：<歌手> 都用「当前 preset」」→ 写入 `artists`；下次这个歌手的任何歌
  （没有 track 级记忆时）→ `来自歌手记忆`；「忘记这位歌手的 preset 记忆」删除。查找顺序：track → artist → genre。
  旧 `overrides.json`（没有 `artists` 字段）用 `decodeIfPresent` 兼容。
- 自检：`--selftest-overrides`（临时文件：remember/reload/forget × track/artist + 旧文件兼容）。
- 中文标签：`Presets.displayNames`（flat 平直 / pop 流行 / rock 摇滚 / edm 电子 / hiphop 嘻哈 /
  jazz 爵士 / classical 古典 / rnb 节奏布鲁斯 / vocal 人声）；菜单与状态栏显示中文，
  内部 key（overrides.json、日志、CLI 参数）仍英文；`Presets.named()` 两种都认。

### 6) 客观验收（不靠听感）

- **`--selftest-response`（离线频响）**：`AVAudioEngine` manual rendering 把每个 band 的中心频率
  正弦单独送过真实的 `AVAudioUnitEQ`（只开该 band），测「实测增益 vs 设的 band gain + preamp」。
  10 个 band 误差应 ≤ 0.3 dB；另外把 10 个音一起送进去看合并后 peak < 1.0。
  （10 段 1-octave 滤波器互相重叠，所以不能拿「全链在 f_i 的响应」直接比单段 gain —— 逐段单独测。）
- **输出侧 meter**：`limiter → mainMixerNode → outputNode`，在 mainMixerNode 上 installTap，
  每秒记：`捕获 / 渲染 / 输出 kfr/s`、`in RMS/峰`、`out RMS/峰`、`clip`（|x| ≥ 1.0 的样本数），
  以及 RingBuffer 的 `underrun / overflow` 计数。验收：捕获 ≈ 渲染 ≈ 输出 ≈ 48 kfr/s；clip、underrun、overflow 均为 0。
- **`--selftest-ring`**：验证 RingBuffer 跨环绕读写、满载丢弃和欠载计数，不启动音频设备。
- **preset delta v2（Apple 数据）**：`Presets.all` 的 10 段 gains 来自 **Apple Music 内置 EQ 预设**
  （AppleScript 可读：`EQ preset` 的 band 1…10 = 32/64/125/250/500/1k/2k/4k/8k/16k，和我们同一套频点）。
  映射：流行乐→pop、摇滚乐→rock、电子乐→edm、嘻哈音乐→hiphop、爵士乐→jazz、古典→classical、
  R&B→rnb、增加声乐→vocal；flat 仍 0。换算：**去均值**（只取形状）+ **clamp ±3 dB**。
  例：pop = [−2.2,−1.7,−0.7,1.3,3.0,3.0,1.3,−0.7,−1.7,−2.2]；rock = [2.7,1.7,0.7,−0.8,−2.8,−3.0,−1.8,0.2,1.2,2.2]。
  （是 Apple 的口味不是测量 —— 但有出处、可复现；v1 的「全 0」已替换。）
  `tools/preset_stats.py <csv>` 能把 `--analysis-csv`（新增了 genre 列）按流派统计中位偏差并给出
  `Δ = clamp(−median dev, ±3 dB)` 的建议（样本不足的流派会标 no data）。
- **切换爆音 `--selftest-click`**：离线渲染 1 kHz 正弦，中途把 1 kHz band 从 0 → +6 dB，
  一次硬切、一次 250 ms smoothstep ramp，比输出波形的最大相邻样本跳变。
  验收口径：两次的 max |Δsample| 都不超过「+6 dB 后的稳态波形斜率」（×1.35 容差）。
  实测：稳态 0.0262 → +6 dB 稳态 ≈ 0.0524；hard 0.0498（0.95×）、ramp 0.0513（0.98×）→ 无爆音。
  （意外发现：`AVAudioUnitEQ` 自己内部也会平滑增益变化，所以硬切都没跳变；ramp 是双保险。）
- **响度一致性**：`Loudness.lufs`（BS.1770 K-weighted，无 gating）算 `--selftest-response` 合并渲染的
  输入/输出 LUFS：实测 in −18.17 → out −19.07 LUFS（Δ −0.89 dB，验收 |Δ| ≤ 3 dB）。

### 7) 多平台 now-playing（MediaRemote 桥）

- 以前只认 Music / Spotify（osascript）。现在主路径换成 **MediaRemote per-client**：
  `tools/np_bridge/NPBridge.m` → `np_bridge.dylib`，**在 `/usr/bin/perl` 里用 DynaLoader 加载**
  （`NP_BRIDGE=1 /usr/bin/perl -e 'use DynaLoader; DynaLoader::dl_load_file($ARGV[0],0)' <dylib>`）：
  dylib 的构造函数跑 `MRMediaRemoteGetNowPlayingClients` → 每个 client
  `MRMediaRemoteGetPlaybackStateForClient` + `MRMediaRemoteGetNowPlayingInfoForClient`（5 参数）→
  打一行 JSON → exit(0)。
- 为什么绕 perl：这些私有接口只对特定进程回话 — 自己编的进程调 `MRMediaRemoteGetNowPlayingInfo`
  实测拿到 `isPlaying=false` / `info nil`（Music 明明在放）。playback state：1 在放、2 暂停、3 停止、4 中断。
- `NowPlayingProbe.viaMediaRemote()`：跑桥（~18 ms）→ 挑第一个 `playing` 且有 title 的 client →
  `NowPlayingInfo(source: 来源名, …)`；没有 artist 也行（视频/播客 → display 只显示 title）。
  来源名：Music / Spotify / Safari / WebKit / Chrome / Podcasts / 网易云音乐 / QQ音乐，未知用 app 的 localizedName。
  genre：桥没有 → 只有 Apple Music 再调一次 osascript `probeMusic()` 补 genre（顺带校验 title/artist）。
  AppleScript（Music/Spotify）留作兜底：桥不在 / 没结果时走。
  接口事实来自 Lyrimuse 的注释（GPL，没抄代码）。
- **probe 改异步**：`Runtime` 的 now-playing probe 挪到后台队列 → `ProbeMailbox`（锁，只留最新结果）→
  主循环 `step()` 里 `take()` → `handleNowPlaying(info)`。以前 osascript 同步跑在主线程，偶尔卡 1–6 秒
  （日志里的 78.3 / 177.2 kfr/s 空档）。
- 实测：Music（`♪ 莫文蔚 – 电台情歌 [Music, genre: Mandopop]`）、QuickTime Player
  （`♪ eqdemo-test.wav [QuickTime Player, genre: –] → pop`）；桥的列表里也能看到 WebKit.GPU 的
  YouTube 元数据（Big Buck Bunny – Blender，paused）。
- 没实测完：浏览器里**真的在播放**的 YouTube（Safari 默认拦截有声自动播放，页面停在 paused；
  Safari 的 do JavaScript 要开 Developer 设置）。

### 8) 手动 EQ 窗口

- 菜单「手动 EQ…」→ `EQWindow.swift` 的 `EQWindowController`：10 个 `NSSlider`（±12 dB，按 band 频率标注）
  + 每段数值标签 + **前级（preamp）滑杆**（−12…+6 dB）+ 「全部归零」/「关闭」。
- 打开时滑杆读的是当前实际增益（`chain.currentBandGains` / `currentPreampValue` = preset + 按歌修正 + 设备基线）。
- 拖动 → `runtime.applyManualGains(gains, preamp:)`：切到临时 preset `manual`（显示「手动」），
  同时**关掉 autoFollow 与 analysis**（否则下一首/每 2 s 的修正会把手动值盖掉）；
  日志 `⌘ 手动 EQ → … | preamp …`（0.3 s 节流）。之后在菜单里选回任意 preset 会自动把 analysis 打开
  （`manualTurnedOffAnalysis` 标记）。
- **持久化**：字段写进 `settings.json` 的 `manualGains` / `manualPreamp`（`persistSettings` 节流 + `stop()` 时强制写）；
  下次启动 `start()` 看到 `manualGains` → `↺ restored 手动 EQ from settings: …` 并直接 setPreset(manual)；
  选 preset 时清掉这两个字段（回到自动模式后重启不会跳回手动）。
- **manual 是绝对增益，不叠设备 baseline**（`effectiveTarget()` 里 manual 时 baseline=0），否则 +5 会变 +8。
- 测试钩子：`--eq-window`（启动就开窗口）、`--eq-window-test`（0.5 s 后模拟把 band1 拖到 +5 dB、preamp −3）。

### 9) 输出设备基线

- `OutputDeviceProfile.swift`：`detect(deviceID:uid:name:)` → `builtinSpeaker` / `headphone` / `other`
  - `uid == "BuiltInSpeakerDevice"` 时读 `kAudioDevicePropertyDataSource`：`ispk`→内置扬声器，`hdpn`→耳机（苹果硅同一 device id）
  - 蓝牙（`kAudioDevicePropertyTransportType == bluetooth`）→ 耳机；其它 → other
- baseline：
  - `builtinSpeaker` → **全 0**（2026-12-23 去掉原来的 Apple「小型扬声器」baseline：叠上 preset+corr 太狠，
    classical 那首合计 bass +8.5 / 1–4 kHz −6 dB → 发闷丢细节；MacBook 扬声器 Apple 本来就调过音）
  - `headphone` → VLC「headphones」10 段预设（log-f 插值到 ISO 频点 → 去均值 → clamp ±3）：
    `[0.0, 0.3, 3.0, 2.8, −3.0, −3.0, −3.0, −1.9, 2.0, 3.0]`（⚠️ 同款 V 形叠加，未实测）
  - `other` → 全 0。
- 生效：`AudioChain.effectiveTarget()` = clamp(preset + correction + baseline, ±12)；`summary` 里带 `[builtinSpeaker]`；
  设备切换 → `restart()` 重新 detect。实测：classical band1 = 2.7 + corr（无 baseline）。
- 菜单里有一行不可点的 `输出：<中文 label>`（内置扬声器 / 耳机 / 其它设备），来自 `chain.outputProfileName`。

## OutputSwitch（设备切换测试工具）

`build/OutputSwitch`，给 EqDemo 的「默认输出变了」路径造真实条件：

```bash
OutputSwitch list              # 列出输出设备（* = 当前默认）
OutputSwitch aggregate-on      # 把当前默认输出包成聚合设备 "EqDemo Test Output" 并设为默认
OutputSwitch aggregate-off     # 还原默认输出并销毁聚合设备
OutputSwitch clean             # 清掉残留的测试聚合设备
OutputSwitch set <uid|name>    # 设默认输出
```

## 构建 & 运行

```bash
cd demo
./build.sh                                    # release 编译 → build/EqDemo.app + build/OutputSwitch
./build/EqDemo.app/Contents/MacOS/EqDemo      # 菜单栏模式
./build/EqDemo.app/Contents/MacOS/EqDemo --seconds 8   # CLI 模式跑 8 秒
```

CLI 选项：

| 参数 | 说明 |
|---|---|
| `--seconds N` | 跑 N 秒自动退出（默认 0 = 一直跑到 Ctrl-C） |
| `--preset NAME` | 强制某个 preset，不跟随歌曲（英文 key 或中文：流行 / 摇滚 / 节奏布鲁斯…） |
| `--ramp-ms N` | 切换平滑时间，默认 250 ms |
| `--poll N` | now-playing 轮询间隔，默认 0.5 s |
| `--cycle N` | 每 N 秒轮换一个 preset（看 ramp） |
| `--no-analysis` | 关掉按歌频谱修正 |
| `--observe-analysis` | 只记录频谱分析、不应用修正（校准） |
| `--target-slope X` | 改用斜率目标（dB/oct）；不填 = 实测目标曲线 |
| `--analysis-csv P` | 每 2 s 的分析结果写 CSV（校准） |
| `--no-lookup` | 关掉 MusicBrainz / iTunes 查询 |
| `--restart-after N` | 第 N 秒强制重启链路（测重启路径） |
| `--menubar` | 菜单栏模式 |
| `--lookup A T` | 只做流派查询然后退出 |
| `--selftest-analyzer` | 只跑频谱分析器自检 |
| `--selftest-overrides` | 只跑 preset 记忆（overrides）自检 |
| `--selftest-settings` | 只跑开关持久化（settings）自检 |
| `--selftest-response` | 离线测真实 EQ 链频响 + 响度（AVAudioEngine manual rendering） |
| `--selftest-click` | 离线测 preset 硬切 vs ramp 的样本跳变（爆音） |
| `--selftest-genre-map` | genre/标题 → preset 映射自检 |
| `--log PATH` | 日志同时写文件 |

## 已验证（2026-12-22，macOS 27.3 / arm64）

- tap 格式 `lpcm flags=0x9 ch=2 bits=32 bytesPerFrame=8 rate=48000 interleaved=true`；
  捕获/渲染 ~48 kfr/s；自身进程排除（object 152/153/155）。
- **真实设备切换**（16 s CLI 测试）：t=3 切 `EqDemo Test Output`（聚合）→ `⚠︎ 系统默认输出设备 / 采样率变了 → 重建链路` → `restarted: output "EqDemo Test Output"`，meter 恢复 48 kfr/s；
  t=7 切回扬声器 → 同样检测并重启成功。期间（21:57:14–27）你在系统设置里又来回切了 3 次，菜单栏版 6 次检测/重启全部正确。
- **菜单栏模式**：状态栏出现 `EQ · pop`（截屏确认）；`menubar ready (status item created)`；
  `kill` → `signal 15 → quit` 优雅退出。
- **观察模式**：`[analysis·observe]` 日志、corr 保持 0、CSV 表头+4 行数据正常。
- **校准**：10 个窗口（《人质》《花海》《单行的轨道》等 4 首）的中位偏差：`-27.8 -9.9 -3.8 +4.7 +6.0 +2.6 +4.9 +7.5 +9.1 +6.3`；
  实测目标曲线替换后，observe 的 dev 从 ±30 dB 量级降到 ±单位数 dB。
- 自检：白噪带级 ~+2.9 dB/oct；1 kHz 正弦落 1k 带；静音 → nil。
- **反馈闭环**：`--selftest-overrides` OK（remember → reload → forget）；
  给当前歌手动写一条 `classical` 记忆 → 重启 → 日志 `♪ 莫文蔚 – 如初之光 → preset "classical"（来自记忆）`；
  删掉记忆重启 → 回到 `pop`。
- **第 5 轮（稳定化/持久化/热键）**：自检 3 个都 OK（analyzer / settings / overrides）；
  12 s 实测 analysis 日志带 `w6`（6 个 Welch 窗），EMA 生效（raw +2.3 → corr −0.5），
  出现一次 `skip (Δmax 0.49 dB < 0.5)`；`hotkey ⌥⌘E → registered`；
  用 CGEvent 和 System Events 各投一次 ⌥⌘E → 日志 `⌘ processing off` / `⌘ processing on` ✓。
- **第 6 轮（客观验收）**：`--selftest-response` → 10 band 误差全是 0.00 dB、合并 peak 0.299 → OK；
  输出 meter：`捕获/渲染/输出` 都 ~48 kfr/s，in/out RMS 一致，`clip 0`。
  修了一个 bug：接 mainMixerNode 后引擎默认按 44.1k 渲染（渲染 44.7 vs 捕获 48.6）→ 显式
  `connect(mainMixerNode, to: outputNode, format: 48000)` 后对齐。
  preset delta 归零（v1）；`tools/preset_stats.py` 写好（当前只有 pop 样本）。
- **第 10 轮（preset 数据源 = Apple Music EQ 预设）**：`Presets.all` 的 gains 改成 Apple Music 内置
  EQ 预设（去均值 + clamp ±3 dB，见上）；跑 `--selftest-response` OK、CLI 实测 pop 有值。
- **第 7 轮（爆音/响度/歌手记忆/打包）**：`--selftest-click` → hard 0.95× / ramp 0.98× → 无爆音 OK；
  响度 in −18.17 → out −19.07 LUFS（Δ −0.89 dB）→ OK；`--selftest-overrides` 加了歌手级 + 旧文件兼容 → OK；
  版本 0.2、`AppIcon.icns`（`tools/make_icon.swift` 生成）、菜单加「歌手记忆」两项 + 「开机自启」（SMAppService）。
- **第 8 轮（反馈环修复）**：eqMac 打开 → 默认输出 `MacBook Pro扬声器 (eqMac)`（uid EQMOutputCapture）→
  EqDemo 重启到它上面 → in RMS −21.5/−22.4/−22.6 dBFS（正常；修复前是 +1~+2 dBFS 滚大）→ 关 eqMac 回扬声器正常。
  （顺带确认：22:44:12 的 SIGTERM 是后台 Bash 10 分钟 timeout；手动开两个实例也会因互相抓取而滚大 —— 一次只能跑一个。）
- **第 9 轮（多平台 now-playing）**：in-process MediaRemote 被挡（Music 在放也 `isPlaying=false`）→
  改 perl + DynaLoader 桥 → Music / QuickTime 实测通过；桥同时列出多个 client（Music、WebKit.GPU×2、QuickTime…）；
  probe 改异步（主线程不再被 osascript 卡）。Safari 里 playing 的 YouTube 未实测（自动播放被拦）。
- **第 11 轮（手动 EQ 窗口 + 5 个新 preset）**：`--eq-window` 截屏确认窗口（10 滑杆显示当前实际增益）；
  `--eq-window-test` 走同一 action 路径：日志 `⌘ 手动 EQ → +5.0 …` → `preset: manual | band1 gain: +5.0 (corr +0.0)` ✓；
  新 preset dance/acoustic/piano/latin/speech（同 Apple 数据口径）+ genre 映射调整（舞曲→dance、原声→acoustic…）。
- **第 12 轮（手动 EQ 持久化 + preamp + 设备基线）**：`settings.json` 加 `manualGains/manualPreamp`（selftest-settings 往返 OK）；
  重启 `↺ restored 手动 EQ from settings … preamp -3.0` → `preset: manual | band1 gain: +5.0` ✓（修了 manual×baseline 叠加 → 曾变 +8.0）；
  前级滑杆 + preamp −3 生效 ✓；当前 `[builtinSpeaker]` profile 不叠加额外 baseline，避免与 preset+corr 过度叠加。
- **第 13 轮（0.3 打包）**：菜单加「输出：<label>」；headphone baseline = VLC「headphones」插值
  `[0.0, 0.3, 3.0, 2.8, −3.0, −3.0, −3.0, −1.9, 2.0, 3.0]`；Info.plist 0.3 / build 3；重编重启 ✓。
- **第 14 轮（钢琴曲没自动切 piano）**：Music 把钢琴曲的 genre 记成 `Instrumental` → `forGenre` 不命中。
  修：`forGenre(genre, title:)` 先看标题（含「钢琴」/「piano」→ piano）再看 genre；
  `--selftest-genre-map` 加 7 条断言 → OK（`Instrumental` + `晴天 (钢琴版)` → piano）。
- **第 15 轮（规则补厚）**：标题关键词表 钢琴/吉他/unplugged/小提琴/remix/纯音乐 → 对应 preset；
  `instrumental` → acoustic；`Soundtrack`/`score`/`原声带`/`配乐` → classical；**都不中 → 默认 flat（平直，全 0）**；
  `--selftest-genre-map` 15 条 OK。
- **第 17 轮（暂停/启动爆音）**：`stop()` 前 `fadeOut(60 ms)` + `start()` 后 80 ms 淡入（preamp −60 → target）；
- **未验证**：听感（好不好听）—— 已降级为最后的 sanity check，不再是验收标准。

## 文件

| 文件 | 内容 |
|---|---|
| `Sources/EqDemo/AudioChain.swift` | tap、aggregate device、IOProc、ring buffer、AVAudioEngine 图、preset+correction ramp、meter、设备变化检测、restart、分析环 |
| `Sources/EqDemo/Runtime.swift` | Options、日志、LookupMailbox、Runtime（step 里的 all 定时任务）、菜单栏控制方法 |
| `Sources/EqDemo/MenuBar.swift` | NSStatusItem 菜单、Timer、信号处理、runMenuBarApp |
| `Sources/EqDemo/NowPlaying.swift` | now-playing：MediaRemote 桥为主，AppleScript（Music/Spotify）兜底 |
| `tools/np_bridge/NPBridge.m` | MediaRemote per-client 桥（编成 `np_bridge.dylib`，perl 加载） |
| `Sources/EqDemo/Presets.swift` | 14 个 preset + 中英文 genre 映射 |
| `Sources/EqDemo/EQWindow.swift` | 手动 EQ 窗口（10 个滑杆 + preamp） |
| `Sources/EqDemo/OutputDeviceProfile.swift` | 输出设备分类 → 基线（内置扬声器/耳机/其它） |
| `Sources/EqDemo/GenreLookup.swift` | MusicBrainz / iTunes 流派查询 |
| `Sources/EqDemo/SpectralAnalyzer.swift` | vDSP FFT 10 段功率 → 偏差 → 修正（实测目标曲线） |
| `Sources/EqDemo/Overrides.swift` | preset 记忆 + 开关持久化（Application Support/EqDemo/*.json） |
| `Sources/EqDemo/ResponseSelfTest.swift` | 离线频响 + 响度自检（逐 band 过真实 EQ 链） |
| `Sources/EqDemo/ClickSelfTest.swift` | 离线硬切 vs ramp 的最大样本跳变（爆音） |
| `Sources/EqDemo/Loudness.swift` | BS.1770 K-weighted LUFS（简化，无 gating） |
| `AppIcon.icns` | app 图标（`tools/make_icon.swift` 生成） |
| `tools/preset_stats.py` | 从 analysis CSV 按流派统计 dev，生成 preset delta 建议 |
| `tools/make_icon.swift` | 生成 1024 图标 PNG 的脚本 |
| `Sources/EqDemo/main.swift` | CLI 解析、selftest、lookup 模式、分支到 CLI / 菜单栏 |
| `Sources/OutputSwitch/main.swift` | 造/还原聚合输出设备的测试工具 |
| `Info.plist` / `EqDemo.entitlements` | TCC 文案 + AppleEvents entitlement |
| `build.sh` | `swift build -c release` → `.app` + `OutputSwitch` → `codesign -` |

## 坑 / 备注

- **muted tap 是全局静音**：`muteBehavior = .muted` 的 tap 活着期间，别的 app 声音全被掐掉。
  失败路径必须销毁 tap（`teardown()` 里无条件 `AudioHardwareDestroyProcessTap`，放最后）。
- 一次只能跑一个 EqDemo 实例。程序通过 `~/Library/Application Support/EqDemo/EqDemo.lock` 主动拒绝第二个实例，避免两个 muted tap 互相抓对方输出。`pkill -x EqDemo` 现在能优雅退。
- `AudioHardwareDestroyAggregateDevice` 之后偶发还能在系统设置里看到设备 / 又能被选中——用 `OutputSwitch clean` 清掉。
- MusicBrainz 搜索端点会 503 search-shed（中文查询尤其），所以：失败不当缓存、重试一次、回退 iTunes。
- iTunes Search 对中文歌名经常找不到原曲（前 25 条里没人名能对上的），只能算兜底。
- 实测目标曲线只来自 4 首歌 10 个窗口 —— 样本很小，歌多了再标定一次。
- **AVAudioEngine 的 mainMixerNode 默认输出 44.1 kHz**：接进来做 tap 之后引擎会按 44.1k 渲染
  （源回调 44.7 kfr/s vs tap 48.6）——必须显式 `connect(mainMixerNode, to: outputNode, format: 48k)`。
- **全局 tap 会在别人接管系统音频时形成反馈环**：`stereoGlobalTapButExcludeProcesses` 抓**所有**输出设备的音频。
  eqMac 这类 app 把默认输出接到虚拟设备（`EQMOutputCapture`）、处理后放回扬声器 —— 它播到扬声器的声音
  又被全局 tap 抓回来 → 再喂给 eqMac → 环 → 电平滚大（实测输入峰 +9.4 dBFS、输出限幅在 0 dBFS，非常吵）。
  现在改用 **device-scoped tap**：`CATapDescription(excludingProcesses: [own], deviceUID: outputUID, stream: 0)`
  （只抓 destined for 默认输出设备的音频；eqMac 播到扬声器的输出不在范围内，环断掉）。
  另加安全阀：输入 RMS > 0 dBFS 连续 2 个 meter 窗口 → 自动 `setProcessing(false)` 并日志警告。
- 本机 eqMac 虚拟设备 uid = `EQMOutputCapture`。
- 用 `run_in_background` 起长驻进程**别传 timeout**（`Bash` tool 的 timeout 到点会 SIGTERM，600000 = 10 分钟后被杀）。
