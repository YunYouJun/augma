# Augma macOS 云乐坊待办 — 图片快捷粘贴与 COS 隔离直传方案

## 1. 目标与边界

为 `apps/mac` 中的云乐坊待办（`yunle-todos`）补齐**图片附件快捷粘贴（`⌘V`）、拖拽/选图上传、本地加密验签缓存、缩略图/灯箱/Quick Look 原生预览与云端删除**能力，并通过 **独立私有 COS 存储桶 + 后端预签名直传** 契约与 `todo-api.yunle.fun` 对接。

### 核心设计原则
1. **COS 隔离与源站约束**：待办图片常包含工作截图、单据与个人隐私，必须与任何公有读静态资源/头像桶隔离；对象键（`objectKey`）完全由服务端生成并校验权限，客户端不可指定路径。客户端对预签名 URL 强制校验证书协议（仅 HTTPS 且默认端口）、过期时间与精确固定域名白名单（生产环境仅放行精确锁定的 `todo-attachments.yunle.fun` / `todo-files.yunle.fun` / `cos-todo.yunle.fun` 或精确配置含 `<appid>` 的唯一桶域名，绝不使用宽泛桶名前缀通配），拒绝任意外域重定向。
2. **令牌零泄露**：预签名 `PUT` 上传与 `GET` 下载均使用无 Cookie、无重定向的独立 `objectTransport`，绝不携带云乐坊 `Authorization: Bearer` 请求头，且严格白名单过滤预签名返回头（禁止 `x-cos-acl`/`x-cos-grant-*` 等权限变更头）。
3. **端到端完整性校验**：客户端在上传前计算 `sha256`、`size`、宽高与规范化编码；同步元数据、下载字节与本地缓存读取均强制校验字节数、SHA-256 与图片头格式，任一缺失或不一致均 fail-closed 拒绝。
4. **本地加密持久化缓存**：磁盘缓存按账号隔离并使用 Keychain 托管的每账号 256-bit 密钥做 CryptoKit AES-GCM 加密落盘，退出登录或切换账号时彻底清除对应账号缓存目录与密钥。
5. **不破坏文本粘贴与编辑**：窗口级 `⌘V` 监听仅在选中待办且无模态弹窗时激活（屏蔽长按重复按键）；焦点在搜索框时不拦截；焦点在文本编辑框（标题/备注/子步骤）且剪贴板含任何文本/富文本表示时放行原生文本粘贴，仅当剪贴板为纯图片时接管为图片附件上传。

---

## 2. 腾讯云 COS 隔离存储架构

### 2.1 存储桶隔离（推荐）
- **独立私有读写 Bucket**：例如 `yunle-todo-attachments-<appid>`（禁止任何 `public-read` 策略或匿名访问）。
- **对象键结构**（服务端全权生成）：
  ```text
  todo/{sha256(uid)}/{taskId}/{attachmentId}.{ext}
  ```
  其中 `ext` 仅允许服务端从已校验 `contentType` 映射（`png` / `jpg` / `webp` / `heic` / `gif`），不使用用户原始文件名拼接路径。
- **最小权限 CAM 子账号 / STS 策略**：仅授予 `todo-api` 服务对 `yunle-todo-attachments-<appid>`（或 `todo/*` 前缀）的 `PutObject`、`HeadObject`、`GetObject`、`DeleteObject` 权限。
- **生命周期治理**：
  - 未 `commit` 的预签名直传孤儿对象（或 `staging` 标记/未关联 DB 记录）由后台定时任务或 COS 生命周期规则（例如 24 小时）自动清理。
  - 删除附件或删除待办时，服务端同步或异步清理对应 COS 对象。
- **CORS 配置**（若未来 Web 端 `todo.yunle.fun` 复用同套直传接口）：仅放行 `https://todo.yunle.fun` 来源的 `PUT`、`GET`、`HEAD`。

---

## 3. 后端 REST 接口契约（`todo-api.yunle.fun`）

