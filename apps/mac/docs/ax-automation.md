# 无障碍（AX）自动化契约

日期：2026-12-08。状态：P1（最小暴露工具集 v1 复核）、P2（只读 `ax_snapshot`）、P3（`pnpm ax:check` 与 CI 门禁）与 P4（方案 A 按需启用的本地外部 MCP 适配器 `ExternalAXMCPServer`）均已实现并完成联调测试。本文是 `scripts/generate-ax-contract.mjs`、`apps/mac/docs/ax-contract.json`、[AXAutomationContract.swift](../Sources/AugmaDesktopDemo/Assistant/Runtime/AXAutomationContract.swift)、[ExternalAXMCPServer.swift](../Sources/AugmaDesktopDemo/Assistant/Runtime/ExternalAXMCPServer.swift) 与相关测试的说明。

## 这份契约解决什么

原生 macOS App 一直使用 SwiftUI 的 `.accessibilityIdentifier(...)`，但这些标识此前只是分散在源码里的字符串：验收时曾用原生无障碍树操作过运行中的 App（[disk-usage-acceptance.md](disk-usage-acceptance.md)），却没有一份稳定、版本化、机器可读的说明，也没有回归测试防止标识漂移。

首版把「源码里有哪些标识」收敛为契约，并明确每个标识的语义、可执行动作、读写属性、前置状态与幂等性。它是后续把 UI 动作暴露为 MCP 工具（方案 A）的前置条件：先有 interface，再暴露协议，避免写出第二份执行逻辑。

**内置工具桥与按需外部 MCP 适配器共用同一套受限能力边界。** 现有 [NativeMCPBridge.swift](../Sources/AugmaDesktopDemo/Assistant/Runtime/NativeMCPBridge.swift) 是每会话临时的 loopback 桥，向 DSH 内置助手提供 `system_summary`、`application_usage`、`open_panel` 与只读 `ax_snapshot`；面向外部 Agent 的 [ExternalAXMCPServer.swift](../Sources/AugmaDesktopDemo/Assistant/Runtime/ExternalAXMCPServer.swift) 默认关闭，需用户在「设置 → AI 助手 → 外部 Agent（本地 MCP）」手动开启，仅绑定 `127.0.0.1` 并生成每会话随机 Bearer 令牌。

## 文件

| 文件 | 角色 |
| --- | --- |
| [ax-contract.json](ax-contract.json) | 版本化的正式契约（`schemaVersion: 1`），消费者读取它 |
| [ax-identifiers.json](ax-identifiers.json) | 由源码生成的标识清单，含来源文件，便于交叉核对 |
| [generate-ax-contract.mjs](../../../scripts/generate-ax-contract.mjs) | 扫描 Swift 源码、生成清单、校验契约 |
| [AXContractTests.swift](../Tests/AugmaDesktopDemoTests/AXContractTests.swift) | Swift 侧的契约测试，独立复扫源码 |

## 契约字段

顶层：`schemaVersion`、`app`、`platform`、`identifierAttribute`（固定 `AXIdentifier`）、`description`、`reviewPolicy`、`scenes`、`roles`、`actions`、`accessLevels`、`runtimeVerification`、`elements`。

每个 `element`：

