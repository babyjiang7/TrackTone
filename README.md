# TrackTone（0.3）

一个 macOS 菜单栏音频工具：**抓系统音频 → 按当前歌曲分析频谱 → 自动叠加修正 → 回放**。

- 调研笔记（eqMac / Lyrimuse / EqLume 等开源方案、许可证、可切入空白）：[NOTES.md](NOTES.md)
- 代码、链路细节、全部命令行选项、自检与实测记录：[demo/README.md](demo/README.md)
- 收尾总结（做了什么 / 验了什么 / 没验什么）：[SUMMARY.md](SUMMARY.md)

## 它做什么

- 用 Core Audio process tap 抓系统音频（`.muted`，免虚拟驱动），过 10 段 `AVAudioUnitEQ` + limiter 后回放到默认输出设备
- 读当前播放的歌：MediaRemote per-client 桥（所有在系统注册「正在播放」的播放器：Music / Spotify / 浏览器 / QuickTime / 播客…），AppleScript 兜底；MusicBrainz / iTunes / 中文 genre 本地映射补流派
- **按这首歌**做频谱分析（Welch 多窗 → 10 段相对目标曲线的偏差 → EMA 平滑 → 温和修正，±2.5 dB）
- 手动选 preset 会**记住这首歌**（`overrides.json`）；菜单里还可以「这位歌手都用…」
- 菜单栏状态 `EQ · 流行`；全局热键 **⌥⌘E** 切 原声 ↔ EQ；暂停 EQ；开机自启；设备切换自动重建链路
- 默认关闭自动跟随和按歌频谱修正，避免改变已经经过系统调音的内置扬声器；用户可以从菜单手动开启
- 客观验收：`--selftest-response`（离线频响/响度）、`--selftest-click`（硬切 vs ramp 爆音对比）等

## 快速开始

```bash
cd demo
./build.sh                       # swift build -c release → build/TrackTone.app（带图标）
./build/TrackTone.app/Contents/MacOS/TrackTone        # 菜单栏模式
./build/TrackTone.app/Contents/MacOS/TrackTone --help  # CLI 选项
```

首次运行需要「音频录制」权限；首次读 Music 会弹「自动化」授权。

## 界面预览

<p align="center">
  <img src="docs/assets/tracktone-icon.svg" width="160" alt="TrackTone icon">
</p>

<p align="center">
  <img src="docs/assets/menu-bar-preview.svg" width="800" alt="TrackTone menu bar preview">
</p>

<p align="center">
  <img src="docs/assets/manual-eq-preview.svg" width="800" alt="TrackTone manual EQ preview">
</p>

这些是干净的界面矢量预览图，避免把开发机桌面或其它应用窗口带进公开仓库。

## 项目状态

这是一个面向 Apple Silicon 的 macOS 实验性开源 demo。它已经完成本机实时链路、设备切换、自动 preset、手动 EQ 和离线自检，当前定位仍是个人使用与技术验证。

当前验证环境是 macOS 27.3、Apple Silicon。Swift Package 的最低部署版本是 macOS 14.2。项目没有提供公证安装包，也没有按 Mac App Store 发布路径设计。

## 权限、隐私与网络

- Core Audio process tap 使用「音频录制」权限。音频在内存中经过 EQ 后回放，项目不会默认把音频写入文件或上传。
- `--analysis-csv` 和 `--log` 只有在用户显式指定路径时才会写文件。
- 读取 Apple Music / Spotify 当前播放信息时，系统可能请求 AppleEvents 自动化权限。
- 流派本地映射未命中时，默认会把艺人名和歌名查询 MusicBrainz，随后可能查询 iTunes Search。使用 `--no-lookup` 可以关闭网络流派查询。
- now-playing 主路径使用 MediaRemote per-client 私有 API，并通过 `/usr/bin/perl` 加载桥接 dylib。这个路径可能随 macOS 更新失效，也不适合直接走 Mac App Store 审核。

## 已知限制

- 目标曲线来自 4 首歌的 10 个分析窗口，属于实验参数，不代表通用音乐标准。
- 自动 EQ 分析的是当前输出设备上的系统混音，可能包含其它应用、通知音或系统提示音。
- Safari / Chrome 中真实播放的 YouTube、长时间稳定性和完整耳机设备矩阵仍未充分验证。
- 内置扬声器 baseline 当前为零，耳机 baseline 使用 VLC 预设的插值版本，听感仍需要按设备验证。
- 当前构建使用本地 ad-hoc 签名，未公证。实时路径使用 C11 `stdatomic` 封装，仍需在更多硬件和长时间运行中继续验证。

## 目录

```
NOTES.md            调研 + 每一轮改动记录
README.md           ← 这个
LICENSE             MIT
docs/assets/        图标与界面预览图
demo/               源码、构建脚本、自检工具
  Sources/EqDemo/   主程序
  Sources/OutputSwitch/  设备切换测试工具
  tools/            preset_stats.py、make_icon.swift
  build/TrackTone.app  产物
```

## 自检（都跑一遍 ≈ 10 秒）

```bash
cd demo
BIN=build/TrackTone.app/Contents/MacOS/TrackTone
$BIN --selftest-analyzer    # FFT/频段分析器：白噪斜率、1kHz、静音
$BIN --selftest-overrides   # preset 记忆（歌 / 歌手 / 旧文件兼容）
$BIN --selftest-settings    # 开关持久化
$BIN --selftest-response    # 离线频响（真 AVAudioUnitEQ 逐 band）+ 响度
$BIN --selftest-click       # 硬切 vs ramp 的最大样本跳变（爆音）
$BIN --selftest-genre-map   # genre / 标题到 preset 的映射
$BIN --selftest-ring        # RingBuffer 跨环绕、欠载和溢出边界
```

## 已知未做 / 注意

- 听感没有当作验收标准（已用上面这些数字指标代替；最终「好不好听」还是你说了算）
- 流派 preset 的 delta 来自 **Apple Music 内置 EQ 预设**（去均值 + clamp ±3 dB）——Apple 的口味，不是测量
- 实测目标曲线只来自 4 首歌 10 个窗口，样本小
- app 只在本地 ad-hoc 签名（没公证）；`SMAppService` 开机自启在 /Applications 里更稳
