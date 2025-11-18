# SenseDark

环境光 → 系统深浅色自动切换（DarkModeBuddy 的 iOS / roothide 版）。

只注入 SpringBoard：`IOHIDEventSystemClient` 订阅 ALS HID 服务（PrimaryUsagePage `0xff00` / PrimaryUsage `4`，`ReportInterval` 控采样秒数），lux 过阈值后用 UIKit 私有类 `UISUserInterfaceStyleMode setModeValue:`（1=浅 2=深）切系统外观。机制参考 skittyblock/LightsOut（GPLv3，实现全部重写，无代码复制）。

## 行为

- lux ≥ upLux（默认 50）切浅色；lux ≤ downLux（默认 40）切深色；中间为滞回区防抖
- 切换防抖（默认 2s，0=立即）：越限后需**持续满足**该秒数才真正切换，瞬时阴影/手扫过不跳
- 采样间隔（默认 3s）：ALS 读取频率（`ReportInterval`）
- 用户在 CC/设置里手动切换 → 暂停自动，下次解锁恢复（可在设置关掉）
- 灭屏/锁屏暂停采样，解锁恢复（displayStatus 通知在灭/亮屏都会触发且无方向，统一按灭处理、解锁统一恢复——自动锁屏必先锁屏，语义等价）

## 使用

- 构建：`THEOS=~/theos-roothide make package THEOS_PACKAGE_SCHEME=roothide`（Makefile 已写死 scheme）
- 部署：`scp packages/*.deb iphone:/tmp/ && ssh iphone 'sudo dpkg -i /tmp/…deb && sudo killall SpringBoard'`（先 md5 比对确认传的是新包；dpkg 装完 mtime 是 deb 打包时间不是安装时间，别拿它判断新旧）
- 设置 → SenseDark：阈值/间隔/开关热生效（darwin 通知）
- 调试：监听 `python3 -m http.server 8080`（Mac IP 变了改 Tweak.x/Prefs.m 里的 `192.168.2.22`），tag：`sd-loaded/sd-cls/sd-alssvcs/sd-lux/sd-todark/sd-tolight/sd-manual-pause/sd-display-note-stop/sd-resume`

## iOS 17.2 实测结论（2026-11）

- ALS HID 匹配 0xff00/4 在 iOS 17.2 仍可用，SB 内 dlsym `IOHIDEventSystemClient*` 即可（无需私有头/tbd）；室内暗光 lux≈11
- `UISUserInterfaceStyleMode` 仍存在，`setModeValue:` 切换系统级外观有效（写入后 `UITraitCollection` 立即可读回）
- `CBBlueLightClient`（Night Shift）类仍在，后续要联动可加

## 坑

- 设置里没有面板：Settings 需在 Bootstrap App List 开注入（和 sms-keyword-filter 共用），并装 roothide 版 PreferenceLoader
- 阈值数值感：室内夜间 ≈10 lux、白天窗边可到几百；先用 sd-lux 流观察再定阈值
