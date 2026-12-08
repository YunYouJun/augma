# AX 自动化契约：后续完善待办

日期：2026-12-08。状态：**P1–P4 均已完成并验证**（首次定义于 2026-11-05）。本文记录完成条件、真实验证证据及刻意保留的边界，说明见 [ax-automation.md](../../apps/mac/docs/ax-automation.md)。

## 已交付（本次不重复实施）

- [x] 版本化机器可读契约 [ax-contract.json](../../apps/mac/docs/ax-contract.json)：`schemaVersion: 1`。**条目数、场景数与复核进度以文件为准**，不在计划里写死计数——契约由多个会话并行维护，硬编码数字会立刻过期。
- [x] 源码生成器 [generate-ax-contract.mjs](../../scripts/generate-ax-contract.mjs) 与清单 [ax-identifiers.json](../../apps/mac/docs/ax-identifiers.json)；`--bootstrap` 为**合并式同步**，保留手工复核的 scene、语义与元素顺序，已同步时不重写文件；`--queue` 输出按风险排序的复核队列。
- [x] 契约测试 [AXContractTests.swift](../../apps/mac/Tests/AugmaDesktopDemoTests/AXContractTests.swift)：9 个测试；全量 `swift test --package-path apps/mac --disable-sandbox` 为 500 测试、12 skipped、0 failures。
- [x] 验证边界文档化：单元测不读实时 AX 树、VoiceOver 播报未实测、当前无对外 MCP server。

## 实施进度（P1–P4，2026-12-08 完成）

### P1：按风险分批复核 `reviewed: false`

- [x] 运行 `node scripts/generate-ax-contract.mjs --queue` 分批核对最小暴露工具集 v1（`main-window`、`panel:assistant`、`settings:assistant`、`panel:space`、`panel:browser`、`panel:project-regions`、`panel:storage-analysis`）中的全部本地可验证条目，并将语义、标签、`disabledWhen`、前置条件与幂等性同步写入 [generate-ax-contract.mjs](../../scripts/generate-ax-contract.mjs) 的 `CURATION` 与 [ax-contract.json](../../apps/mac/docs/ax-contract.json)。
- [x] 新增外部 MCP 设置控件 `assistant-external-mcp-toggle` 与 `assistant-external-mcp-copy-config` 也已同步复核并标记为 `reviewed: true`（同时显式排除在外部写工具之外）。
- [x] **外部依赖保留边界**：`project-add-craft-hub` 因依赖外部 Craft Hub 连接与项目数据，本地无实测条件，刻意保留 `reviewed: false` 并在 `notes` 写明原因，不凑数标 `true`。
- [x] `node scripts/generate-ax-contract.mjs --queue` 确认第一批建议队列仅余 `project-add-craft-hub` 1 条；`AXContractTests`（9 项）全部通过。

**完成记录**：契约当前共收录 201 条标识（覆盖 269 个 Swift 文件、26 个场景），其中 v1 最小暴露集内本地可核对条目均已复核，仅 `project-add-craft-hub` 保持 `reviewed: false`。

### P2：只读 `ax_snapshot` 原型

- [x] 新增 [AXAutomationContract.swift](../../apps/mac/Sources/AugmaDesktopDemo/Assistant/Runtime/AXAutomationContract.swift)，提供 `AXContractCatalog` 与 `AXWindowSnapshotBuilder`，从 `ax-contract.json`（优先 bundle 内副本，回退源码路径）读取契约并构建当前窗口的实时元素快照（含动态 `{id}` 展开、`enabled` 实时计算与无密钥安全 `value`）。
- [x] 在 [NativeMCPBridge.swift](../../apps/mac/Sources/AugmaDesktopDemo/Assistant/Runtime/NativeMCPBridge.swift) 的 `NativeToolScope` 上新增只读 `ax_snapshot` 工具（`readOnlyHint: true`、`openWorldHint: false`，可选 `scene` 过滤），并在 `NativeDemoModel` 与 `NativeAssistantStore` 完成窗口接线。
- [x] 在 [AssistantRuntimeTests.swift](../../apps/mac/Tests/AugmaDesktopDemoTests/AssistantRuntimeTests.swift) 的 `NativeToolBoundaryTests` 补齐测试：验证 `snapshotProvider` 缺失时仅暴露 3 个工具、注入时暴露 4 个工具，并覆盖结构化结果、未知参数拒绝、缺令牌/非法 `Origin` 403 拒绝与 `revoke()` 后拒绝。