| 字段 | 含义 |
| --- | --- |
| `id` / `pattern` | 二选一。静态标识用 `id`；带动态后缀的用 `pattern`，占位符为 `{id}`，如 `project-select-{id}` |
| `role` | 期望的 AX 角色（`button`、`textField`、`popUpButton`、`progressIndicator`、`group` …） |
| `label` | 有 `.accessibilityLabel(...)` 时记录，否则为 `null` |
| `scene` | 所属窗口或面板，键必须在 `scenes` 里 |
| `actions` | 允许的动作：`press`、`setValue`、`readValue`、`select`、`focus` |
| `access` | `read` 或 `write`。含写动作的元素必须是 `write`；`read` 元素不允许写动作 |
| `preconditions` | 执行动作前必须满足的条件（如「助手不忙」「草稿非空」「用户在原生 UI 中确认」） |
| `disabledWhen` | 源码 `.disabled(...)` 里的条件表达式，若存在 |
| `idempotent` | 重复执行是否产生相同结果 |
| `reviewed` | **关键**。`true` 表示已对照 Swift 源码核对过全部字段，可作为 Agent 动作；`false` 表示由源码推导，仅保证可定位与读取 |
| `source` / `declaredVia` | 声明该标识的源码文件与方式（`.accessibilityIdentifier(...)`、`NativeOrbButton(identifier:)` 或 `ImmersiveDockView.identifier(for:)`） |
| `notes` | 边界说明；未复核条目带有统一的待复核提示 |

**条目数、场景数与复核进度以 [ax-contract.json](ax-contract.json) 为准**，本文不写死计数：契约由多个会话并行维护，硬编码数字会立刻过期。用 `node scripts/generate-ax-contract.mjs --queue` 可随时得到当前待复核清单与按风险排序的复核顺序。`reviewPolicy` 明确：**只有 `reviewed: true` 的条目可作为动作下发**；`reviewed: false` 的条目可用于按 id 定位和 `readValue`，但其 role、前置条件与副作用必须先在真实 App 中复核，不把推导结果宣称为已实测。

## 消费者如何使用

1. 读取 `ax-contract.json`，检查 `schemaVersion` 是否为 1。
2. 按 `scene` 缩小范围；用 `id` 精确匹配，或用 `pattern` 的 `{id}` 前后缀匹配具体标识（存在多个匹配时取最长字面前缀，例如 `immersive-dock-weather` 应解析为 `immersive-dock-{id}` 而不是 `immersive-{id}`）。
3. 执行动作前检查 `reviewed`、`access` 与 `preconditions`；`disabledWhen` 非空时先确认控件处于可用状态。
4. 通过 macOS 辅助功能 API（AXIdentifier / AXPress / AXSetValue 等）定位并操作；写操作沿用 App 已有的原生确认，模型不能自行生成批准。
5. 失败或取消时不宣称成功；`idempotent: false` 的动作不要因重试或会话恢复而重复执行。

## 生成与校验

```sh
node scripts/generate-ax-contract.mjs              # 校验（默认）
node scripts/generate-ax-contract.mjs --queue      # 按风险排序的待复核队列
node scripts/generate-ax-contract.mjs --bootstrap  # 从源码同步契约（合并，非破坏性）
node scripts/generate-ax-contract.mjs --write      # 刷新 ax-identifiers.json
swift test --package-path apps/mac --filter AXContractTests --disable-sandbox
```

生成器以 `apps/mac/Sources` 为唯一事实来源：提取 `.accessibilityIdentifier(...)` 的字面量、拼接前缀、`NativeOrbButton(identifier:)` 的字面量，以及 `identifier(for:)` 计算出的 Dock 模式；校验契约与清单一一对应、无重复、`source` 文件存在、枚举值合法、读写与动作一致。

**`--bootstrap` 是合并，不是重建。** 契约由多个会话并行维护：已有条目的 `scene`、`reviewed`、`notes`、前置条件与元素顺序全部原样保留；只在末尾追加源码中新出现的标识（推导为 `reviewed: false`），并移除源码中已消失的条目。顶层键与 `scenes` 顺序也保持不变；已同步时连文件都不重写。新标识出现在已有文件时，若该文件只有一个 scene 会继承它，否则回退到路径推断。

新增标识的流程：改源码 → `node scripts/generate-ax-contract.mjs --bootstrap`（先同步契约）→ `--write`（刷新清单）→ 在契约中补充语义、必要时把 `reviewed` 设为 `true` → 跑 Swift 测试。顺序不能反：`--write` 会先校验，契约里还没有新标识时会报错，这正是漂移检测在起作用。

