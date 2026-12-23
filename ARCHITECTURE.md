# SenseDark (iOS) Architecture

SenseDark（光感深色）通过 SpringBoard 订阅环境光传感器（ALS）自动切换 iOS 系统浅色/深色外观，并在原生「设置 → 显示与亮度 → 自动 → 选项」中注入第三项「根据环境光」配置面板。支持 **roothide**（主测环境 iOS 17.2）与 **rootless** 双架构。

## 1. 模块与进程定位

| 产物 / 文件 | 运行进程 | 职责 |
| :--- | :--- | :--- |
| **`SenseDark.dylib`** (`SenseDark.plist`) | `com.apple.springboard` | 核心后台守护：订阅 ALS、运行滞回/防抖/低电量/手动暂停状态机、执行外观切换、净化控制中心横幅、检查更新 |
| `Tweak.x` | SpringBoard | 纯 Hook 路由、`%ctor` 通知注册与 `libjailbreak` trustcache 自注册 |
| `SDAmbientEngine.h/.m` | SpringBoard | 偏好热重载、滞回防抖状态机、`UISUserInterfaceStyleMode` 切换、传感器生命周期收敛与按需诊断快照 |
| `SDControlCenterBanner.h/.m` | SpringBoard | `AppearanceModule.bundle` 原生文案缓存、控制中心深色横幅净化与补发 |
| `SDALSClient.h/.m` | SpringBoard | `IOHIDEventSystemClient` 动态符号（`dlsym`）封装，匹配 Apple ALS（`0xff00 / 4`） |
| `SDUpdateCheck.h/.m` | SpringBoard | 后台串行队列定期检查 apt 源 `Packages` 最新版本并上报匿名 ping |
| **`SenseDarkSettings.dylib`** (`SenseDarkSettings.plist`) | `com.apple.Preferences` | 原生「显示与亮度 → 自动 → 选项」页注入「根据环境光」第三项与内嵌配置面板 |
| `SenseDarkSettings.x` | Preferences | `DBSDeviceAppearanceScheduleController` / `DBSSettingsController` / `PSListController` 的 Hook 路由 |
| `SDPrefsStore.h/.m` | Preferences | Preferences 侧偏好读写、参数格式化、`scheduleMode` / 自动开关镜像写入与 Darwin 通知广播 |
| `SDAmbientViews.h/.m` | Preferences | `SDHysteresisBarView`（纯 CALayer 多色滞回条）与 `SDCompactSliderView`（紧凑双层滑块） |
| `SDLiveStatusMonitor.h/.m` | Preferences | 通过 `notify_get_state` 轮询 SB 实时 lux / 状态位并驱动界面刷新 |
| `SDAmbientPanel.h/.m` | Preferences | 环境光配置 Specifier 构建、动态行显隐、`SDAmbientPrefsTarget` 交互与弹窗菜单 |
| **`SenseDarkPrefs.bundle`** (`SenseDarkPrefs.m`) | `com.apple.Preferences` | 设置主列表独立入口：使用指引、一键跳转「显示与亮度」、语言切换与关于弹窗 |
| `SDLoc.h/.m` | Preferences（双产物） | 中/英/俄三语运行时切换（产物内共享唯一缓存）、语言选择 ActionSheet 与关于弹窗 |
| `SDCommon.h` | 共享（双进程） | 唯一契约源：域名、Darwin 通知名、状态位掩码、偏好键、参数范围与默认值、版本比较 |
| `SDPSSpec.h` | Preferences（双产物） | `PSSpecifier` / `PSListController` 防御式 `objc_msgSend` 封装与方法签名探测 |
| `SDLog.h` | 共享（双进程） | 编译期诊断开关 `SD_DIAG`（默认 `0` 零残留）与版本号 `SD_VERSION` |
| `tools/diag.sh` | Mac → 真机 SSH | 一键真机诊断：检查进程注入与产物、读取偏好真值、触发并输出 SB 状态机快照 |

## 2. Hook 清单

增删改任何 Hook 时**必须同步更新此表**，用于跨插件冲突排查。

### SpringBoard (`com.apple.springboard` — `SenseDark.dylib`)

| 目标类 | 方法 / 选择器 | 方式 | 用途 |
| :--- | :--- | :--- | :--- |
| `UISUserInterfaceStyleMode` | `-setModeValue:` | `%hook` | 区分自身切换与手动切换，非自身切浅/深时触发手动暂停 |
| `UISUserInterfaceStyleMode` | `-setOverride:` | `MSHookMessageEx` | 原生自动模式下拦截系统定时清空 override；放行自身/控制中心切换并触发手动暂停 |
| `CCUIAppearanceModule` | `-setSelected:` | `MSHookMessageEx`（懒加载） | 标记控制中心手动切换窗口；取消 override 无横幅时 150ms 后补发原生文案 |
| `CCUIStatusUpdate` | `+statusUpdateWithMessage:type:`（备选 `-message`） | `MSHookMessageEx`（懒加载） | 替换「7:00前保持打开 / 日出前保持打开」等定时提示为原生手动文案 |
| `CSCoverSheetViewController` | `-setAuthenticated:` | `%hook` | 解锁时清除手动暂停与灭屏标记并恢复 ALS 采样 |

