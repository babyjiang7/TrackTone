# 收尾总结 — TrackTone 0.3（2026-12-22，更新至第十三轮）

> 一句话：**macOS 菜单栏小工具，抓系统音频 → 看清现在放什么歌 → 按流派 preset + 按这首歌的频谱修正 → 过 10 段 EQ 回放。**
> 代码在 `demo/`，细节见 `NOTES.md`（十三轮记录）和 `demo/README.md`。

---

## 现在能做什么

- **抓系统音频**：Core Audio process tap（device-scoped、`.muted`、排除自己）→ 私有聚合设备 → `AVAudioSourceNode` → 10 段 `AVAudioUnitEQ` → limiter → 默认输出设备。免虚拟驱动。
- **知道现在放什么**：MediaRemote per-client 桥（在 `/usr/bin/perl` 里 DynaLoader 加载 `np_bridge.dylib`）——Music / Spotify / 浏览器 / QuickTime / 播客…… 谁在放就认谁；Music 用 AppleScript 补 genre。AppleScript 兜底。
- **流派 → preset**：14 个 preset（平直/流行/摇滚/电子/嘻哈/爵士/古典/节奏布鲁斯/人声 + 舞曲/原声/钢琴/拉丁/诵读），delta 来自 **Apple Music 内置 EQ 预设**（去均值 + clamp ±3 dB）。MusicBrainz → iTunes → 中文 genre 本地映射兜底。
- **手动 EQ 窗口**：菜单「手动 EQ…」→ 10 段滑杆 ±12 dB + 前级（−12…+6）+ 全部归零；拖动即切 `manual`（绝对增益，关 autoFollow / analysis，不叠 baseline）；曲线存 `settings.json`（重启恢复）。
- **输出设备基线**：内置扬声器保持全 0（Apple 已经做过设备调音）；耳机（3.5 hdpn / 蓝牙）使用 VLC headphones 插值；其它设备保持全 0；设备 UID、profile 或采样率变化会触发重建。
- **有效增益** = clamp(手动 Preset + 按歌修正 corr + 设备基线, ±12)；manual 模式只取 manual 值。
- **按这首歌修**：Welch 频谱 vs 实测目标曲线 → EMA + 死区 → ±2.5 dB 修正（`corr`）。
- **记忆**：手动选 preset 会记住「这首歌」（`overrides.json`，也有「这位歌手」级）。
- **菜单栏**：状态栏 `EQ · 流行`、手动 preset（中文标签）、自动跟随、按歌修正、暂停 EQ、歌手/歌曲记忆、开机自启、退出；热键 **⌥⌘E**。
- **设备变化**：默认输出 / 采样率一变就重建链路（eqMac 这类虚拟设备也测过）。
- **客观自检**：`--selftest-response / --selftest-click / --selftest-analyzer / --selftest-overrides / --selftest-settings`。

## 验收数字（全部实测，不听感）

| 指标 | 结果 |
|---|---|
| 捕获 / 渲染 / 输出 | 48.6 / 48.6 / 48.0 kfr/s，clip 0 |
| 频响（逐 band 过真实 EQ） | 10 band 误差 0.00 dB；合并 peak 0.299 |
| 响度（BS.1770 K-weighted） | −18.17 → −19.07 LUFS，Δ −0.89 dB（≤3） |
| 切换爆音（硬切 vs 250 ms ramp） | max\|Δsample\| 0.0498（0.95×）/ 0.0513（0.98×）≤ 稳态 0.0524 → 无爆音 |
| 设备切换 | 聚合设备 + 用户手动切换 6/6 全对；eqMac 设备切换后 in RMS −21.5/−22.4/−22.6（正常） |
| MediaRemote 桥 | ~18 ms / 次；Music ✓、QuickTime ✓ |
| 手动 EQ | `--eq-window-test`：`手动 EQ → +5.0 … \| preamp −3.0` → `preset: manual \| band1 gain +5.0`；重启 `↺ restored …` ✓ |
| 设备基线 | 当前内置扬声器 baseline = 0，耳机使用 VLC headphones 插值；profile 变化会触发重建 |
| settings | `manualGains/manualPreamp` 往返 OK（selftest-settings） |
| 自检 | analyzer / overrides / settings / response / click 全 OK |

## 这十二轮怎么走过来的（详见 NOTES.md）

1. 调研（eqMac / Lyrimuse / EqLume）+ 最小链路跑通（tap → EQ → 输出）
2. 设备变化监听、流派查询（MusicBrainz/iTunes）、频谱修正
3. 菜单栏 + 设备切换测试工具 + 目标曲线校准（实测 4 首歌 10 窗）
4. 修「暂停 EQ 不起作用」（`processingDesired` 意图标志）
5. preset 记忆（per-track）→ 中文标签
6. Welch 多窗 + EMA 死区、开关持久化、⌥⌘E 热键
7. 客观验收（selftest-response / meter / preset_stats）+ preset delta 归零（v1）
8. 爆音 / 响度验收、歌手级记忆、打包（图标、0.2、LICENSE、README、开机自启）
9. **eqMac 反馈环修复**（全局 tap → device-scoped tap + runaway guard）
10. **多平台 now-playing**（MediaRemote 桥）+ probe 异步化
11. preset delta 数据源 = **Apple Music 内置 EQ 预设**
12. **手动 EQ 窗口**（10 滑杆）+ 5 个新 preset（共 14 个）；**手动曲线持久化 + preamp + 输出设备基线**（修 manual×baseline 叠加）
13. **0.3**：菜单显示「输出：<profile>」；耳机 baseline（VLC headphones 插值）；版本号 0.3 / build 3 重打包

## 没验 / 已知限制

- **听感**：从来没当验收标准（用上面的数字代替）；好不好听你说了算。
- 浏览器里**真的在播放**的 YouTube：Safari 默认拦有声自动播放，没测成（桥里能看到 WebKit.GPU 的元数据）。
- 实测目标曲线只来自 **4 首歌 10 个窗**，样本小。
- Apple 的 preset 值是「口味」不是测量。
- 私有 API（MediaRemote、`/usr/bin/perl` 加载）可能随 macOS 更新断。
- 只在本地 ad-hoc 签名；SMAppService 开机自启在 /Applications 更稳。
- **一次只能跑一个 TrackTone 实例**（两个会互相抓音频 → 电平滚大）。
- 用 `run_in_background` 起长驻进程别传 timeout（会 10 分钟后被 SIGTERM）。

## 怎么跑

```bash
cd demo && ./build.sh
./build/TrackTone.app/Contents/MacOS/TrackTone      # 菜单栏模式（或双击 app）
./build/TrackTone.app/Contents/MacOS/TrackTone --help
```

自检：
```bash
BIN=build/TrackTone.app/Contents/MacOS/TrackTone
$BIN --selftest-analyzer && $BIN --selftest-overrides && $BIN --selftest-settings \
  && $BIN --selftest-response && $BIN --selftest-click
```
