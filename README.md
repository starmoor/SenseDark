# SenseDark（光感深色）

Switch the system Light/Dark appearance automatically from the **ambient light sensor** — a tweak for roothide jailbroken iPhones.

Instead of a separate preference panel, SenseDark integrates directly into the native appearance settings: **Settings → Display & Brightness → Automatic → Options**, where a third choice **Ambient Light** appears alongside the system's *Sunset to Sunrise* / *Custom Schedule*. Selecting it expands an inline configuration group — thresholds, delay, sampling interval, manual-override behavior, and a **live lux readout** — all in the native UI, in Chinese / English / Russian. A small guide pane with a one-tap jump to Display & Brightness is also added under Settings.

中文说明见[下方](#中文说明)。

## How it works

- Subscribes to the ALS HID service (`IOHIDEventSystemClient`, vendor page `0xff00` / usage `4`, `ReportInterval` controls sampling) — only inside SpringBoard
- Switches appearance through UIKit's private `UISUserInterfaceStyleMode`; when the native *Automatic* mode is active it uses `setOverride:` so the system toggle stays on and the *Options* row doesn't disappear
- **Hysteresis**: lux ≥ light threshold → Light, lux ≤ dark threshold → Dark; the gap between the two prevents flicker at the boundary
- **Debounce**: light must stay past the threshold for N seconds before switching — a passing shadow won't trigger anything
- **Manual override**: changing appearance manually in Control Center/Settings pauses automation until the next unlock
- Screen off → sensor stops; unlock → resumes

The core pipeline — ALS subscription via `IOHIDEventSystemClient` (vendor page `0xff00`/usage 4, `ReportInterval` sampling), threshold hysteresis, manual-switch pause, screen-off pause, and switching via `UISUserInterfaceStyleMode` — follows the approach of skittyblock/LightsOut (GPLv3). The native Options-page integration, coexistence with the system *Automatic* schedule (`setOverride:`), time-based debounce, live lux readout, and roothide support are original. No code copied.

## Install

roothide Bootstrap / roothide Dopamine (arm64e package). Install the `.deb` via Sileo or `dpkg -i`, then respring. Requires roothide versions of mobilesubstrate (ElleKit) and PreferenceLoader.

## Build

```bash
git clone https://github.com/starmoor/SenseDark && cd SenseDark
THEOS=~/theos-roothide make package THEOS_PACKAGE_SCHEME=roothide FINALPACKAGE=1
```

Built with the [roothide theos fork](https://github.com/roothide/theos) — the mainline theos has no roothide scheme.

## Compatibility

Developed and verified on **iOS 17.2 (roothide Bootstrap)**. The private classes and PSSpecifier machinery used here exist on other iOS 15–17 versions, but only 17.2 is tested.

## Code layout

| File | Role |
| --- | --- |
| `Tweak.x` | SpringBoard side — ALS sampling, hysteresis/debounce, appearance switching, prefs hot-reload |
| `SenseDarkSettings.x` | Preferences side — hooks that inject the third radio option into the native Options page |
| `SDCommon.h` | Cross-process contract: prefs domain, darwin notification names, keys, defaults (single source) |
| `SDAmbientPanel.h` | The inline ambient config group — localization, prefs I/O, live lux readout, specifier construction |
| `SDPSSpec.h` | Private `PSSpecifier`/`PSListController` runtime helpers (dynamically probed, no private headers) |
| `SDALSClient.h` | ALS HID client — `IOHIDEventSystemClient` via `dlsym`, vendor page `0xff00`/usage 4 |
| `SDLog.h` | Async diagnostics (CFPreferences channel + optional socket probe), fully compiled out when `SD_DIAG=0` |
| `SenseDarkPrefs.m` | Guide pane bundle (PreferenceLoader entry) — one-tap jump into Display & Brightness |
| `artwork/` | Icon sources — SVG + `make-icon.sh` (qlmanage renders, ImageMagick resizes); store sizes 1024/256/128, Settings row icon ships in the bundle |

Both `SD_DIAG` switches default to **1** in the repo (diagnostics on); flip to 0 for release builds.

## 中文说明

**光感深色（SenseDark）**——环境光自动切换系统深浅色外观的 roothide 越狱插件。

无独立设置面板——直接集成进**设置 → 显示与亮度 → 自动 → 选项**：在系统的"日落到日出/自定义时段"之外新增第三项**「根据环境光」**，选中即在原生页面内展开配置组（浅色/深色阈值、切换延迟、采样间隔、手动切换暂停、实时环境光读数），界面为中/英/俄三语。设置里另有指引页，可一键跳转到显示与亮度。

- lux ≥ 浅色阈值切浅色、≤ 深色阈值切深色，中间为滞回区防临界抖动
- 越限需持续满足设定的秒数才切换，瞬时阴影不误触
- 控制中心/设置手动切外观后暂停自动，下次解锁恢复
- 灭屏停采样，解锁恢复
- 核心管线（`IOHIDEventSystemClient` 订阅环境光、双阈值滞回、手动切换暂停、灭屏停采样、`UISUserInterfaceStyleMode` 切换）参考 skittyblock/LightsOut（GPLv3）；原生选项页集成、与系统「自动」调度共存（`setOverride:`）、时间防抖、实时 lux 读数、roothide 适配为本项目原创；实现全部重写，无代码复制

在 iOS 17.2（roothide Bootstrap）实测开发；构建需 [roothide theos fork](https://github.com/roothide/theos)。