### P3：接入持续检查

- [x] 在 `package.json` 新增 `ax:check`（`node scripts/generate-ax-contract.mjs`）并挂入 `check:build`，在 `.github/workflows/ci.yml` 的 `mac` 任务接入检查，在 `scripts/ci-changes.mjs` 将 `scripts/generate-ax-contract.mjs` 纳入 macOS 触发路径，并新增 [ax-contract.test.mjs](../../tests/release/ax-contract.test.mjs)。
- [x] 实测 `pnpm ax:check`、`pnpm test:release` 与 `pnpm check:build` 全链路通过。

### P4：方案 A —— 对外薄适配器 MCP server

- [x] 在 [NativeMCPBridge.swift](../../apps/mac/Sources/AugmaDesktopDemo/Assistant/Runtime/NativeMCPBridge.swift) 抽出可复用的 `LoopbackMCPServerHost`，统一承担 `127.0.0.1` 回环监听、每会话随机 Bearer 鉴权、`Host` / 无 `Origin` / 长度上限校验与官方 MCP SDK 传输。
- [x] 新增 [ExternalAXMCPServer.swift](../../apps/mac/Sources/AugmaDesktopDemo/Assistant/Runtime/ExternalAXMCPServer.swift)：
  - 默认关闭，在 [AssistantSettingsView.swift](../../apps/mac/Sources/AugmaDesktopDemo/Assistant/Runtime/AssistantSettingsView.swift) 提供手动启停开关与配置复制按钮（已同步三语文案），并在 [HudAppDelegate.swift](../../apps/mac/Sources/AugmaDesktopDemo/HudAppDelegate.swift) 接入活跃窗口与退出/休眠自动停止吊销。
  - `tools/list` 共暴露 28 个工具：只读 `ax_snapshot`、`ax_read`（可读取含 `reviewed: false` 在内的已声明条目），以及 26 个经过 `reviewed: true`、`v1Scenes` 与 `v1SafeWriteKeys` 白名单筛选的 UI 动作；清理、删除、文件选择器、语音录制、提交 AI 请求及 MCP 自启停开关均不暴露。
- [x] 在 [AXMCPBridgeTests.swift](../../apps/mac/Tests/AugmaDesktopDemoTests/AXMCPBridgeTests.swift) 完成 4 项集成与安全边界测试，其中 `testExternalNodeClientLiveRoundTrip` 启动真实外部 `node` 进程完成 `initialize` → `tools/list` → `ax_snapshot` → `ax_native_space_zoom_in` 往返并核验停止后拒绝连接（实测 28 个工具，单次 4 步往返约 35 ms，`AUGMA_EXTERNAL_MCP_ROUNDTRIP`）。

## 明确不做的边界

- 不把 `reviewed: false` 的推导条目自动升级为可写工具；`--queue` 的 high 档只是「先复核」，不是「可安全暴露」。
- 不用 `--bootstrap` 从零重建契约（会丢失并行会话的手工复核）；只做合并式同步。
- 不新开常驻监听端口或第二份执行逻辑；不因本待办重写扫描、清理与布局模块。
- 不把单元测改成读取实时 AX 树：需要受信任的辅助功能进程与运行中的 App，属于验收流程。
- 站点与 AR 演示无运行时 MCP / AX 自动化接口，本待办只覆盖原生 macOS App。

## 参考

- [ax-automation.md](../../apps/mac/docs/ax-automation.md)：契约字段、消费流程与验证边界
- [disk-usage-acceptance.md](../../apps/mac/docs/disk-usage-acceptance.md)：原生 AX 树操作实测证据
- [2026-10-26-dsh-runtime-validation.md](2026-10-26-dsh-runtime-validation.md)：MCP 工具边界与 VoiceOver 未实测记录
- [2026-10-26-cleanup-plugins.md](2026-10-26-cleanup-plugins.md)：「同一个 interface 再暴露为本地 MCP」的原始设计约定
