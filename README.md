<p align="center">
  <img src="assets/icon.jpg" alt="HiFi SRC Bypass Icon" width="160">
</p>

<h1 align="center">HiFi SRC Bypass</h1>

<p align="center">
  <b>全机型通用 Android 音频高解析直通（SRC 绕过）模块</b><br>
  支持 USB 小尾巴 / 有线耳机高采样率与高位深直通 · 混音率对齐 · 外放响度调谐 · 中英双语 WebUI
</p>

<p align="center">
  <b>简体中文</b> · <a href="README_EN.md">English</a>
</p>

<p align="center">
  <a href="https://github.com/lizi600jin/hifi-src-bypass/releases/latest"><img src="https://img.shields.io/badge/release-v2.0.3-D93829?style=flat-square" alt="Release v2.0.3"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-blue?style=flat-square" alt="License GPL-3.0"></a>
  <img src="https://img.shields.io/badge/platform-Magisk%20%7C%20KernelSU%20%7C%20APatch-0E8A5F?style=flat-square" alt="Magisk / KernelSU / APatch">
</p>

---

## 简介

**HiFi SRC Bypass** 是一款面向全机型 Android 设备的 systemless 音频增强模块，基于本机原厂音频配置实时生成补丁，不写入系统分区、不依赖固定机型模板，可一键无损还原。

- **USB 小尾巴 / 有线耳机高解析直通**：解除系统策略与 USB HAL 采样率上限（支持 48k ～ 384 kHz），补齐 16 / 24 / 32-bit 位深。
- **全局混音与 HiFi 通道对齐**：支持对齐 44.1k / 48k / 192k / 384 kHz，减少常见音乐 App 的非必要重采样。
- **内置扬声器与响度调谐**：支持扬声器采样率 / 位深独立设置、音量曲线末档解锁与机型适配的外放响度增强。
- **可视化中英双语 WebUI & 自检工具**：支持自动识别小尾巴能力、一键预设、分区折叠式自检报告、开机安全网与安装冲突检测。

---

## 更新日志（v2.0.3）

### 新增与优化
- **中英双语界面**：WebUI 与自检文案全面支持中英切换（默认中文，右上角按钮一键切换）。
- **自检界面重构**：深度校验与自检报告改为折叠分区卡片，顶部直接给出「是否生效」结论，点按展开查看详细内容。
- **应用与挂载提速**：大幅缩短点击「应用并生效」时的等待时间，开机自启更稳定。
- **开源协议更新**：正式采用 **GNU General Public License v3.0 (GPL-3.0)**。

### 问题修复
- 修复部分机型接入小尾巴（如 TP55）时被锁 24bit / 48 kHz，以及自检误判为解码器硬件上限的问题。
- 修复 ColorOS 17（如 OPPO Find X8 Ultra + Apple Music）无法切换到 44.1 kHz、以及从 96 kHz 无法直接切回 48 kHz 的问题。
- 修复澎湃 OS 4（如小米 15 Pro + 乐彼 W3-121 等）切歌或快进时强制回落混音通道的问题。
- 修复荣耀机型连接蓝牙 LE Audio / LC3 耳机进入游戏后音量突变、音质劣化，且还原或卸载后问题依旧残留的问题。
- 修复 WebUI 滑动到底部继续下拉时自定义壁纸被放大的显示问题。

<details>
<summary>历史版本摘要（v1.6 ～ v2.0.2）</summary>

- **v2.0.2**：新增音量曲线末档解锁、外放响度重做、内置声卡自检、安装冲突检测与全新 WebUI。
- **v2.0.0**：新增 Smart PA 功率调节、开机安全网超时保护、QTI 44.1 kHz 混音兼容性提醒与 MTK 类原生适配。
- **v1.9.x**：新增扬声器独立采样率/位深档位、开机安全网与 WebUI 自定义背景功能。
- **v1.8 / v1.6**：全机型通用规则化架构，并入原 `op13-hifi-src-bypass` 全部功能。

</details>

---

## 核心功能与档位

| 功能项 | 可选范围 | 说明 |
|---|---|---|
| **HiFi 直通上限** | `48k` / `96k` / `176.4k` / `192k` / `352.8k` / `384 kHz` | 决定小尾巴 / 有线直通通道允许的最高采样率，建议不超过解码器实测上限 |
| **直通位深上限** | `16` / `24` / `32 bit` | 向下兼容补充，不删除原厂已有位深 |
| **全局混音采样率** | `44.1k` / `48k` / `192k` / `384 kHz` | 常规推荐 `48 kHz`；纯 CD 曲库可选 `44.1 kHz` |
| **HiFi 通道率** | `auto` / `44.1k` ～ `384 kHz` | 针对厂商 HiFi 通道锁定目标采样率，默认 `auto` |
| **一键预设** | 自动识别 / 96k / 192k / 384k / 44.1k 对齐 | 推荐插上小尾巴后直接使用「自动识别」 |
| **扬声器与响度** | 采样率 / 位深 / 音量曲线解锁 / 真实响度增强 | 与 USB 通道互不干扰，按需开启 |
| **深度校验 (`hifi doctor`)** | 折叠分区结论 | 播放音乐时运行，直接判断当前输出是否生效及实际采样率/位深 |

