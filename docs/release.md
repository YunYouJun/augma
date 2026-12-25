# 0.2 发布与域名迁移

站点只部署到 Cloudflare Pages（`augma.yyj.moe`）；npm 包发布和旧站迁移分别处理。公开安装命令依赖 0.2.0 包发布。

## 本地与 CI

使用 Node.js 26 LTS 和 `package.json` 固定的 pnpm 版本执行以下命令。

```sh
pnpm install --frozen-lockfile
pnpm exec playwright install chromium firefox webkit
pnpm check
pnpm preview
```

`pnpm check` 覆盖生成校验、lint、类型、组件与资源生命周期、主站与 AR 构建、npm 消费、真实 Registry CLI 安装及三个浏览器。站点产物为 `apps/site/.vitepress/dist`，其中包含独立 AR 构建的 `/ar/`。

日常 CI 先由 `scripts/ci-changes.mjs` 按变更路径分流：`verify` 运行 `pnpm check:build` 与 `pnpm check:generated`，一次完成浏览器套件以外的检查与构建（Registry 消费验证仍使用 Chromium），再把同一份站点 artifact 交给并行浏览器任务；PR 仅运行 Chromium，推送到 `main` 或手动触发则运行 Chromium、Firefox、WebKit 三个并行任务（均只安装所需浏览器，Chromium 仅下载 headless shell，缓存 pnpm store，固定 2 worker 禁用重试，失败保留 trace）。涉及 Swift / macOS / 打包脚本的变更并行触发 `macos-26` 上的 `AugmaUI`、`apps/mac` 与打包检查，并由汇总任务 `CI` 统一汇报结果。本地完整验证继续使用 `pnpm check`；发布工作流的 `prepare` 任务基于已通过 `main` CI 的提交，执行 `pnpm check:build`、`pnpm check:generated` 与 Chromium 冒烟测试。

