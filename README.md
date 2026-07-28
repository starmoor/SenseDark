# SenseDark（光感深色）

[简体中文](#简体中文) | [English](#english) | [截图 / Screenshots](#示例截图--screenshots)

---

<a id="简体中文"></a>

## 简体中文

**SenseDark（光感深色）** 是一款根据环境光传感器（lux）自动切换 iOS 系统浅色/深色外观的越狱插件，同时支持 **roothide** 与 **rootless** 越狱环境。

配置入口位于 **设置 → 显示与亮度 → 自动 → 选项** 中的第三项**「根据环境光」**（与「日落到日出」「自定义时段」并列），选中后可原地展开浅色/深色阈值、切换延迟、采样间隔、低电量策略、手动切换暂停与实时环境光读数；「设置」主列表另提供入口，用于快速跳转「显示与亮度」及切换界面语言（跟随系统 / 简体中文 / English / Русский）。

### 特性

- **原生选项页配置**：在系统「自动 → 选项」页面中作为第三项出现，展开即可调整全部核心参数并查看实时 lux 读数。
- **双阈值滞回与防抖**：默认浅色阈值 ≥ `130 lux`、深色阈值 ≤ `20 lux`，配合切换延迟（默认 `2 s`），有效避免光线临界闪烁或短暂遮挡误触发。
- **省电与场景自适应**：灭屏时自动停止传感器采样、解锁即刻恢复；支持在低电量模式下保持不变、降频采样或暂停切换。
- **尊重手动操作**：在控制中心或系统设置中手动切换浅色/深色后自动暂停接管，直到下次解锁或手动恢复。
- **四语界面支持**：内置跟随系统 / 简体中文 / English / Русский 四种语言。

### 工作原理

- 仅由 SpringBoard 通过 `IOHIDEventSystemClient`（vendor page `0xff00`、usage `4`）订阅环境光传感器，并向设置进程实时同步当前照度（lux）与运行状态。
- 通过 UIKit 的 `UISUserInterfaceStyleMode` 执行外观切换；当系统「自动」处于开启状态时改用 `setOverride:`，不会导致系统「自动」开关被弹回关闭或使「选项」入口消失。

### 安装与兼容性

1. 在 Sileo 或 Zebra 中添加软件源 `https://repo.rusti.cc/ios/`，按你的越狱类型安装 `SenseDark (roothide)` 或 `SenseDark (rootless)`；也可从 Releases 下载 `.deb` 并通过 `dpkg -i` 手动安装。
2. 依赖 `mobilesubstrate`（ElleKit）与 `preferenceloader`。
3. 实测环境为 **iOS 17.2（roothide Bootstrap）**；`rootless` 包已提供完整构建，但尚未在 rootless 真机上实测。

### 致谢

核心传感器订阅与切换思路参考 [skittyblock/LightsOut](https://github.com/skittyblock/LightsOut)（GPLv3）；选项页集成、时段共存、防抖、低电量策略、多语言与 roothide 适配均为独立重写实现。

---

<a id="english"></a>

## English

**SenseDark** automatically switches iOS Light/Dark appearance based on the ambient light sensor (lux), supporting both **roothide** and **rootless** jailbreaks.

Configuration lives inside **Settings → Display & Brightness → Automatic → Options** as a third option, **Ambient Light**, alongside *Sunset to Sunrise* and *Custom Schedule*. Selecting it expands in-place controls for light/dark thresholds, switch delay, sampling interval, Low Power Mode policy, pause-on-manual-switch, and a live lux readout. A standalone Settings pane also provides a quick jump to Display & Brightness and an in-app language switcher (Follow System / 简体中文 / English / Русский).

### Features

- **In-Place Options Control**: Added as the third choice in *Automatic → Options* with inline threshold sliders and live lux readout.
- **Dual-Threshold Hysteresis & Debounce**: Defaults of light ≥ `130 lux`, dark ≤ `20 lux`, and a `2 s` hold delay prevent flickering near boundaries or from brief shadows.
- **Screen-Off & Low Power Aware**: Stops sampling when the screen turns off and resumes on unlock; configurable Low Power Mode policy (keep normal, slow down, or pause).
- **Respects Manual Toggles**: Manually changing appearance in Control Center or Settings pauses automation until the next unlock (or until resumed manually).
- **Multilingual UI**: Supports Follow System, Simplified Chinese, English, and Russian.

### How It Works

- SpringBoard subscribes to the ambient light sensor via `IOHIDEventSystemClient` (vendor page `0xff00`, usage `4`) and publishes live lux readings and state to Settings.
- Appearance switches via UIKit's `UISUserInterfaceStyleMode`; when native *Automatic* is enabled, it uses `setOverride:` so the system toggle stays enabled and the *Options* row remains accessible.

### Install & Compatibility

1. Add `https://repo.rusti.cc/ios/` in Sileo or Zebra and install `SenseDark (roothide)` or `SenseDark (rootless)` for your jailbreak, or download a `.deb` from Releases and install with `dpkg -i`.
2. Requires `mobilesubstrate` (ElleKit) and `preferenceloader`.
3. Developed and tested on **iOS 17.2 (roothide Bootstrap)**. The `rootless` package builds cleanly, though it has not yet been tested on a physical rootless device.

### Credits

Core sensor subscription and appearance-switching approach inspired by [skittyblock/LightsOut](https://github.com/skittyblock/LightsOut) (GPLv3); the Options integration, schedule coexistence, debounce, Low Power Mode handling, localization, and roothide support are written from scratch.

---

## 构建 / Build

```bash
git clone https://github.com/starmoor/SenseDark.git && cd SenseDark

# roothide (requires theos-roothide)
THEOS=~/theos-roothide make package THEOS_PACKAGE_SCHEME=roothide FINALPACKAGE=1

# rootless
THEOS=~/theos make package THEOS_PACKAGE_SCHEME=rootless FINALPACKAGE=1
```

## 示例截图 / Screenshots

<p><img src="docs/screenshot-1.png" width="340" alt="Display &amp; Brightness → Automatic → Options with Ambient Light selected, live lux readout, and light threshold"> <img src="docs/screenshot-2.png" width="340" alt="Dark threshold, switch delay, sampling interval, low power policy, and pause on manual switch"></p>

## 反馈 / Support

- [starmoordev@gmail.com](mailto:starmoordev@gmail.com)