---

## 安装与使用

### 1. 安装
1. 前往 [Releases](https://github.com/lizi600jin/hifi-src-bypass/releases/latest) 下载最新的 `hifi-src-bypass-v*.zip`。
2. 在 **Magisk / KernelSU / APatch** 中刷入模块并重启手机。
   - 若此前安装过旧版 `op13-hifi-src-bypass` 或其他修改同批音频策略的模块，请先卸载旧模块并重启。

### 2. WebUI 使用（推荐）
- 在 KernelSU / APatch 管理器中点击模块卡片的 **WebUI** 即可打开控制面板（Magisk 用户可配合 WebUI 启动器或命令行使用）。
- 插上小尾巴后可点击 **「自动识别」** 一键配置，或手动选择档位后点击 **「应用并生效」**。
- 播放音乐时点击 **「深度校验」** 可直观查看当前输出是否生效；右上角按钮可随时切换中/英文界面。

### 3. 命令行使用
```sh
# 查看当前状态
sh /data/adb/modules/hifi_src_bypass/bin/hifi status

# 自动识别小尾巴并应用
sh /data/adb/modules/hifi_src_bypass/bin/hifi preset auto

# 手动设置档位并生效
sh /data/adb/modules/hifi_src_bypass/bin/hifi set max 384000 bitdepth 32
sh /data/adb/modules/hifi_src_bypass/bin/hifi apply

# 运行深度校验（建议在播放音乐时执行）
sh /data/adb/modules/hifi_src_bypass/bin/hifi doctor

# 一键无损还原原厂策略
sh /data/adb/modules/hifi_src_bypass/bin/hifi restore
```

### 4. 还原与卸载
- **临时停用**：在 WebUI 点击 **「一键还原」** 或执行 `hifi restore`，立即卸载挂载并恢复原厂音频设置。
- **彻底卸载**：在 Root 管理器中卸载模块并重启，所有残留配置与属性会自动清理，系统分区零改动。

---

## 已验证机型与注意事项

| 机型 | 芯片 | 系统环境 | 状态 |
|---|---|---|---|
| Redmi Note 11T Pro (`xaga`) | 天玑 8100 | 澎湃 OS 4 (Android 17) / 类原生 Android 16 | ✅ 已验证 |
| OnePlus 13 (`OP5D0DL1`) | 骁龙 8 至尊版 | ColorOS / Android 16 | ✅ 已验证 |
| Redmi K20 Pro (`raphael`) | 骁龙 855 | 澎湃 OS / Android 16 | ✅ 已验证 |
| vivo PD2408 (`V2408A`) | 骁龙 8 至尊版 | OriginOS / Android 16 | ✅ 已验证 |

**使用须知**：
- 请勿将直通上限设高于小尾巴实际支持的最高采样率，否则可能无声（推荐用「自动识别」匹配）。
- 部分高通新架构机型若把全局混音率设为 `44.1 kHz`，扬声器可能出现杂音，此时保持混音率 `48 kHz` 即可。
- 蓝牙耳机（含 LE Audio / LC3）通路默认完全不改动；若荣耀机型曾开启过「DSP 位宽强制」，请保持其为关闭（原厂）并执行一次「一键还原」。
- **HarmonyOS NEXT (5+)** 不支持本模块。
- 遇到未适配机型时，请在 WebUI 中采集 **「机型适配信息」**（或运行 `hifi adapt`）附带机型、系统版本和小尾巴型号提交 Issue。

---

## 开源协议

本项目基于 **GNU General Public License v3.0 (GPL-3.0)** 协议开源，完整条款见 [LICENSE](LICENSE)。

- 你可以自由使用、学习、修改本模块。
- 如果你分发修改后的版本，须以相同 GPL-3.0 协议开源并公开对应源码。

---

## 致谢

- [USB Samplerate Unlocker](https://github.com/yzyhk904/usb-samplerate-unlocker) — USB HAL 采样率表解锁思路
- [Hydro-Br-leur](https://github.com/Hydro-Br-leur) — systemless 绑定挂载音频策略思路
- USB_SampleRate_Changer_WebUI — WebUI 与 USB DAC 检测参考
- Android AOSP / Magisk / KernelSU / APatch 社区