### 3.1 公共约定
- **鉴权与主体校验**：沿用现有 OAuth2 `Authorization: Bearer <accessToken>`（scope 沿用 `todos:read todos:write`，无需新增 scope）；所有 API 响应须返回 `Yunle-Todo-Subject: <uid>` 响应头供客户端核验主体一致性。
- **任务附件元数据（随 `v1/todos/sync` 下发）**：保存在 `task.value["attachments"]` JSON 数组中，仅存轻量元数据（不存二进制）：
  ```json
  [
    {
      "id": "att_01j...",
      "name": "pasted-20261207-141000.png",
      "contentType": "image/png",
      "size": 128430,
      "sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
      "width": 1200,
      "height": 800,
      "createdAt": "2026-12-07T06:10:00Z"
    }
  ]
  ```
- **服务端限制建议**：
  - 允许 `contentType`：`image/png`、`image/jpeg`、`image/webp`、`image/heic`、`image/gif`
  - 单张上传上限：`10 MiB`（`10 * 1024 * 1024` bytes）
  - 单条待办附件上限：`20` 个
  - 图片宽高上限：`16384 × 16384` px

### 3.2 接口明细

1. **申请预签名上传 URL**
   - `POST /v1/todos/tasks/{taskId}/attachments/presign`
   - 请求体：
     ```json
     {
       "mutationId": "550e8400-e29b-41d4-a716-446655440000",
       "filename": "pasted-20261207-141000.png",
       "contentType": "image/png",
       "size": 128430,
       "sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
       "width": 1200,
       "height": 800
     }
     ```
   - 响应体（`200`）：
     ```json
     {
       "attachmentId": "att_01j...",
       "uploadUrl": "https://todo-attachments.yunle.fun/...",
       "method": "PUT",
       "headers": {
         "Content-Type": "image/png",
         "Content-Length": "128430"
       },
       "expiresAt": "2026-12-07T06:15:00Z"
     }
     ```
   - 服务端签名应锁定 `Content-Type` 与 `Content-Length`；校验 `taskId` 归属当前用户、未删除且当前附件数量未超上限。

2. **客户端直传 COS**
   - 客户端直接向 `uploadUrl` 发起 `PUT` 请求，请求体为图片原始字节，仅附带白名单允许的 COS 请求头（`Content-Type`、`Content-Length`、`Content-MD5`、`Cache-Control`、`Content-Disposition`、`x-cos-security-token`、`x-cos-storage-class`、`x-cos-content-sha256`、`x-cos-server-side-encryption`），**不携带** `Authorization: Bearer`。

3. **确认上传并原子关联任务（Commit）**
   - `POST /v1/todos/tasks/{taskId}/attachments/{attachmentId}/commit`
   - 请求体：`{ "mutationId": "550e8400-e29b-41d4-a716-446655440000" }`
   - 服务端执行：校验 `attachmentId` 归属当前用户与任务 → 向 COS `HEAD` 校验对象存在且 `Content-Length == size` → 以 `mutationId` 做幂等保证，原子更新 `task.value["attachments"]` 并递增 `task.version`。
   - 响应体（`200`）：
     ```json
     {
       "attachment": {
         "id": "att_01j...",
         "name": "pasted-20261207-141000.png",
         "contentType": "image/png",
         "size": 128430,
         "sha256": "...",
         "width": 1200,
         "height": 800,
         "createdAt": "2026-12-07T06:10:02Z"
       },
       "record": {
         "id": "...",
         "kind": "task",
         "version": 4,
         "deletedAt": null,
         "value": { "...": "..." }
       }
     }
     ```

4. **获取私有下载签名 URL**
   - `GET /v1/todos/attachments/{attachmentId}/download-url`
   - 响应体（`200`）：
     ```json
     {
       "url": "https://todo-attachments.yunle.fun/...",
       "expiresAt": "2026-12-07T06:15:00Z"
     }
     ```
   - 采用 JSON 返回预签名 URL（而非 `302` 重定向），避免客户端禁用重定向策略冲突并确保 `Authorization` 绝不外泄。