`pnpm-workspace.yaml` 保留 `trustPolicy: no-downgrade`。四个精确版本例外用于旧维护分支：semver 6.3.1、chokidar 4.0.3、undici-types 6.21.0 的 npm integrity 与重构前锁文件一致；Vite 5.4.21 是 VitePress 1 的兼容依赖，具有 provenance，但不同于新主版本的 OIDC 发布。升级时重新审查并删除失效例外。参考 [pnpm 跨维护分支的讨论](https://github.com/orgs/pnpm/discussions/11084)。

## 分支与发布顺序

- `main` 是唯一的长期分支，也是默认分支和 Cloudflare Pages 的生产分支，推送即部署。功能分支通过 PR 合入 `main`；CI 覆盖 `main` 的 push 与所有 PR。2026-10-19 起不再使用 `dev`。
- 正式发布由 `v*` 标签触发：在 `main` 上运行 `pnpm release`（bumpp）更新版本、提交 `chore: release vX.Y.Z`、打标签并推送。先发布 Core，再发布 Vue，然后验证公开安装。
- `v0.2.0` 已于 2026-10-20 发布：`augma` 与 `@augma/core` 的 0.2.0 都在 npm 上，GitHub Release 附带 macOS 安装包。详见下方「0.2.0 发布记录」。
- `v0.2.1` 于同日用 `pnpm release` 发布，两个包都经 OIDC 发布并附带 provenance，详见「0.2.1 发布记录」。
- 合并生产分支时保留发布提交历史，不使用 squash / rebase 改写已打标签的提交。

## 准备产物（不发布）

在干净、已提交的工作区执行：

```sh
pnpm check
pnpm release:pack
pnpm release:verify
```

`release-artifacts/` 包含两个 `.tgz` 和 `manifest.json`。清单记录版本、完整 Git 提交 SHA、固定包名与 SHA-512 integrity；目录被 Git 忽略。验证拒绝不同提交、修改过的 tarball、缺失包或额外文件。`release:pack` 只打包，必须先成功执行 `pnpm check`，不会发布或创建版本标签。

GitHub Actions 的 **Prepare or publish packages**（`release.yml`）在推送 `v*` 标签时自动准备并发布；手动运行默认 `publish=false`，可在 `main` 或功能分支演练。`prepare` 任务完成检查后保存 `augma-packages-…` artifact（`mac` 任务保存 `augma-macos-…`），名称包含提交 SHA、运行 ID 与尝试次数，不再额外上传未被引用的站点 artifact。准备任务不使用 npm environment 或写权限。

## npm 正式发布

版本号写在 5 个源文件里：根目录、Core、Vue 的 package.json，`scripts/catalog.mjs` 和 `packages/augma/src/index.ts`。`pnpm generate` 生成的 Skill 速查 `skills/augma/references/components.md` 与 `recipes.md` 也写有版本，并纳入 Git 与 CI 的生成检查。`bump.config.ts` 列出这 7 个文件，`pnpm release` 会一起更新；不一致时 `pnpm generate` 与 `check-release` 报错，生成检查也会失败。变更说明维护在 [CHANGELOG](../CHANGELOG.md)，bumpp 不会修改它。

发布使用 npm Trusted Publishing（OIDC），仓库不保存 npm token。发布任务申请 `id-token: write`，绑定 GitHub environment `npm`（只允许 `v*` 标签部署），要求 npm CLI 不低于 11.5.1，并附带 provenance。[npm 官方 trusted publishing 文档](https://docs.npmjs.com/trusted-publishers/) 要求在包设置中配置仓库、工作流与 environment；仓库工作流文件本身不能代替 npm 端授权。

`scripts/publish-artifacts.mjs` 在发布任何包之前，逐个查询 registry 上的同版本：

- 不存在：按 Core → Vue 顺序发布本次验证过的 tarball。
- 已存在且 integrity 与清单一致：跳过。用于重跑失败的任务，或某个包已手动首发。
- 已存在但 integrity 不同：在发布任何包之前报错。不能覆盖 npm 上已存在的版本，核查来源后改用新版本号。

### 首次发布 0.2.0

（2026-10-20 已按以下步骤完成。）发布前 `augma` 已在 npm 上（0.1.1），`@augma/core` 尚未注册。npm 通常只能为已存在的包配置 trusted publisher，所以 Core 的第一个版本由维护者手动发布，并且必须使用工作流打出的同一个 tarball：在本机重新打包可能改变压缩字节和 integrity，工作流就会拒绝跳过。若届时 npm 已支持为未注册的包预先配置 trusted publisher，直接给两个包配置后运行一次即可，跳过第 4–6 步。

1. 在 npm 创建 `augma` 组织（提供 `@augma` scope），确认自己是 `augma` 包的维护者。用 `npm whoami --registry=https://registry.npmjs.org` 验证登录；不要把 token 或验证码写入仓库。
2. 在 npmjs.com 的 `augma` 包设置中添加 Trusted Publisher：GitHub Actions，owner `YunYouJun`，仓库 `augma`，工作流 `release.yml`，environment `npm`。
3. 版本号已是 0.2.0，不需要 bumpp：在通过检查的 `main` 提交上执行 `git tag v0.2.0 && git push origin v0.2.0`。标签推送会自动运行 **Prepare or publish packages**。准备任务通过后，发布任务会因 Core 尚无授权而失败；Core 排在第一位，此时不会发布任何包。
4. 把这次运行的 `augma-packages-…` artifact 下载到该标签 checkout 的 `release-artifacts/`，运行 `pnpm release:verify`，再在本地登录后只发布 Core：`npm publish ./release-artifacts/augma-core-0.2.0.tgz --access public --registry=https://registry.npmjs.org`。这次手动发布不带 provenance。tarball 路径必须以 `./` 开头，否则 npm 会把 `release-artifacts/…` 当成 GitHub 仓库简写。
5. 等 `npm view @augma/core@0.2.0 dist.integrity --registry=https://registry.npmjs.org` 返回与 `manifest.json` 相同的值，再为 `@augma/core` 添加同样的 Trusted Publisher。
6. 回到第 3 步那次运行，选择 **Re-run failed jobs**（不要选 Re-run all jobs，以免重新打包）。发布任务复用同一个 artifact，跳过 Core，通过 OIDC 发布 `augma` 并附带 provenance，然后自动核对公开版本、`latest` 和 integrity。
7. 在干净目录用官方 registry 安装 `augma@0.2.0`、构建最小 Vue 项目，再用正式域名执行 Registry 安装验证。只有此时才能宣布公开安装可用。

### 之后的版本

两个包都配置好 trusted publisher 后：

1. 把本次变更写进 CHANGELOG 并提交到 `main`，在本地运行 `pnpm check`。
2. 在 `main` 上运行 `pnpm release` 并选择版本号。bumpp 更新 5 个版本文件，提交 `chore: release vX.Y.Z`，创建同名标签并推送。
3. 标签推送自动触发发布工作流：完整检查、打包，再通过 OIDC 依次发布 Core 和 Vue，最后核对公开版本。失败时对同一次运行选择 **Re-run failed jobs**，已发布且一致的包会被跳过。

手动运行工作流且保持 `publish=false` 时只检查和打包，可以随时演练。

### 部分发布失败

npm 发布没有跨包事务。Core 已发布而 Vue 失败时，对同一次运行选择 **Re-run failed jobs**：发布任务跳过 integrity 一致的 Core，只发布 Vue。

工作流不可用时的手动恢复：

1. 把该次运行的 artifact 下载到对应提交的 `release-artifacts/`，运行 `pnpm release:verify`，并用 `npm view <包名>@0.2.0 dist.integrity --registry=https://registry.npmjs.org` 确认已发布的包与清单一致。
2. 在本地登录后只发布尚未发布的 tarball，例如 `npm publish ./release-artifacts/augma-0.2.0.tgz --access public --registry=https://registry.npmjs.org`。本地发布不带 provenance。
3. 运行 `pnpm release:check-published`，再继续公网验收。

## macOS 客户端

发布工作流的 `mac` 任务直接在 `macos-26` runner 上运行 `node --test tests/release/*.test.mjs`、`swift test`（分别覆盖 `packages/augma-ui` 与 `apps/mac`）以及 `./script/build_and_run.sh --package`（无需安装 `pnpm` 与前端依赖），分别构建 arm64 与 x86_64 的 Release 版本，生成 `Augma-macOS-arm64.zip`、`Augma-macOS-x86_64.zip` 及各自的 `.sha256`，将这四个文件保存为 `augma-macos-…` artifact。打包时同时校验主程序与 NowPlaying 动态库只含目标架构，并验证嵌套签名。推送 `v*` 标签（或在匹配标签上手动 `publish=true`）时，`github-release` 任务在准备任务与 `mac` 任务都通过后，把四个文件附加到同名 GitHub Release：Release 不存在就创建并生成说明，已存在则覆盖同名文件。它不依赖 npm 发布任务，首次发布时 npm 失败也会照常上传。

站点三种语言的 `/download` 与 `/guide/macos` 分别提供 Apple 芯片版和 Intel 版，链接固定为 `releases/latest/download/Augma-macOS-arm64.zip` 与 `Augma-macOS-x86_64.zip`，不带版本号；首页 AR 演示区进入下载页。下载页的每种架构都有独立的 SHA-256 校验链接。首次发布分架构安装包之前，新链接会返回 404；发布新版本并确认这四个附件后再上线对应下载页。最低系统为 macOS 26。

### 正式 Bundle ID 与 Developer ID 签名公证

- macOS 正式 Bundle ID 已切换为 `fun.yunle.augma`（从旧版 `cn.yunyoujun.augma.desktop-demo` 升级时会自动迁移自有 `UserDefaults` 配置、继续沿用 `Application Support/Augma/workspace.json`，并回退读取旧版 DeepSeek 钥匙串条目）。
- 打包脚本 `script/build_and_run.sh --package` 支持 Developer ID 签名、Hardened Runtime（权限声明位于 `apps/mac/Support/Augma.entitlements`）及 Apple 公证与 ticket 装订（`notarytool` + `stapler` + `spctl`）：
  - 本机只做签名验证：`AUGMA_RELEASE_SIGN_IDENTITY='<Developer ID SHA-1>' ./script/build_and_run.sh --package arm64`
  - 本机签名并公证：额外传入 `AUGMA_NOTARIZE=1`，并使用 `AUGMA_NOTARY_PROFILE` 或 `ASC_PRIVATE_KEY_PATH` / `ASC_KEY_ID` / `ASC_ISSUER_ID`。
  - 未提供签名身份且 `AUGMA_REQUIRE_RELEASE_SIGNING=0` 时回退 ad-hoc 签名，供本地贡献者与 CI `apple-verify` 演练使用。
- 复用 YunLeFun 统一环境与 Secret 契约：通过 `ylf release bootstrap --repo YunYouJun/augma --platforms macos --prefix augma` 创建 `apple-macos`（允许 `branch=main` 及 `tag=v*`）与 `apple-verify`（无限制）两个 GitHub Environment。`apple-macos` 需配置以下 5 个必需 secrets（可选 `APPLE_TEAM_ID`，默认 `QT792GAY4C`）：
  - `APPLE_P12_BASE64`、`APPLE_P12_PASSWORD`（Developer ID Application `.p12` 证书）
  - `ASC_KEY_ID`、`ASC_ISSUER_ID`、`ASC_PRIVATE_KEY_BASE64`（App Store Connect API Key `.p8`）
- 演练与正式发布：
  - 无签名演练：`gh workflow run release.yml --ref main -f publish=false -f sign=false`（使用 `apple-verify`）。
  - 签名公证演练：`gh workflow run release.yml --ref main -f publish=false -f sign=true`（使用 `apple-macos`，不发布 npm 或 Release）。
  - 推送 `v*` 标签或手动 `publish=true` 时自动强制 `AUGMA_REQUIRE_RELEASE_SIGNING=1` 与 `AUGMA_NOTARIZE=1`。首次公证版本发布后再同步更新站点 `/guide/macos` 与 `/download` 中关于未公证首次打开的提示。

本机 `pnpm mac:run`、`pnpm mac:verify` 和 `--build` 默认只构建 arm64；Intel Mac 开发者可用 `AUGMA_BUILD_ARCH=x86_64` 覆盖。`pnpm mac:package arm64` 或 `pnpm mac:package x86_64` 可单独出包；无参数则生成两份，全部成功后移除旧的通用 ZIP。发布构建在临时目录组装 App，不覆盖日用或开发版 App，也不留下可被启动器识别的重复副本。Intel 包可在 Apple 芯片 runner 上交叉编译；签名和架构校验不能代替 Intel 真机验收。

## 站点与域名

站点只部署在 Cloudflare Pages，主站是 `https://augma.yyj.moe`，文档、展示、AI 静态入口和 `/ar/` 一起部署。canonical、sitemap、Skill、npm 包 README、macOS 客户端和生成索引都使用这个域名，来源是 `scripts/catalog.mjs` 的 `origin`。

- Pages 项目 `augma`（`augma.pages.dev`）连接 GitHub `YunYouJun/augma` 的 `main` 分支。生产和预览构建通过仓库根目录的 `.node-version` 选择 Node.js 26 LTS。若控制台设置了 `NODE_VERSION`，清除该项即可跟随仓库版本。Pages 使用 pnpm 12.5.1，运行 `pnpm build`，输出目录为 `apps/site/.vitepress/dist`。推送 `main` 即部署生产环境，PR 生成预览部署。推送后在日志中核对 Node 版本与构建状态。[Cloudflare Pages 构建镜像](https://developers.cloudflare.com/pages/configuration/build-image/)
- `augma.yyj.moe` 是 Pages 项目的 Custom Domain，`yyj.moe` zone 中的 `augma` CNAME 指向 `augma.pages.dev`。
- 2026-10-20 起不再使用 EdgeOne Pages：Augma 是业余项目，一处托管、推送即部署比国内加速更重要。代价是中国大陆访问 Cloudflare 免费计划较慢，偶尔不稳定；`*.pages.dev` 在大陆通常无法访问，对外只使用 `augma.yyj.moe`。CI 工作流仍保存站点 artifact，仅用于排查与浏览器矩阵传递。

### `augma.yunyoujun.cn` 跳转

`yunyoujun.cn` 与 `yyj.moe` 在同一个 Cloudflare 账号下，跳转全部在 Cloudflare 完成，按顺序操作以免中断：

1. 在 `yunyoujun.cn` zone 添加 Single Redirect：主机名等于 `augma.yunyoujun.cn` 时，以 301 跳转到动态表达式 `concat("https://augma.yyj.moe", http.request.uri.path)`，并保留查询字符串。路径不变，旧的 `/r/*.json` 与 `/llms.txt` 链接继续可用。
2. 把 `augma` 记录从指向 EdgeOne 的 DNS-only CNAME 改为代理的占位记录（`AAAA 100::`），删除 `_dnsauth.augma` 记录。
3. 确认跳转生效后，可选地在 EdgeOne Pages 项目 `augma`（`makers-qvfxx56v4tcl`）中解绑该域名。项目保留作备用，不再部署；DNS 已不指向 EdgeOne，保留它不影响访问。

## 旧域名

旧入口需要在仍可控制的原托管或 DNS 平台设置。映射规则：

| 旧入口 | 新入口 |
| --- | --- |
| `augma.elpsy.cn/`（旧 Client） | `https://augma.yyj.moe/ar/` |
| `docs.augma.elpsy.cn/` | `https://augma.yyj.moe/guide/` |
| `docs.augma.elpsy.cn/components/button/` 等保留组件 | 对应 `/components/button` |
| 旧 card | `/components/panel` |
| 旧 clock、menu、bottom-menu | `/showcase/` |
| 旧 color | `/design/` |
| 旧 hooks / WebXR 文档 | `/guide/ar` |
| 其余失效页面 | `/guide/migration`，避免误导为相同 API |

`docs.augma.elpsy.cn` 由 Vercel 托管（CNAME 指向 `cname.vercel-dns.com`），Vercel 生产环境随 `main` 部署。根目录 `vercel.json` 的 `redirects` 只匹配该主机名，按上表 308 跳转：0.1 的 card、clock / menu / bottom-menu、color、hooks、link-start / details 等页面映射到新入口，保留的组件页去掉末尾斜杠，其余路径原样转到 `https://augma.yyj.moe`，查询字符串保留。规则用 path-to-regexp 6 语法编写，与 Vercel 一致。

`augma.elpsy.cn` 是 Cloudflare Pages 项目 `augma` 的另一个自定义域名，[Pages 的 `_redirects` 不支持域名级匹配](https://developers.cloudflare.com/pages/configuration/redirects/)，需要在 `elpsy.cn` zone 添加 Single Redirect：主机名等于 `augma.elpsy.cn` 时，301 跳转到静态地址 `https://augma.yyj.moe/ar/`（旧 Client 只有根页面）。不要添加不带主机名条件的全站重定向，否则会影响新域名。

Vercel 仍连接此仓库，但只负责上述跳转。2026-10-20 起 `vercel.json` 跳过安装（`installCommand` 为空字符串），构建命令只输出一行说明，发布 `deploy/vercel/` 里的单个跳转页；不再构建站点，PR 预览由 Cloudflare Pages 提供。`redirects` 不依赖产物内容，`*.vercel.app` 只显示该跳转页。[Vercel 仓库配置会覆盖控制台构建设置](https://vercel.com/docs/project-configuration/vercel-json)。

## 公网验收

发布后在 `augma.yyj.moe` 检查：首页、一个组件页、`/ar/`、`/llms.txt`、`/components.json`、`/r/button.json`、Markdown 下载。验证 HTTPS、404 和移动布局；确认 `augma.yunyoujun.cn` 的任意路径都 301 到新域且路径不变；重新执行公开 npm / Registry 安装。摄像头与 immersive-ar 需要在实际支持的设备上单独记录结果。


## 2026-10-02 收尾状态

- 本地完整 `pnpm check` 通过，包括 38 项组件测试、4 项发布工具测试、72 项浏览器测试、构建、类型及包 / Registry 消费验证；远端最终提交的 CI / 准备工作流仍需记录实际结果。
- 官方 registry 的 `augma` 最新版本为 `0.1.1`；`@augma/core` 查询返回 404，0.2 尚未完成公开发布。
- 本机 npm 身份验证返回 401；首次注册及 npm trusted publisher 配置尚未确认。GitHub 当前未预设 `npm` environment。
- 主域 `components.json` 可读取但尚未包含本轮新增 API；主域与别名首页已在真实浏览器中确认正常加载。别名站脚本请求曾返回 403，不能据此判断网站故障；新版部署后仍需完成完整公网验收。
- 旧文档根入口仍返回原站，没有跳转到新站。旧站迁移与实机 AR 验收单独记录。

以上为 2026-10-02 的快照，发布结果见下方「0.2.0 发布记录」。

## 0.2.0 发布记录（2026-10-20）

- 标签 `v0.2.0` 指向 `77609c5`；发布工作流 [run 39295892317](https://github.com/YunYouJun/augma/actions/runs/39295892317) 的准备、mac、GitHub Release 与发布任务全部通过（第 3 次尝试）。
- `@augma/core@0.2.0`：按首发步骤用该次运行的 artifact 手动发布，integrity `sha512-E0ahzWaZZoTKvV+BFY4D0RggdFZwVrmA4F/90Egh6ZbQRMX6XWEESY6vvv+qplUmtf0b9h+8eUOte5EuFDgSSg==`；随后配置 trusted publisher。首个版本没有 provenance。
- `augma@0.2.0`：重跑发布任务时跳过一致的 Core，通过 OIDC 发布并附带 SLSA provenance，integrity `sha512-fdV9Xs7poKMAJLV42QF8DxkuS3NEqf+6ELeKmudmDl0OEwvBB9mNTc+RtcnUFwB65MH7moFFJXGWJJAdDkubqA==`。两个包的 `latest` 均为 0.2.0。
- [GitHub Release v0.2.0](https://github.com/YunYouJun/augma/releases/tag/v0.2.0) 附带 `Augma-macOS.zip`（1,171,547 字节）与 `.sha256`，下载后校验一致。
- 公网验收：在空目录从官方 registry 安装 `augma@0.2.0`，依赖解析到 `@augma/core@0.2.0`，13 个导出、SSR 渲染、CSS 文件、registry 签名与 attestation 均通过。`augma.yyj.moe` 的首页、组件页、`/ar/`、`/guide/macos`、英文与日文入口、`/llms.txt`、`/components.json`（0.2.0、13 个组件）与 `/r/*.json` 均返回 200。真实 shadcn-vue CLI 安装由 CI 的 Registry 校验覆盖；本机当时无法访问 `shadcn-vue.com`，未对正式域名单独重跑。

发布中的两处问题与修复：

- 第一次标签运行的 mac 任务在全新 checkout 中缺少组件库产物，AR 构建找不到 `augma/style.css`，GitHub Release 被跳过。`77609c5` 让打包脚本先构建组件库；当时 npm 与 Release 都尚未发布，标签随之移到该提交。
- 发布任务在 `augma` 发布约 15 秒后核对公开版本，npm 尚未可见而判定失败；`8a92be6` 改为每个包最多轮询 10 分钟，并把发布任务超时放宽到 30 分钟。手动发布的 tarball 路径需以 `./` 开头（`37c2a2f`）。

## 0.2.1 发布记录（2026-10-20）

- 首次完整走 bumpp 流程：`pnpm release --release patch --yes --no-push` 更新 7 个版本文件并创建 `8fb267d` 与标签 `v0.2.1`，再经 SSH 推送 `main --follow-tags`。之后重新运行 `pnpm generate` 没有差异，说明 bumpp 的文本替换与生成结果一致。
- 发布工作流 [run 39416089123](https://github.com/YunYouJun/augma/actions/runs/39416089123) 的准备、mac、GitHub Release 与发布任务一次全部通过。
- `@augma/core@0.2.1` 与 `augma@0.2.1` 均通过 OIDC 发布，附带 SLSA provenance（Core 首个带 provenance 的版本）；两个包的 `latest` 均为 0.2.1。integrity 分别为 `sha512-7UKkNOW6mMLfuKh4qYtgedrtOMavXu7lTLn9UH3Zn77J+pV+QGbVmcrJZXeWHtZABwaJprC/hwzLUqC7CYE52w==` 与 `sha512-WPFhI+aO59tiUoYddzwUwHHQXxuIvu15EK//8ONnJfVCLRjWeG7M0znTLMLxxuPm4SvFIJ4Qczje17AsYKsLwA==`。
- [GitHub Release v0.2.1](https://github.com/YunYouJun/augma/releases/tag/v0.2.1) 附带 `Augma-macOS.zip` 与 `.sha256`；说明按 CHANGELOG 改写为中英双语。
- 接入验收：在全新 Vite + Vue + TypeScript 项目（pnpm 12）中安装 `augma@0.2.1`，用 `npx skills add YunYouJun/augma --skill augma` 从 GitHub 安装 Skill，把速查与 recipes 中的 16 段示例原样放入项目，`vue-tsc -b` 与 `vite build` 通过；浏览器中 16 段全部渲染、无控制台错误，HudGauge 与 Dialog 的交互和焦点恢复正常。
- 验收发现：pnpm 11+ 在 `vue-demi`（Reka UI → Floating UI）的安装脚本未获批准时让安装以非零状态退出；发布当天裸 `pnpm add augma` 因 `minimumReleaseAge` 回落到旧版。快速开始、npm README 与 Skill 已写明处理方式。

## 0.2.2 发布记录（2026-10-21）

- 0.2.2 在 CHANGELOG 中已注明日期但没有发布；0.2.3 的演示与 macOS 改动并入同一版本（`f4df945`），两者的组件库代码相同。
- 发布前 `main` 的 CI 在 WebKit 下失败：场景背景（`dc71aa0`）的 `mix-blend-mode`、逐帧重新应用的滤镜和 `backdrop-filter` 让没有 GPU 的 Linux WebKit 每帧耗时 0.2–3 秒，Playwright 等不到元素稳定。`621dc4f` 去掉混合模式，把发光画进图层内部，面板打开时暂停背景动画，渲染低于约 20 fps 时让背景静止；Linux 容器中 WebKit 项目 55/55 通过。`112d85e` 让 CI 失败时上传 Playwright trace。
- `pnpm release --release patch --yes --no-push` 创建 `ef83b95` 与标签 `v0.2.2`，之后 `pnpm generate` 没有差异，再经 HTTPS 推送 `main --follow-tags`。
- 发布工作流 [run 39588468639](https://github.com/YunYouJun/augma/actions/runs/39588468639) 的准备、mac、GitHub Release 与发布任务一次全部通过；准备任务的 `pnpm check` 中有 3 个 WebKit 文档用例接近 30 秒上限，重试后通过。
- `@augma/core@0.2.2` 与 `augma@0.2.2` 均通过 OIDC 发布并附带 SLSA provenance，两个包的 `latest` 均为 0.2.2。integrity 分别为 `sha512-AG0MMODuZxpd3lLzfiPKv0OQmQ/kZRsna1VOR6D59pP2oXQqd9yNUbTvfqXHJwxVb7Lp2DSYihcEUStU8tECTQ==` 与 `sha512-4uH/t1btBRUp+gkH/4sqXC0pbmdHJkl7tafi64JItFLIDWLeDxsnKzdeMC5Duda60CMjEt+hYt8DPXqCllh4CA==`。
- [GitHub Release v0.2.2](https://github.com/YunYouJun/augma/releases/tag/v0.2.2) 附带 `Augma-macOS.zip`（1,208,810 字节）与 `.sha256`，说明按 CHANGELOG 改写为中英双语。下载后校验一致，签名有效，包含 x86_64 与 arm64，版本号 0.2.2；在本机启动后主窗口正常显示。
- 公网验收：pnpm 12.14 在空目录安装 `augma@0.2.2`，依赖为 `@augma/core@0.2.2` 与 `reka-ui@2.11.0`，不再有 `vue-demi`，无需批准安装脚本，13 个 `Agm*` 导出齐全。`augma.yyj.moe` 的 `/components.json` 与 `/llms.txt` 显示 0.2.2，首页、`/ar/`、`/guide/macos`、`/download`、英文与日文入口及 `/r/select.json` 均返回 200。
- 用 `scripts/capture-media.mjs` 重新录制，AR 录屏（8.5 秒）带上默认开启的场景背景。OG 图与首页 AR 视频由站点加载，随 `891e7a3` 提交；README 的首页截图与 AR 视频改用 [Discussion #6](https://github.com/YunYouJun/augma/discussions/6) 的附件链接，`docs/media` 不再提交，由 `.gitignore` 忽略。
- 发布后合入三个后续修复，记在 CHANGELOG 的 0.2.3（未发布）：`e84d7e0` 拆分接近时限的 WebKit 文档测试，`2f0eab8` 缩小场景背景的合成图层，`bfbeecb` 让 Safari 画出铁塔、穹顶与窗户的发光。
- 本机 `pnpm check` 的 `site.test.ts:407` 曾因机器负载过高（load average 约 724）超时，每一步都通过；同一提交的 CI 通过。

## 待办（2026-10-19）

按顺序推进，前一项完成后再开始下一项。宣传视频放在最后，避免观众在 npm 发布和生产部署之前访问到旧站或装到 0.1.1。

- [x] 2026-10-19 的动效与 HudGauge 改动合入 `main`；`dev` 与 `codex/*` 分支已清理，默认分支改为 `main`。
- [x] 确认 `main` 的 CI 与 Cloudflare Pages 部署结果：2026-10-20 的 `6ac71e0` CI（含 7 个 Registry 条目的真实安装）、Cloudflare Pages 与 Vercel 均通过。
- [x] `augma.yunyoujun.cn` 改为 Cloudflare 301 跳转（2026-10-20）：`yunyoujun.cn` zone 的 Single Redirect「Redirect legacy Augma domain」保留路径与查询字符串；`augma` 记录改为代理的 `AAAA 100::`，删除 `_dnsauth.augma`（原值 CNAME `augma.yunyoujun.cn.eoacme0.com`）。已用公共 DNS 与 curl 核对。
- [ ] 可选：在 EdgeOne Pages 项目 `augma`（`makers-qvfxx56v4tcl`）中解绑 `augma.yunyoujun.cn`，避免证书续期失败的告警。项目保留作备用，不再部署，也不删除。
- [x] 用 `scripts/capture-media.mjs` 重新生成 README 截图、OG 图与 AR 录屏：README 媒体改为 WebP，OG 图为 JPEG，截图冻结在动画落定的同一时刻；删除未引用的深色与移动端截图。临时截图贴在 issue / PR，不提交到仓库。
- [x] 接入 bumpp：`pnpm release` 更新 5 个版本文件并推送 `v*` 标签，标签自动触发发布；发布前查询 registry，跳过已发布且一致的版本，不一致即停止。
- [x] npm 准备：`augma` 组织早已存在且由 `yunyoujun` 拥有；`augma` 已配置 trusted publisher（GitHub `YunYouJun/augma`、`release.yml`、environment `npm`，权限 publish 与 stage publish）。GitHub 的 `npm` environment 只允许 `v*` 标签部署。
- [x] 按上文「首次发布 0.2.0」完成 `v0.2.0` 发布（2026-10-20），见「0.2.0 发布记录」。
- [ ] `v0.2.0` 的 GitHub Release 附带 `Augma-macOS.zip` 后，从 `/guide/macos` 下载，在 Apple 芯片与 Intel Mac 上按页面步骤首次打开。
- [x] `augma.yyj.moe` 公网验收、官方 registry 安装与 README / CHANGELOG 的待发布状态更新已完成，见「0.2.0 发布记录」。
- [x] `docs.augma.elpsy.cn` 由 `vercel.json` 按路径 308 到新域，已用 curl 核对根路径、组件页、0.1 旧页面与 `/r/*.json`。
- [x] `augma.elpsy.cn`：`elpsy.cn` zone 的 Single Redirect「Redirect legacy Augma client」301 到 `https://augma.yyj.moe/ar/`，已用 curl 核对。
- [ ] 实机摄像头与 immersive-ar 验收；人工检查 macOS 原生界面（HUD 浮窗、沉浸控制条与开场动画）。2026-10-21：0.2.2 的发布包已在本机启动并显示主窗口，界面细节仍待人工检查。
- [x] HudGauge 进入 Registry（第 7 个条目）；Registry 校验按目录自动计数。
- [x] 其余 6 个组件（IconButton、Select、Switch、Slider、Tooltip、Toast）进入 Registry，13 个组件全部提供可编辑源码；Registry 校验为每个条目传入各自的 Props，并检查新条目的交互。
- [ ] 以上完成后制作宣传视频：从正式站点实录首页入场、组件动效、空间模式、AR 演示与 macOS 沉浸模式。不使用《刀剑神域》的片段、标志或角色。配乐用《刀剑神域 序列之争》原声：简介注明曲名与版权方，不开启收益；音频由制作者自备正版来源，不提交到仓库；另备一版替代配乐，平台静音或下架时替换。提及作品时只说明灵感来源，并附上与版权方无关联的声明。

## 宣传素材待办（2026-11-06）

主题：**按需开关组件**。顶部时钟与菜单栏收纳分别控制，选择即时生效并在重启后保留。日常展示先关闭时钟、保留收纳栏。

- [x] 补齐时钟开关后的收纳栏上移 / 下移过渡动画，并让内容区域同步避让；系统开启「减少动态效果」时直接切换。当前已由 `MenuBarShelfPanel.updateImmersiveFrame`、`ImmersiveOverlayController.updateClock` 与 `ImmersiveCanvasView` 协同实现（0.24s 过渡，开启减少动态效果时时长为 0）。
- [ ] 动画完成并验收后，实录一段宣传小特性：仅显示收纳栏 → 开启顶部时钟，收纳栏平滑下移 → 关闭时钟，收纳栏平滑上移 → 分别开关收纳栏，展示组件按需组合。录制结束恢复「时钟关闭、收纳栏开启」。
- [ ] 补录窄屏自动避让和重启后恢复开关选择，作为备用素材；录制使用干净的演示桌面，不出现私人菜单内容或草稿。
