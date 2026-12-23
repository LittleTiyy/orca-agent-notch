# Orca Agent Notch

[简体中文](README.md) | [English](README_EN.md)

一个轻量级原生 macOS 桌面陪伴挂件，让你的 **Orca** 及本地 AI 编程 Agent（**AGY / Antigravity、Grok、Codex、Claude Code**）化身为灵动的柔光渐变小人，陪伴在你的 MacBook 刘海、屏幕左右边缘或自由悬浮胶囊里。

> 基于开源项目 [`realfishsam/agent-notch`](https://github.com/realfishsam/agent-notch)（MIT 协议）深度定制，新增 Orca 原生数据库监听、柔和渐变小人画风、贴边探头、自由拖动与智能提醒。

## 核心特性

- **全生态自动发现（零配置、免 API Key）**
  - **Orca 托管会话**：实时只读监听 `~/Library/Application Support/orca/agent-session-domain.db`，同时支持 **AGY（Antigravity）**、**Grok**、**Codex**、**Claude Code**，精确感知回合启停（无 30 秒延迟）与待用户决断状态。
  - **独立 Antigravity**：支持桌面客户端（`~/.gemini/antigravity`）、IDE（`antigravity-ide`）与终端 `agy`（`antigravity-cli`）。
  - **独立 Codex / Claude Code**：支持 Codex 桌面端 & CLI（`~/.codex/sessions`）与 Claude Code CLI（`~/.claude/projects`），自动去重。
- **按活跃会话组队 + 6 种柔和渐变造型**
  - 每个同时运行的会话都会分配独立造型（小云朵、五角花星、斜方圆块、四叶草、彩虹拱门、胖水滴）与柔和渐变配色，多会话自动组队排排站。
  - 状态一眼区分：**等你决断（琥珀金光晕 + `?` 徽章）** / **进行中（彩色弥散柔光 + 轻浮晃动 + 迷你终端卡）** / **刚完成（弯弯笑眼 `^ ^` + 绿勾）** / **已停止（低饱和闭眼休息）**。
- **4 种显示位置（点击顶部白色爪印图标随时切换）**
  - **屏幕左 / 右侧边缘 · 贴边探头**：平时露出 2/3 吸附在屏幕边缘，鼠标移入丝滑滑出全身并展开会话面板。
  - **刘海黑翼融合**：从 MacBook 刘海两侧自然延展纯黑圆角翼。
  - **自由悬浮 · 可直接拖动**：鼠标按住拖到屏幕任意角落，自动记住位置。
- **防打扰提醒 & 30 分钟自动隐藏**
  - 切去其他软件时，Agent 需要决断或回复完成会在小人旁弹出轻量提示气泡（点击直接切回 Orca）与可选轻提示音；人就在 Orca 窗口内时不打扰。
  - 全部空闲超过 **30 分钟** 后自动隐藏屏幕挂件，下次任意 Agent 唤醒立即出现。

## 安装使用

### 方式一：直接下载（推荐）
1. 前往 [Releases](https://github.com/LittleTiyy/orca-agent-notch/releases) 下载 `OrcaAgentNotch-v1.0.0-macos.zip` 并解压；
2. 将 `OrcaAgentNotch.app` 拖入「应用程序（`/Applications`）」双击打开；
3. 点击顶部菜单栏的白色爪印图标切换位置、开关提示音或自动隐藏。

### 方式二：源码编译（仅需 macOS 12+ 与 Command Line Tools，无需完整 Xcode）

```sh
swiftc -O main.swift -lsqlite3 -o OrcaAgentNotch
./OrcaAgentNotch &
```

调试单次扫描输出：

```sh
./OrcaAgentNotch --scan
```

### 自动化测试

每次修改代码或部署前，请先运行一键测试脚本（包含核心逻辑、SQLite/JSONL 夹具扫描、状态机生命周期、离屏渲染防裁切、WindowServer 同步回归、子进程超时/僵尸/FD 泄漏检查及 `--scan` 冒烟测试）：

```sh
./test.sh
```

## 开源协议

MIT License — 详见 [LICENSE](LICENSE)。本项目基于 [realfishsam/agent-notch](https://github.com/realfishsam/agent-notch) 二次开发。