5. **删除附件**
   - `DELETE /v1/todos/tasks/{taskId}/attachments/{attachmentId}`
   - 服务端从 `task.value["attachments"]` 原子移除该附件并递增 `version`，同时清理 COS 对象。
   - 响应体（`200`）：`{ "record": { ... } }`

### 3.3 约定错误码
| HTTP | `error` 错误码 | 含义 |
|---|---|---|
| `404` / `501` | `attachments_unavailable` / `not_implemented` | 后端尚未上线附件接口 |
| `413` | `attachment_too_large` | 单张图片超过上传大小上限 |
| `415` | `unsupported_media_type` | 不支持的图片格式 |
| `409` | `attachment_limit_exceeded` | 单条待办附件数量达到上限 |
| `409` | `upload_incomplete` | COS 对象尚未上传完成或大小校验不匹配 |
| `402` | `quota_exceeded` | 账号附件存储空间已满 |

---

## 4. macOS 客户端实现结构

1. **`TodoAttachmentTransfer.swift`**：
   - `TodoCloudAttachment`：解析与校验云端附件元数据、文件名路径清洗、MIME/UTType 解析。
   - `TodoImagePreparer`：主线程从 `NSPasteboard` 提取原始图片字节或本地图片 URL（`TodoClipboardRawInput`），后台线程使用 `ImageIO` 校验边界（`<= 16384 px`、`<= 32 MiB`）、处理 EXIF 方向；PNG/JPEG/WebP/HEIC/GIF 且 `<= 10 MiB` 无损透传，macOS 剪贴板 TIFF 或超限大图按透明通道自动重编码为 PNG/阶梯压缩 JPEG 并计算 SHA-256。
   - `TodoAttachmentDiskCache`：按账号哈希分目录（`todo-attachments/<sha256(uid)>/`，权限 `0o700`）持久化已校验字节，单账号上限 `256 MiB` LRU 淘汰，读取时强校验长度与 SHA-256。
2. **`YunleTodoClient.swift`**：
   - 增设独立 `objectTransport` 与有界流式 `objectStreamTransport`（PUT 响应体零缓冲丢弃，GET 响应体按 `maxBytes` 强截断），新增 `presignAttachmentUpload`、`uploadObject`、`commitAttachmentUpload`、`presignAttachmentDownload`、`downloadObject`、`deleteAttachment`，并对预签名 URL（仅 HTTPS 443、无内嵌凭据、精确白名单主机）与 COS 请求头严格白名单过滤。
3. **`TodoAttachmentPreviewer.swift`**：
   - 将 `TodoAttachmentItem` 统一为 `.migration(YunleMigrationFile)` 与 `.cloud(TodoCloudAttachment)` 双源模型，复用既有 `ImageIO` 后台降采样缩略图缓存、零落盘内置灯箱（`TodoImageLightboxView`）与临时 `0o700` 会话级 Quick Look 预览。
4. **`YunleTodoStore.swift`**：
   - 上传前若目标待办尚有未排空的本地创建/编辑队列，先等待队列排空再 `presign`/`commit`；提交成功后立即将已校验字节写入本地磁盘缓存，缩略图即时呈现。
   - 上传状态（`.uploading` / `.failed(message)`）支持失败重试与移除；下载支持同附件请求去重；登出/切号清理内存任务与账户本地缓存目录。
5. **`TodoImagePasteMonitor.swift` + `TodoInspectorView.swift` + `YunleTodoView.swift`**：
   - 窗口级 `NSEvent` 本地按键监听精确响应 `⌘V`；详情栏附件卡片常驻展示（无附件时显示轻量粘贴/拖拽提示条），支持 `粘贴图片` 按钮、`添加图片…` 文件选择器、拖拽图片文件/数据、右键/悬停删除云端附件与失败重试。
