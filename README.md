# SenseDark

[English](#english) · [截图](#截图--screenshots)

大白天钻进地下车库或电影院，屏幕亮得刺眼；关灯躺下时还没到日落定时，又得手动切深色？

**SenseDark** 直接读取手机的环境光传感器，按实际光照自动切换 iOS 浅色与深色外观——亮处变浅、暗处变深，不再受限于「日落到日出」或固定时间表。

### 主要功能

- **融入原生设置**：在 **设置 → 显示与亮度 → 自动 → 选项** 中新增第三项「根据环境光」，选中即可原地展开全部调节项与实时照度读数；系统自带的「自动」开关与控制中心深色按钮继续正常工作。
- **防闪烁与防误触**：浅色、深色双阈值之间留有缓冲区间，配合切换延迟，经过树荫或随手遮到传感器不会来回闪切。
- **省电机制**：锁屏或息屏时停止采样，解锁恢复；支持单独设置低电量模式下的采样策略。
- **不与手动操作打架**：从控制中心或设置手动切换外观后自动暂停接管，直到下次解锁或手动点恢复。

安装后也可从 **设置 → SenseDark** 快速跳转到显示设置或切换界面语言。

### 兼容与安装

- **环境**：iOS 15.0 – 17.x，`roothide` 与 `rootless`（已在 iOS 17.2 roothide 真机实测，`rootless` 提供完整构建）。
- **依赖**：`mobilesubstrate`（ElleKit）、`preferenceloader`。
- **安装**：在 Sileo 或 Zebra 添加 `https://repo.rusti.cc/ios/`，按越狱类型安装 `SenseDark (roothide)` 或 `SenseDark (rootless)`；也可从 Releases 下载 `.deb` 手动安装。

### 致谢

传感器订阅与外观切换思路参考 [skittyblock/LightsOut](https://github.com/skittyblock/LightsOut)（GPLv3）；原生选项页集成、防抖、低电量策略、多语言与 roothide 适配均为独立实现。

---

<a id="english"></a>

# English

[Screenshots](#截图--screenshots)

Walk into a dim room at noon and get blinded by Light Mode, or lie in bed before sunset waiting for the schedule to kick in?

**SenseDark** uses your iPhone's ambient light sensor to switch iOS Light and Dark appearance based on real lighting—Light in bright rooms, Dark in dim ones, instead of relying on sunset or fixed clocks.

### Highlights

- **Native Settings Integration**: Adds **Ambient Light** as a third choice inside **Settings → Display & Brightness → Automatic → Options**, expanding controls and live lux readout in place while keeping the stock *Automatic* switch and Control Center toggle working normally.
- **No Flickering**: Separate light and dark thresholds with a buffer zone and switch delay prevent rapid flipping near boundary light or brief shadows.
- **Battery Friendly**: Stops polling while locked or screen-off, resumes on unlock, and offers configurable Low Power Mode behavior.
- **Respects Manual Toggles**: Switching Light or Dark yourself pauses SenseDark until the next unlock or until you tap Resume.

A compact **Settings → SenseDark** pane also offers a shortcut to Display & Brightness and an in-app language picker.

### Compatibility & Install

- **Environment**: iOS 15.0 – 17.x on `roothide` and `rootless` (tested on iOS 17.2 roothide; full `rootless` package provided).
- **Dependencies**: `mobilesubstrate` (ElleKit), `preferenceloader`.
- **Install**: Add `https://repo.rusti.cc/ios/` in Sileo or Zebra and install `SenseDark (roothide)` or `SenseDark (rootless)`, or install a `.deb` from Releases.

### Credits

Sensor subscription and appearance switching inspired by [skittyblock/LightsOut](https://github.com/skittyblock/LightsOut) (GPLv3); native Options integration, debounce, Low Power Mode handling, localization, and roothide support are written from scratch.

---

## 构建 / Build

使用 [theos-roothide](https://github.com/roothide/theos) 编译，切换 scheme 前先执行 `make clean`：

```bash
# roothide
THEOS=~/theos-roothide make clean package THEOS_PACKAGE_SCHEME=roothide FINALPACKAGE=1

# rootless
THEOS=~/theos-roothide make clean package THEOS_PACKAGE_SCHEME=rootless FINALPACKAGE=1
```

## 截图 / Screenshots

<p><img src="docs/screenshot-1.png" width="340" alt="Settings Display and Brightness Options with Ambient Light selected"> <img src="docs/screenshot-2.png" width="340" alt="Threshold sliders, switch delay, sampling interval, and Low Power policy"></p>

## 反馈 / Support

- [starmoordev@gmail.com](mailto:starmoordev@gmail.com)