### Preferences (`com.apple.Preferences` — `SenseDarkSettings.dylib`)

| 目标类 | 方法 / 选择器 | 方式 | 用途 |
| :--- | :--- | :--- | :--- |
| `PSListController` | `-loadSpecifiersFromPlistName:target:` | `MSHookMessageEx`（懒加载） | 向 `DBSDeviceAppearanceScheduleController` 的 plist 结果注入第三项 `SENSEDARK_AMBIENT` |
| `DBSDeviceAppearanceScheduleController` | `-specifiers` | `MSHookMessageEx` | `scheduleMode == 3` 时维护单选组选中态，系统重建 `_specifiers` 时补回环境光配置组 |
| `DBSDeviceAppearanceScheduleController` | `-viewWillAppear:` | `MSHookMessageEx` | 刷新语言缓存、同步单选态、收起系统自定义时段并按需展开面板 |
| `DBSDeviceAppearanceScheduleController` | `-viewWillDisappear:` | `MSHookMessageEx` / `class_addMethod` | 离页即停 `notify` 轮询定时器与低电量监听 |
| `DBSDeviceAppearanceScheduleController` | `-tableView:cellForRowAtIndexPath:` | `MSHookMessageEx` / `class_addMethod` | 环境光行交给父类 `PSListController` 渲染并配置自定义视图，维护单选勾选标记 |
| `DBSDeviceAppearanceScheduleController` | `-tableView:didSelectRowAtIndexPath:` | `MSHookMessageEx` | 拦截环境光配置行与三项单选点击，更新 `scheduleMode` 并展开/收起配置组 |
| `DBSDeviceAppearanceScheduleController` | `-tableView:heightForRowAtIndexPath:` | `MSHookMessageEx` / `class_addMethod` | 返回自定义行高（滞回条 `62pt`、紧凑滑块 `68pt`） |
| `DBSDeviceAppearanceScheduleController` | `-showScheduleSpecifiers:animated:` | `MSHookMessageEx` | `scheduleMode == 3` 时强制禁止展开系统自定义时间段 |
| `DBSSettingsController` | `-setAutomaticAppearanceEnabled:forSpecifier:` | `MSHookMessageEx`（动态 `id`/`BOOL`） | 镜像「自动」开关；关闭时置 `enabled=0`、`scheduleMode=0` |
| `DBSSettingsController` | `-getAutomaticAppearanceEnabledForSpecifier:` | `MSHookMessageEx`（动态 `id`/`BOOL`） | 静默镜像「自动」开关当前值供 SB 判定退场 |
| `DBSSettingsController` | `-_deviceAppearanceScheduleString` | `MSHookMessageEx` | `scheduleMode == 3` 时副标题显示「根据环境光」 |
| `DBSSettingsController` | `-viewWillAppear:` | `MSHookMessageEx` | 刷新语言缓存并重载「选项」行副标题 |
| `UIViewController` *(仅 `SD_DIAG=1`)* | `-viewDidAppear:` | `MSHookMessageEx` | 调试探针，发布版编译剔除 |

## 3. 数据存储与跨进程通信契约

所有常量唯一定义于 `SDCommon.h`：

- **用户偏好域**：`com.starmoor.sensedark`（`CFPreferences`，落盘路径 `/var/mobile/Library/Preferences/com.starmoor.sensedark.plist`）。
  - 核心键：`enabled`（默认 0，仅用户主动选择「根据环境光」时置 1）、`upLux`（1.0–300.0，默认 130）、`downLux`（0.0–50.0，默认 20，硬约束 `upLux - downLux >= 0.1`）、`interval`（1–15s，默认 3）、`switchDelay`（0–15s，默认 2）、`pauseOnManual`（默认 1）、`scheduleMode`（`0` 未启用 / `1` 日落 / `2` 自定义 / `3` 环境光接管；仅 `enabled && scheduleMode == 3` 时生效）、`automaticOn`（系统「自动」镜像）、`lowPowerPolicy`（`0` 保持 / `1` 降频 / `2` 暂停）、`lowPowerInterval`（10–60s，默认 30）、`language`（`system`/`zh`/`en`/`ru`）。
  - 更新检查内部键：`uc.uid`、`uc.at`、`uc.latest`（同一域内，仅后台串行队列访问）。
  - 与 Android 端（`../android/`）对齐产品语义与默认阈值，修改默认值或范围需两端同步。
