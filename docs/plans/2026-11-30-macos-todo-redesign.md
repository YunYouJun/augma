# Augma macOS 云乐坊待办 — macOS 26 原生体验重构与功能补齐设计方案

## 1. 目标与边界

本方案将 `apps/mac` 中的云乐坊待办窗口（`yunle-todos`）从当前的单栏列表 + `.sheet` 弹窗编辑器升级为符合 **macOS 26（Liquid Glass）Apple HIG** 的原生三栏桌面待办应用，补齐与 Microsoft To Do 日常使用差距最大的核心功能，并增加**迁移附件图片缩略图、零落盘内置灯箱与 Quick Look 原生预览**。

### 后端边界与兼容策略
- 复用现有 `todo-api.yunle.fun`（`v1/todos/sync`、`v1/todos/mutations`、`kind: list | task`、`value: [String: TodoJSON]` 透传字典）。
- 本阶段不实现需要新对象存储后端接口的「向云乐坊上传新附件」，也不强行加入依赖多用户协作/邮箱同步的「已分配给我」和「标记的电子邮件」。

## 2. Gemini 视觉与 macOS 26 原生设计规范

1. **原生优先**：使用 macOS 26 `NavigationSplitView`（两导航栏）+ `.listStyle(.sidebar)` + `.inspector(isPresented:)` + `.toolbar` + `.searchable(text:placement:.toolbar)` + `.safeAreaBar(edge:.bottom)` + `.scrollEdgeEffectStyle(.soft, for: .bottom)`，自动融入系统 Liquid Glass 材质与边缘柔和过渡，不铺自定义厚重不透明背景。
2. **语义色彩收敛（严格使用 `AugmaTokens.swift`）**：
   - 窗口主 `.tint(.augmaAccent)`；
   - `Color.augmaCyan`：完成勾选圆圈、「我的一天」太阳图标及激活态、「今天」截止日；
   - `Color.augmaAccent`：重要星标（`star.fill`）、「重要」智能视图图标；
   - `Color.augmaUpload`：「计划内」日历图标、未来日期及提醒激活态；
   - `Color.augmaCritical`：已逾期日期/分组标题、删除确认、错误提示；
   - `Color.augmaHealthy`：全部子步骤完成时的进度胶囊（如 `2/2`）。
3. **信息密度与呼吸感**：
   - 任务行采用双行紧凑排版，`.listStyle(.inset)`；次要元信息（跨清单视图的所属清单名、子步骤进度 `0/2`、语义化截止日、提醒铃铛、重复图标、备注图标、附件图标）仅在有值时渲染，字号 `.caption` + `.monospacedDigit()`。
   - 未标星任务的右侧重要星标默认隐匿（悬停或选中时温和显现），但对 VoiceOver 保持始终可达。
   - 右侧 `.inspector` 使用统一轻量分组表面、无框多行标题编辑，以及固定在底部的 `.safeAreaInset(edge: .bottom)` 创建日期与删除按钮。
4. **动效与无障碍**：
   - 严格响应 `@Environment(\.accessibilityReduceMotion)`；开启动效时使用 `Animation.augma(duration: AugmaMotion.duration)`（160 ms）。
   - 全部核心控件声明 `accessibilityIdentifier` 并通过 `scripts/generate-ax-contract.mjs` 收录到 `panel:todo` 场景。

## 3. 核心架构与数据契约

### 3.1 原生三栏布局与窗口快捷键
- 窗口默认尺寸调整为 `1020 × 660`（最小 `780 × 520`）。
- **左栏（Sidebar, 196–268 pt）**：
  - 智能视图：「我的一天」「重要」「计划内」「全部」「收件箱」。
  - 我的清单：支持可折叠分组（`DisclosureGroup`）与未分组清单，所有非零未完成项展示 `.badge(count)`。
  - 底部 `.safeAreaInset(edge: .bottom)` 提供「新建清单」与「新建分组」。
  - 支持拖拽任务到清单/「我的一天」/「重要」，以及拖拽清单进出分组。
- **中栏（Content, >= 320 pt）**：
  - `.navigationTitle` / `.navigationSubtitle` 动态显示当前视图名与日期/未完成数。
  - 工具栏包含 `.searchable`、排序与视图选项菜单、「我的一天」专属「建议」Popover、账号菜单与详情栏开关（`⌥⌘I`）。
  - 「计划内」按「已逾期（带一键全部改到今天）」「今天」「明天」「本周」「稍后」互斥分段；其他视图支持列表底部可折叠「已完成」分组。
  - 底部 `.safeAreaBar(edge: .bottom)` 挂载 Liquid Glass 行内快速新建条（`⌘N` 聚焦），支持快捷键/按钮预设截止日、提醒、重要与目标清单。
- **右栏（Inspector, 280–360 pt）**：
  - 单击任务实时展示详情并就地编辑，取代旧 `.sheet` 编辑弹窗。
  - 支持多行标题、子步骤（勾选/改名/连加/删除/上移下移/升级为独立待办）、我的一天、提醒我、截止日期、重复规则、所属清单、迁移附件预览、备注（HTML 备注先以净化纯文本展示，支持一键转为纯文本编辑）以及 locale-aware 创建日期与删除操作。
- **快捷键作用域**：`⌘N`、`⌘R`、`⌥⌘I`、`⌘1`–`⌘5` 仅绑定在 Todo 窗口内，不干扰主窗口或内置浏览器；`Space` 仅在附件获得焦点时触发预览。

