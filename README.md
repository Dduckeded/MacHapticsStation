# Mac Haptics Station

原生 macOS 手柄振动 / 触觉软件（Swift + SwiftUI），为 Mac 上的手柄提供统一的振动体验。

## 功能

- **首次使用向导**（四级流程）
  1. 欢迎页 / 安装引擎
  2. 引擎选择：**飞智 X-Haptics 引擎** 或 **自研自适应引擎**（可多选）
  3. 安装进度
  4. 完成
- **手柄检测**：IOKit HID + GameController 双通道识别，支持有线 USB、2.4G 接收器与蓝牙
- **手柄持久化管理**：已添加的手柄保存在本地，重启后自动恢复（手柄添加在首次配置完成后进行）
- **自研自适应引擎**：离线「游戏适配 Profile」构建（解析 Wwise / FMOD 事件名 + 声学特征训练）+ 实时管线（Process Tap 采音 → 29 维特征 → kNN 分类 → 振动输出）

## 系统要求

- Apple Silicon（arm64）
- macOS 14.2 或更高版本（自研引擎的 Process Tap 采音依赖 14.2+）

## 构建

```zsh
zsh build.sh
```

构建产物为 `/Applications/Mac Haptics Station.app`。

## 关于引擎

- **飞智 X-Haptics 引擎**：依赖本机已安装的 **FlydigiLoopback** 飞智驱动。飞智官方引擎不可再分发，需自行下载并通过 FlydigiLoopback 安装器安装；本仓库不包含任何飞智二进制文件。
- **自研自适应引擎**：目前为占位实现，正在开发中。

## 许可证

本项目原创代码、脚本与文档以 **CC BY-NC 4.0**（Creative Commons Attribution-NonCommercial 4.0 International）许可发布，与 FlydigiLoopback 项目保持一致，详见 [LICENSE](LICENSE)。

## 免责声明

本项目为第三方独立项目，与飞智（Flydigi）无任何隶属、授权或背书关系。本项目不分发任何飞智官方二进制文件；"飞智"、"Flydigi"、"X-Haptics" 等名称与商标归其各自所有者所有。