- **诊断日志与快照域**：`com.starmoor.sensedark.debug`（仅 `SD_DIAG=1` 或触发按需快照时由 `cfprefsd` 异步写入）。
- **跨进程通信（Darwin Notify & State）**：
  - `com.starmoor.sensedark.prefschanged`（Preferences → SB）：偏好写入后广播，SB 后台拉取 `cfprefsd` 真值并在主线程收敛传感器状态。
  - `com.starmoor.sensedark.resume`（Preferences → SB）：点击「立即恢复」后解除手动暂停并重启采样。
  - `com.starmoor.sensedark.lux`（SB → Preferences，`notify_set_state`）：存放 `lux + 1`（`0` 表示尚未上报），Settings 侧每秒轮询，**严禁在 Settings 进程另开 ALS HID 客户端**。
  - `com.starmoor.sensedark.state`（SB → Preferences，`notify_set_state`）：3-bit 位掩码（`bit0` 手动暂停、`bit1` 低电量暂停、`bit2` 低电量降频）。
  - `com.starmoor.sensedark.diag.dump`（CLI/AI → SB）：按需触发 SB 将当前完整状态机快照、触发与切换计数（`metrics`：ALS 回调/节流/灭屏回调数、平均每分钟回调率、切深/切浅次数、传感器启停次数）与资源占用（`resources`：运行时长、RSS、CPU 时间、偏好文件体积）异步写入 `com.starmoor.sensedark.debug` 的 `~snapshot` 键（平时零 I/O）。
  - 监听系统 Darwin 通知 `com.apple.iokit.hid.displayStatus`：灭屏即停采样，解锁（`CSCoverSheetViewController -setAuthenticated:`）恢复。

## 4. 构建、部署与真机诊断

### 编译打包（在 `ios/` 目录执行）

```bash
# roothide（必须使用 theos-roothide）
THEOS=~/theos-roothide make clean package THEOS_PACKAGE_SCHEME=roothide FINALPACKAGE=1

# rootless
THEOS=~/theos-roothide make clean package THEOS_PACKAGE_SCHEME=rootless FINALPACKAGE=1
```

`Makefile` 的 `before-package::` 会自动用本机 `ldid -S` 重签全部 `.dylib` 与 `SenseDarkPrefs`（规避 Theos 默认无效签名被 AMFI 拒载），并按 scheme 改写独立 `Package` ID（`com.starmoor.sensedark.roothide` / `.rootless`）以便单 apt 源共存。

### 真机安装与 trustcache（roothide）

```bash
# 1. 上传并安装 deb（经 ../../../tools/phone-ssh.py 或 scp/ssh）
dpkg -i /tmp/com.starmoor.sensedark.roothide_*.deb

# 2. roothide 必做：换过字节的每个 Mach-O 都要手动加入 trustcache
jbctl trustcache add "$(jbroot /usr/lib/TweakInject/SenseDark.dylib)"
jbctl trustcache add "$(jbroot /usr/lib/TweakInject/SenseDarkSettings.dylib)"
jbctl trustcache add "$(jbroot /Library/PreferenceBundles/SenseDarkPrefs.bundle/SenseDarkPrefs)"

# 3. 重启目标进程
killall -9 Preferences || true
killall -9 SpringBoard
```

### 一键真机诊断

```bash
bash tools/diag.sh
```

触发 SpringBoard 输出按需快照（`~snapshot`）并检查进程注入、偏好真值、实时 lux 与状态位。

## 5. 硬红线与暗坑

1. **`%ctor` 零同步 `cfprefsd` XPC**：主线程（`%ctor`、页面生命周期、同步日志）直接触发 `cfprefsd` 同步写时，一旦 `cfprefsd` 异常会导致 SpringBoard / 设置永久白屏。启动期直读 plist 兜底，随后后台队列异步拉取 `cfprefsd` 真值覆盖；诊断写盘一律 `dispatch_async(global)` 单次同步写。
2. **原生「自动」共存机制**：系统 `UISUserInterfaceStyleMode.modeValue >= 100` 时，必须走 `setOverride:`（且先校验运行时 type encoding `{?=qq}`）而非 `setModeValue:`，否则系统会判定为手动改外观并弹回关闭「自动」开关、隐藏「选项」入口。
3. **仅 SpringBoard 订阅 ALS**：Settings 侧实时读数只能读 `SD_NOTE_LUX` 的 `notify_get_state`，绝不另建 `IOHIDEventSystemClient`（双进程抢 `ReportInterval` 会互相脱节）。
4. **选项页唯一有效插行点**：iOS 17.2 `DBSDeviceAppearanceScheduleController` 必须 hook 基类 `-[PSListController loadSpecifiersFromPlistName:target:]` 改返回值并设置 `id` 属性；环境光配置 cell 必须绕过 `DBS` 子类交给 `PSListController` 父类渲染，避免时间 picker 逻辑越界崩溃。
5. **roothide 路径与 trustcache**：App 进程无 vroot 映射，进程内禁止硬编码 `/var/jb`；`dpkg -i` 后必须对变更的 Mach-O 执行 `jbctl trustcache add`，否则 dylib 会被静默拒载而无明显报错。
6. **发版三处版本联动**：每次发版需同步更新 `control` 的 `Version`、`SDLog.h` 的 `SD_VERSION`，以及 `SDUpdateCheck.m` 的 `UC_SALT`（并同步到服务端）。
