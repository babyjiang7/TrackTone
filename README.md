# Ai Equlizer（EqDemo 0.2）

一个 macOS 菜单栏小工具的实验 demo：**抓系统音频 → 按当前歌曲分析频谱 → 自动叠加修正 → 回放**。

- 调研笔记（eqMac / Lyrimuse / EqLume 等开源方案、许可证、可切入空白）：[NOTES.md](NOTES.md)
- 代码、链路细节、全部命令行选项、自检与实测记录：[demo/README.md](demo/README.md)
- 收尾总结（做了什么 / 验了什么 / 没验什么）：[SUMMARY.md](SUMMARY.md)

## 它做什么

- 用 Core Audio process tap 抓系统音频（`.muted`，免虚拟驱动），过 10 段 `AVAudioUnitEQ` + limiter 后回放到默认输出设备
- 读当前播放的歌：MediaRemote per-client 桥（所有在系统注册「正在播放」的播放器：Music / Spotify / 浏览器 / QuickTime / 播客…），AppleScript 兜底；MusicBrainz / iTunes / 中文 genre 本地映射补流派
- **按这首歌**做频谱分析（Welch 多窗 → 10 段相对目标曲线的偏差 → EMA 平滑 → 温和修正，±2.5 dB）
- 手动选 preset 会**记住这首歌**（`overrides.json`）；菜单里还可以「这位歌手都用…」
- 菜单栏状态 `EQ · 流行`；全局热键 **⌥⌘E** 切 原声 ↔ EQ；暂停 EQ；开机自启；设备切换自动重建链路
- 客观验收：`--selftest-response`（离线频响/响度）、`--selftest-click`（硬切 vs ramp 爆音对比）等

## 快速开始

```bash
cd demo
./build.sh                       # swift build -c release → build/EqDemo.app（带图标）
./build/EqDemo.app/Contents/MacOS/EqDemo        # 菜单栏模式
./build/EqDemo.app/Contents/MacOS/EqDemo --help  # CLI 选项
```

首次运行需要「音频录制」权限；首次读 Music 会弹「自动化」授权。

## 目录

```
NOTES.md            调研 + 每一轮改动记录
README.md           ← 这个
LICENSE             MIT
demo/               源码、构建脚本、自检工具
  Sources/EqDemo/   主程序
  Sources/OutputSwitch/  设备切换测试工具
  tools/            preset_stats.py、make_icon.swift
  build/EqDemo.app  产物
```

## 自检（都跑一遍 ≈ 10 秒）

```bash
cd demo
BIN=build/EqDemo.app/Contents/MacOS/EqDemo
$BIN --selftest-analyzer    # FFT/频段分析器：白噪斜率、1kHz、静音
$BIN --selftest-overrides   # preset 记忆（歌 / 歌手 / 旧文件兼容）
$BIN --selftest-settings    # 开关持久化
$BIN --selftest-response    # 离线频响（真 AVAudioUnitEQ 逐 band）+ 响度
$BIN --selftest-click       # 硬切 vs ramp 的最大样本跳变（爆音）
```

## 已知未做 / 注意

- 听感没有当作验收标准（已用上面这些数字指标代替；最终「好不好听」还是你说了算）
- 流派 preset 的 delta 来自 **Apple Music 内置 EQ 预设**（去均值 + clamp ±3 dB）——Apple 的口味，不是测量
- 实测目标曲线只来自 4 首歌 10 个窗口，样本小
- app 只在本地 ad-hoc 签名（没公证）；`SMAppService` 开机自启在 /Applications 里更稳