### 3.2 字段级补丁队列与依赖链（Codex 评审修订）
- 将旧版单槽位 `pending: YunleTodoMutation?` 升级为 `pendingQueue: [TodoQueuedMutation]`，按账号保存在 `todo-pending/<sha256(uid)>.json`（向后兼容旧版单条 `YunleTodoMutation` 解码）。
- 每条入队操作保存结构化字段补丁 `TodoOperationKind`（`.create` / `.patch` / `.delete`）、可选依赖 `dependsOn: UUID?`，以及首次派发前冻结的 `frozenRequest: YunleTodoMutation?`。
- **并发编辑安全**：在 `serverRecords` 上叠加 `pendingQueue` 产生乐观 UI 视图 `records`。队头派发前基于最新 `serverRecords` 应用字段补丁并冻结 `frozenRequest` 写盘；网络/5xx/429 重试时重放完全相同的 `frozenRequest`（保留 `mutationId`、`version` 与 payload）；`200` 确认后更新 `serverRecords`、出队再计算下一条，彻底避免例如“标星 + 标题防抖保存”相互覆盖。
- **依赖链安全**：重复任务完成与生成下一次、新建清单与向该清单加任务、子步骤升级独立待办均在同一原子写盘中以 `dependsOn` 串联；前序遇到 `409/400/413` 失败时，级联丢弃依赖它的后续操作，防止生成孤儿或重复后继任务。遇到 `409` 时设置 `needsResync = true` 确保同步必达。
- **Quick Capture 契约**：`QuickCaptureStore` 的 `deliver(_:)` 继续沿用 bound `accountID`/`listID`/`note.id`/`mutationID`，仅在远端确认后才返回 `CaptureReceipt`；若目标清单尚在队列创建中，则先等待排空。

### 3.3 日历重复引擎（`TodoRecurrenceEngine`）
- 区分 **civil date**（`dueDateTime`）与 **instant**（`reminderDateTime`、`createdDateTime`、`completedDateTime`），兼容 Microsoft To Do 导出的无 `Z` ISO8601 + Windows 时区名（如 `China Standard Time`、`UTC` 等）。
- 在重复时区内以原始 `dayOfMonth` / `startDate` 为锚点计算 `daily`、`weekly`（含 `firstDayOfWeek` 与 `interval`）、`absoluteMonthly`（月末钳位如 1/31 → 2/28 → 3/31）、`absoluteYearly`（闰日处理）。
- 处理 `noEnd`、含端点 `endDate`、`numbered` 剩余次数消耗；提醒时间保留原相对天数偏移与本地壁钟时分（`matchingPolicy: .nextTime` 处理 DST 跳变/折叠）。
- 对 `relativeMonthly`、`relativeYearly`、未知时区或非法间隔原样保留原始 JSON 并在详情栏提示「暂不支持自动延续」。

### 3.4 共享通知路由与最近 48 条提醒调度
- 新增 `AppNotificationRouter` 统一担任 `UNUserNotificationCenterDelegate`（由 `HudAppDelegate` 强持有），按标识符前缀分派 `augma.focus.*`（`FocusNotifications`）与 `augma.todo.reminder.*`（`TodoReminderScheduler`），并监听 `.augmaAppLanguageChanged` 刷新三语通知动作标题（「标记完成」「推迟 15 分钟」「明天 09:00」）。
- `TodoReminderScheduler` 仅在权威同步数据就绪后协调，使用单串行 revision worker 按提醒时间升序调度未来最近 **48 条**待办提醒；退出登录/切号时清理该账号的 pending 与 delivered 通知；通知动作执行前校验 `accountUID`、`taskID` 与发生期 `reminderISO` 保证幂等，点击通知通过冷启动缓冲路由打开 `yunle-todos` 并定位选中目标任务。

### 3.5 迁移附件图片预览与安全性
- 迁移备份文件路径升级为 security-scoped bookmark（兼容旧纯路径回退并在失效时温和提示重选）。
- 所有预览与导出强制通过 `YunleMigrationFile.verifiedBytes()`（校验字节长度与 SHA-256），并施加防御上限（备份文件 `<= 256 MiB`、单附件 `<= 32 MiB`、图片尺寸 `<= 16384 px`、并发解码 `<= 2`）。
- 缩略图使用 `ImageIO` 后台降采样（带 EXIF 方向矫正）并缓存到按 `(accountUID, backupToken, sha256)` 隔离的 `NSCache`；内置灯箱纯内存渲染（零落盘）；Quick Look 使用 `.quickLookPreview(_:in:)`，临时文件写入 `NSTemporaryDirectory()/augma-todo-ql/<sessionUUID>/`（`0o700` + 随机文件名 + 校验扩展名），启动清理历史残留，关闭/断开/退出彻底清除。

### 3.6 清单分组与草稿退出落盘
- 本地按账号持久化规范分组表（`id`, `name`, `order`, `expanded`），并与 `list.value["group"]` 自动汇聚，保证空分组重启不丢失、重命名同步成员清单。
- 详情栏 600 ms 防抖文本草稿绑定 `(accountRevision, taskID)`，在切换选中、关闭详情栏、关闭窗口及 `HudAppDelegate.applicationShouldTerminate`（`.terminateLater`）时强制刷入持久化队列。
