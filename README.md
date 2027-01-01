# Mac Haptics Station

Mac Haptics Station 是一款面向 **Apple Silicon Mac** 的原生手柄振动应用。它把振动引擎安装、手柄管理和游戏启动放在同一个窗口里，方便在 Mac 上用手柄玩游戏时获得音频驱动的触觉反馈。

适合已经在用、或准备在 Mac 上使用手柄的玩家。飞智手柄用户通常会选择官方 **飞智 X-Haptics** 引擎；也可以同时安装本应用自带的 **强化引擎**，用游戏音频分析做补充。两套引擎可以按需多选，不必二选一。

当前公开版本是 [v0.4.0](https://github.com/Dduckeded/MacHapticsStation/releases/tag/v0.4.0)（2026-12-31）。本项目独立于较早的 FlydigiLoopback：使用自己的安装目录，不读取、不修改已有的 FlydigiLoopback 安装。

## 下载

从 GitHub Releases 下载最新安装包：

**[MacHapticsStation-0.4.0.zip](https://github.com/Dduckeded/MacHapticsStation/releases/download/v0.4.0/MacHapticsStation-0.4.0.zip)**

- 发布页：[v0.4.0](https://github.com/Dduckeded/MacHapticsStation/releases/tag/v0.4.0)
- SHA256：`1bb7c0effd43c2d3de61be33f8d8b7435b4adefe539f1249f195c403d7f6f036`

解压后，把 `Mac Haptics Station.app` 拖进「应用程序」文件夹即可。普通用户不需要安装编译工具，也不需要单独下载 Wine。

本应用目前使用临时签名（ad-hoc）。第一次打开时，macOS 门禁（Gatekeeper）可能会拦截。若出现这种情况，请打开 **系统设置 → 隐私与安全性**，选择 **仍要打开**。

## 系统要求

- Apple Silicon（arm64）Mac
- macOS 14.2 或更高版本（音频采集使用 Core Audio Process Tap，需要 14.2+）
- 安装飞智 X-Haptics 时需要 **Rosetta 2**。向导会检查；若尚未安装，会尝试通过系统软件更新安装
- 飞智引擎安装过程需要能访问飞智官方下载地址

Intel Mac 不在支持范围内。

## 安装与首次使用

1. 打开应用。若尚未完成首次配置，会进入安装向导。
2. 欢迎页点击 **安装引擎**。
3. 选择要安装的引擎，可多选：
   - **使用飞智 X-Haptics 引擎**：飞智官方音频振动方案，推荐使用飞智手柄时选择
   - **使用强化引擎**：通过解包游戏获得更准确的震动反馈，支持的游戏少
4. 点击 **安装**，等待进度完成。安装飞智引擎时，如出现官方安装窗口，请按窗口提示继续。
5. 完成后进入 **所有准备已完成**。若有未选用引擎留下的安装包，向导会询问是否删除以释放空间。应用包内部自带的组件会保留。
6. 点击 **开始使用**，进入主界面。手柄在首次配置完成后再添加。

飞智引擎安装成功后，向导使用的临时目录 `.install-work` 会被删除。

## 日常使用

完成首次配置后，主界面是四宫格：

| 位置 | 入口 | 作用 |
| --- | --- | --- |
| 左上 | **选择手柄** | 检测并保存手柄。支持 USB、2.4G 接收器和蓝牙。已添加的手柄会保存在本机，下次打开仍在。 |
| 右上 | **飞智震动引擎设置** | 查看飞智引擎是否在运行，启动或停止引擎，切换官方/自定义预设，调节实时音频触觉、握把、扳机、人声抑制和自动休眠（含等待时间）。 |
| 左下 | **强化引擎** | 选择预设和解包方案，可选做游戏音频离线分析，生成该游戏的适配档案。 |
| 右下 | **启动游戏** | 扫描本机游戏、手动添加未识别到的游戏，并按游戏选择虚拟手柄类型后启动。 |

建议流程：

1. 连接手柄，在 **选择手柄** 中加入。
2. 若已安装飞智引擎，到 **飞智震动引擎设置** 中启动引擎。应用启动时如果检测到飞智引擎已安装，会在后台预热 Wine（`wineserver -p`），以缩短随后启动引擎的等待。
3. 若已安装强化引擎，可在 **强化引擎** 中选择游戏并分析。分析成功后，到 **启动游戏** 再扫描一次，该游戏会显示「强化引擎 ✓」。
4. 在 **启动游戏** 中扫描或手动添加游戏，按需选择输入后端，然后启动。

### 启动游戏

启动页会列出可启动的 macOS 游戏应用。扫描不到时，可用 **添加游戏…** 手动选择 `.app` 或安装文件夹。

每款游戏可以单独选择虚拟手柄类型，默认是 **自动**（启动时检测较合适的类型）。也可以指定 Steam/SDL、通用 HID、Apple Game Controller、较旧的 Unity、DualSense，或选择 **关闭**（不注入虚拟手柄）。

飞智引擎在列表中用三种标记表示：

- **✓** 专项优化：飞智官方为该游戏提供了专项震动方案
- **◐** 通用模式可用：没有专项优化，但仍可走通用音频震动
- **✗** 不可用：飞智引擎未安装或驱动不完整

「强化引擎 ✓ / ✗」只表示该游戏是否已经生成强化引擎适配档案。

虚拟手柄依赖本机的 [OpenJoystickDriver](https://gitlab.com/xte/openjoystickdriver/OpenJoystickDriver)。应用内附带 0.9.3。若本机还没有安装 OpenJoystickDriver，扫描游戏或启动需要虚拟手柄的游戏时，会用随附安装包自动安装到「应用程序」并启动其服务；若已安装但版本低于 0.9.3，扫描游戏时会升级。已安装相同或更新版本时不会重装。安装或升级失败时，游戏仍可打开，但不会注入虚拟手柄。虚拟手柄本身走用户空间；只有在需要 Xbox USB 扩展时，才可能要在系统设置中批准 OpenJoystickDriver 的系统扩展。

## 两套引擎

### 飞智 X-Haptics

这是飞智官方的音频振动方案，在本应用自己的 Wine 环境中运行，与 FlydigiLoopback 的安装目录分开。

- 使用应用内附带的精简 **Wine Staging 11.20**，安装时解包到本机，正常路径不需要再下载 Wine
- 安装时从飞智官方 CDN 下载 **Flydigi Engine 5.0.2.12**，本仓库和安装包都不分发飞智官方程序
- 通过 Process Tap 采集正在播放的声音，不打开麦克风
- 使用 xinput-bridge，把手柄输入接到 Wine 中的引擎
- 安装时会给 Wine 的 `winebus` 打补丁，使 HID 厂商自定义页（usage page ≥ `0xFF00`）上的接口也能被 Wine 看到。该补丁按 usage page 判断，不限定飞智手柄
- 引擎安装在 `~/Library/Application Support/MacHapticsStation/Engine/`

飞智引擎通过本机端口 `18757` 通信。若 FlydigiLoopback 或其他飞智引擎实例已经占用该端口，需要先停止对方，本应用的飞智引擎才能启动。两套安装可以同时留在电脑上。

向导文案写明：推荐在使用飞智手柄时选择此引擎。官方引擎具体支持哪些手柄，以飞智引擎自身行为为准。

### 强化引擎

强化引擎是本应用自研的方案，向导中的说明是：**通过解包游戏获得更准确的震动反馈，支持的游戏少**。请按这个预期来选择，不要把它理解成「所有游戏都能获得更准的震动」。

它包含两部分：

1. **实时管线**：用 Process Tap 采集游戏或系统正在播放的声音，做实时分析后再输出震动。
2. **可选的离线分析**：在「强化引擎」页选择游戏，按路径、音效库和可解码音频生成适配档案，用来提高分类准确度。实时振动并不以解包成功为前提；解包是增强项。

v0.4.0 的离线分析可以：

- 用文件路径辅助分类（例如保留 `music/` 这类目录信息）
- 解析 Minecraft 的资源索引，还原哈希命名音频的原始名称
- 解开 Control 使用的 Northlight `.rmdp` 包
- 从 Wwise 音效库的 DIDX/DATA 中提取内嵌媒体
- 对重复分析使用增量缓存，只处理有变化的文件

请同时了解这些限制：

- 很多游戏把音频装在当前引擎无法完整解开或解码的容器里，因此真正能分析好的游戏数量有限。
- **Wwise Vorbis WEM（格式标记 `0xFFFF`）目前不能解码。** 现代 Wwise 游戏常用这种格式，例如 Control 中的 `.wem`。分析时这些文件会被跳过。
- **不会解开 UnityFS 或 romfs。** 音频如果只存在于这类包里，离线分析找不到它们。
- 随附的精简 ffmpeg 主要用于 Ogg/Vorbis 和 FLAC；普通 PCM 类 WEM 只能尽力尝试。
- 当前实时震动输出按飞智手柄协议发送。没有可用的飞智手柄时，实时管线不会改去驱动其他品牌手柄的通用震动。
- 当前主界面提供的是强化引擎的设置和离线分析。启动游戏时，启动器不会自动打开强化引擎的实时振动。

因此：想尽快在飞智手柄上获得可用的音频振动，优先安装并启动 **飞智 X-Haptics**。强化引擎适合愿意为少数能解包、能解码的游戏额外做分析的用户。

## 应用里有什么，安装时还要下载什么

v0.4.0 安装包内已包含：

- 精简后的 Wine Staging 11.20
- OpenJoystickDriver 0.9.3
- 强化引擎离线分析用的精简 LGPL ffmpeg
- 飞智引擎所需的桥接文件（含 xinput-bridge 和 winebus 补丁脚本）

安装飞智引擎时仍会下载：

- 飞智官方引擎安装程序 `Flydigi-Engine-5.0.2.12-x64-setup.exe`（来自飞智官方 CDN）

开发用的源码构建如果缺少 Wine 组件，安装程序可能改为从网络获取 Wine。正式发布的 `.app` 已带有 Wine，一般用户走解包路径。

## 权限与隐私

应用按功能在本机工作，不会为了振动去上传你的游戏库。可能出现的系统权限如下：

- **音频采集**：飞智引擎和强化引擎都通过 Process Tap 听取正在播放的声音，以便按音频产生振动。系统可能询问音频捕捉权限。该路径不打开麦克风。
- **手柄 HID**：选择手柄、读取手柄状态以及向飞智手柄发送震动时，需要访问手柄 HID 设备。若系统拦截，请检查「输入监控」等相关权限。
- **OpenJoystickDriver 系统扩展**：仅在使用其可选的 Xbox USB 扩展时，才可能需要在 **系统设置 → 通用 → 登录项与扩展**（或 **隐私与安全性 → 系统扩展**）中批准。
- **网络**：安装飞智引擎时下载官方安装程序。安装或升级 OpenJoystickDriver 时，应用会先查看是否有比随附版本更新的 0.9.x 版本；没有网络时使用随附的 0.9.3。

配置、已添加的手柄、强化引擎档案和分析缓存在：

`~/Library/Application Support/MacHapticsStation/`

## 许可证与第三方组件

本项目原创代码、脚本与文档以 **CC BY-NC 4.0**（Creative Commons Attribution-NonCommercial 4.0 International）许可发布，详见 [LICENSE](LICENSE)。允许转载和修改，须署名，禁止商业使用。

第三方组件不受上述许可覆盖：

| 组件 | 许可与分发方式 |
| --- | --- |
| Wine Staging 11.20 | LGPL。随应用附带精简后的运行文件。 |
| 精简 ffmpeg | LGPL-2.1-or-later。构建说明见 [docs/NOTICE-ffmpeg.md](docs/NOTICE-ffmpeg.md)。 |
| OpenJoystickDriver 0.9.3 | MIT（上游同时提供 Apache-2.0 选项）。许可见 [Vendor/OJD/LICENSE-MIT](Vendor/OJD/LICENSE-MIT)。 |
| 飞智官方引擎 | 专有软件。安装时从飞智官方来源下载，不包含在本仓库或本应用安装包中，也不得随本项目再分发。 |
| 从 FlydigiLoopback 沿用的桥接代码 | 同为 CC BY-NC 4.0，见 [NativeBridge/LICENSE](NativeBridge/LICENSE)。 |

「飞智」、Flydigi、X-Haptics 等名称与商标归其各自所有者。本项目是第三方独立项目，与飞智没有隶属、授权或背书关系。

## 开发者

终端用户请直接下载 Releases 中的 `.app`。从源码构建：

```zsh
zsh build.sh
```

默认产物为 `/Applications/Mac Haptics Station.app`。构建使用 Apple clang，目标为 arm64 / macOS 14.2，并用 Swift 编译应用本身。链接 Windows XInput DLL 需要 LLD（`brew install lld`）。

- 桥接模块说明：[NativeBridge/README.md](NativeBridge/README.md)
- Wine `winebus` 厂商 HID 补丁：[NativeBridge/winebus-patch/README.md](NativeBridge/winebus-patch/README.md)
- ffmpeg 能力与 LGPL 说明：[docs/NOTICE-ffmpeg.md](docs/NOTICE-ffmpeg.md)
- OpenJoystickDriver 接入说明：[docs/ojd-port-notes.md](docs/ojd-port-notes.md)

精简 Wine 压缩包超过 Git 单文件限制，不进入仓库；正式构建会把它放进 `.app`。