`--queue` 只用契约已声明的字段分档（`read` → low；清理场景、需确认或带破坏性动作词 → high；其余写动作 → medium），输出复核顺序与「最小暴露工具集内的第一批候选」。它是**分诊提示，不是安全结论**：high 表示「先复核」，不等于「可安全暴露」。

已通过 `pnpm ax:check`（`node scripts/generate-ax-contract.mjs`）接入 `package.json` 的 `check:build` 与 `.github/workflows/ci.yml` 的 `mac` 任务，作为契约防漂移门禁。

## 验证边界（不要超额宣称）

- **已实测**：运行中的原生 App 曾通过原生无障碍树完成存储分析的完整走查，见 [disk-usage-acceptance.md](disk-usage-acceptance.md)。
- **单元测不读实时 AX 树**。本机探测结果：`AXIsProcessTrusted()` 为 `false`，`AXUIElementCopyAttributeValue(..., kAXWindowsAttribute, ...)` 返回 `-25208`；即使创建 `NSApplication` 与真实 `NSWindow`，`NSHostingView.accessibilityChildren()` 仍为 0。因此 `swift test` 校验的是契约与源码一致性、按 id 定位与声明状态，不是实时 AX 属性。实时 AX 断言需要受信任的辅助功能进程与运行中的 App，属于验收流程。
- **VoiceOver 实际播报未验证**。此前仅检查过 VoiceOver 使用的 AX 树名称与状态（[2026-10-26-dsh-runtime-validation.md](../../../docs/plans/2026-10-26-dsh-runtime-validation.md)），本契约的 `runtimeVerification` 明确记录 `voiceOverAnnouncementVerified: false`，测试会阻止把它改写成 `true` 而无实测记录。
- 全局快捷键使用系统热键注册，不依赖辅助功能授权；不要用 AX 权限作为快捷键可用性的前提。
- 契约只覆盖原生 macOS App。VitePress 站点与 AR 演示是标准 ARIA 语义，没有运行时 MCP / AX 自动化接口。

## 与 MCP 方案 A 的衔接（已实现）

[ExternalAXMCPServer.swift](../Sources/AugmaDesktopDemo/Assistant/Runtime/ExternalAXMCPServer.swift) 已基于本契约实现按需启用的薄适配器本地 MCP 服务：

- `tools/list` 固定提供只读 `ax_snapshot` 与 `ax_read`（后者支持对全部已声明条目（含 `reviewed: false`）执行只读定位与读取），其余写工具严格由 `reviewed: true`、位于 v1 场景白名单且通过 `AXExternalToolRegistry.v1SafeWriteKeys` 与破坏性关键词过滤的条目生成（共 28 个工具：2 个只读 + 26 个 v1 安全 UI 写动作）；
- `tools/call` 共用 `LoopbackMCPServerHost`、每会话令牌与 `AXWindowSnapshotBuilder` 实时状态校验，直接派发到当前活跃窗口的 `NativeDemoModel` / `HudAppDelegate` 动作，不另写一份执行逻辑；
- 安全边界：默认关闭、仅 loopback（`127.0.0.1`）、强制核验 `Host` 与无 `Origin`、清理/删除/文件选择器/连接测试与外部 MCP 自启停开关本身均不暴露；休眠或退出时自动停止并吊销会话令牌。

## 后续范围

第一批最小暴露工具集 v1 中，仅 `project-add-craft-hub` 因依赖外部 Craft Hub 服务与实测数据而故意保持 `reviewed: false`（不纳入写工具）。其余非 v1 场景（如 `panel:cleanup`、`panel:todo`、`immersive` 等）后续若需扩展为外部工具，仍须先在真实 App 中逐条复核并纳入白名单。完成记录见 [2026-11-05-ax-contract-followups.md](../../../docs/plans/2026-11-05-ax-contract-followups.md)。
