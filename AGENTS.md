# Orca Agent Notch 协作说明

## 安全改动约束（safe-change）
- 档位：S（单机桌面挂件，复用核心路径回归安全网）
- 测试命令：`./test.sh`（改前改后都要跑，必须全部通过；约 12 秒，含 Release 编译、23 项离线/WindowServer/FD 回归测试与 `--scan` 冒烟）
- 构建与本机特有参数：
  - 本机仅安装 CommandLineTools（无完整 Xcode / `xcodebuild`），编译必须使用 `swiftc -O main.swift -lsqlite3 -o OrcaAgentNotch`
  - 测试编译使用 `swiftc -D TESTING main.swift tests/OrcaAgentNotchTests.swift -lsqlite3`（不可加 `-parse-as-library`）
  - WindowServer 回归测试（`CGWindowListCopyWindowInfo`）需在桌面图形会话下运行
  - 重启 `/Applications/OrcaAgentNotch.app` 时，`pkill -x OrcaAgentNotch` 后须 `sleep 0.6` 再 `open`（避免 LaunchServices `-600`）
  - 推送 GitHub 需带 `https_proxy=http://127.0.0.1:7897`，且 Git 作者必须保持 `LittleTiyy <69339490+LittleTiyy@users.noreply.github.com>`（严禁泄露个人真实姓名或公司邮箱）
- 核心路径：
  - 多源会话发现与跨源去重（Orca SQLite / OpenCode SQLite / 独立 AGY、Codex、Claude + `ProcessDiscovery`）
  - 状态机与防打扰生命周期（`attention → working → done → 30m 过期/深隐`、切回宿主 App / 关闭面板消绿勾、群聊留痕去重）
  - 4 种位置几何与 WindowServer 尺寸同步（贴边/刘海/悬浮防裁切、Toast 彻底下屏防残影）
  - 群聊面板双模式（`activeOnly` + 休息区 / `chatFeed` 30 条智能滚动）、长工作区名截断、点击跳回对应客户端
  - 后台常驻稳定性（kqueue WAL 监听、睡眠唤醒重挂、扫描合并防堆积、子进程超时回收零 FD/线程泄漏）
- 已知脆弱区（改前先看回归用例，改完必跑 `./test.sh`）：
  - `NSPanel` / `NSWindow` 显隐与 `setFrame` 时序（必须保持 `animationBehavior = .none`，先 `setFrame` 再 `orderFrontRegardless` / `orderOut`）
  - `ProcessDiscovery.run` 子进程与管道管理（禁止退回 `DispatchQueue.global` + `waitUntilExit`，防止线程耗尽与 PIPE FD 泄漏）
  - 外部客户端 Schema / 时间戳提取（严禁用文件 `mtime` 或查看态 `updatedAt` 覆盖真实回合时间）
  - `SquadStateMachine` 与 `SessionListController` 的 `doneSessionIDs` / `variantOverrides` 双视图同步
  - `main.swift`（3,460 行单文件高耦合，改动前须明确影响面）
- 规则：
  - 改前先跑 `./test.sh` 确认基线全绿；基线已挂时先报告，不在坏状态上继续改
  - 修 Bug 先写复现测试（确认失败），再修至通过
  - 不为迁就代码而改删测试；仅在需求明确变化时调整并说明原因
  - 小步改动，挂了立刻回退到上一个全绿状态；交付时附实测命令与结果证据（涉及 UI 附实机窗口/像素或截图验证）
  - 改动验证通过（`./test.sh` 全绿）并完成部署后，自动 `git commit` 并带代理推送到 GitHub（保持 `LittleTiyy` 作者身份），无需再二次询问
