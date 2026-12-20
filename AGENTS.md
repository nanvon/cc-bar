# cc-bar Agent Guide

本文件同时给 Claude Code 和 Codex 使用。`AGENTS.md` 应作为指向本文件的软链接，避免两份规则不一致。

## 项目概况

cc-bar 是一个原生 macOS 菜单栏 App，用 Swift / SwiftUI 实现。

- 额度 Provider（`QuotaApp`）：Codex、Claude Code、Antigravity、Cursor、Command Code、OpenCode Go，外加用户手动导入的其他 Codex 账号。
- 本地用量数据源（`UsageApp`）：Codex、Claude Code、Antigravity、Pi、OpenCode、DSH 走本机日志扫描，Cursor 走远端计量。
- 展示位：菜单栏标签、Popover、主窗口（统计 / 设置）、桌面悬浮窗、首次启动引导。

项目主体功能已开发完成，后续以新需求和迭代为主，不再按初始里程碑推进。

工程结构：

- 入口：`CCBarApp.swift`
- 全局状态：`Core/AppState.swift`
- 菜单栏：`MenuBar/`
- 主窗口：`Main/`
- 悬浮窗：`Floating/`
- 引导：`Onboarding/`
- 设置：`Settings/`
- 凭据 / 额度 / 调度 / 用量 / 定价 / 存储 / 本地化：`Core/`（`Credentials` `Quota` `Scheduler` `Usage` `Pricing` `Storage`、`L10n.swift`）
- Xcode 工程：`ccbar.xcodeproj`

## 必读文档

改动前优先阅读相关文档和现有实现。文档索引见 [docs/README.md](docs/README.md),常用入口：

- `docs/产品需求.md`：产品形态、功能范围、边界
- `docs/技术实现.md`：架构、模块、关键流程、并发与持久化
- `docs/设计风格.md`：视觉规范、颜色、字体、状态色、组件尺寸、界面文案规则、双语词表
- `docs/界面布局.md`：菜单栏、Popover、主窗口、悬浮窗、设置、引导的逐界面尺寸与字段
- `docs/打包发布.md`：`scripts/build.sh` 与 GitHub Actions 发布流程、Developer ID 公证归档
- `docs/历史用量数据补录指南.md`：Claude 日志被自动清理后如何补录历史用量（一次性操作手册）

`docs/` 下的 `草案-*.md` 是各功能的设计方案，落地状态见 `docs/README.md` 的草案表。

草案是最初的实现方案，不约束后续需求。草案里的「第一版不做」「不增加」，以及常驻文档里记录的现状和取舍，都是当时的决定，不是禁令。用户提出的新需求与之冲突时，按新需求实现，并同步修改相关文档；不要以文档已有约定为由拒绝或推迟改动。

**不要参考 `docs/Screenshots/` 里的截图。** 截图有时效性，可能落后于当前界面（例如统计页截图仍是旧版）。界面样式和布局以当前代码、`设计风格.md`、`界面布局.md` 为准。

历史参考(已归档)位于 `docs/历史参考/`,含 `实施里程碑.md`、`设计稿/`、`外部项目分析/`。新需求**不**受里程碑顺序约束;需要对照外部项目行为时,优先看 `外部项目分析/` 已整理的笔记。

## 协作规则

- 未经明确要求“修改、实现、修复”等，不要擅自改代码。默认先分析、定位问题、给方案和风险。
- 如果需求、边界、验收标准或影响范围不明确，并且会影响实现或引入风险，先确认。
- 对大型项目，不要主动运行 `build`、`lint`、`type-check`、`test`、`dev` 等耗时或大量输出命令。确实需要时，先说明原因并询问。
- 修改前先读现有实现、项目规则、公共组件、公共规范和相关文档。
- 涉及功能、交互、数据结构、接口或配置行为变更时，必须同步更新相关文档；若判断无需更新文档，需要在回复里说明原因。
- 遵循当前项目风格，不做无关重构。
- 只改和当前任务直接相关的文件。不要顺手整理无关代码、格式或项目结构。
- 工作区可能已有用户改动。不要回滚、覆盖或清理非本次任务产生的改动。

## 数据获取与官方政策

- 查询账号、额度、用量、订阅或价格数据前，先确认该服务官方允许的获取方式，并遵守其服务条款（Terms of Service，ToS）与使用政策（Acceptable Use Policy，AUP）。
- 只能使用官方文档化的 API、官方 CLI、官方客户端提供的本地只读凭据，或用户明确授权的本地数据。不得提取 client secret、伪造官方客户端身份、调用未公开的内部接口，或绕过限流与退避。
- 官方没有公开、或只在官方客户端内部使用的字段（例如 `agy /usage` 不返回套餐名），默认不展示；不要为了补齐 UI 直连内部接口。
- 新增或更换数据源时，必须同步在 README 或相关文档写清官方渠道、请求方、凭据读取范围与失败降级；无法确认官方政策时先问用户。

## 实现约束

- UI 优先使用 SwiftUI / AppKit 系统默认控件和 macOS 原生风格。
- 视觉规则以 `docs/设计风格.md` 为准：
  - Codex 使用石墨灰识别色，Claude Code 使用桃橙识别色；识别色仅用于 tile / logo 等品牌识别，不再用于额度状态着色。
  - 额度状态色按剩余比例分 3 档（统一走 `statusColor`）：剩余 `>=20%` 中性石墨灰、`<20%` 橙、`=0` 红。
  - 数字使用 `.monospacedDigit()`。
  - 图标优先使用 SF Symbols。
  - 界面文案遵守 `设计风格.md` §5.4：标题能说清的不加说明，说明不复述标题，状态提示先说结果再说下一步，涉及隐私和凭据的说法要与代码行为一致。
- 不自造大面积背景、玻璃阴影、Web 风格控件或无关装饰。
- 额度 Provider 默认顺序为 Codex → Claude Code → Antigravity → Cursor → Command Code → OpenCode Go（`QuotaProviderDescriptor.allProviders`）；其后是只有用量的 Pi → OpenCode → DSH。用户可在「设置 → 服务与账号」拖拽调整（全部服务混排），顺序存 `SettingsStore.serviceOrder`：设置列表读全部，菜单栏 / Popover / 悬浮窗只取额度服务，主窗口统计只取有用量的服务。导入的其他 Codex 账号仍挂在 Codex 下，用既有独立排序。
- 网络请求失败时保留已有快照，不要清空可展示数据。
- 429 后必须遵守现有退避策略，不要为了手动刷新绕过限流。

## 常用验证方式

按任务风险选择最小验证手段：

- 小范围 UI 改动：先做静态检查和代码审阅。
- 需要编译确认时，先说明原因，再询问是否运行 Xcode 构建；得到同意后用下面「编译」一节里的命令，不要临时现编，避免命令写错或选错 configuration。
- 需要手动验收时，说明在 Xcode 中打开 `ccbar.xcodeproj` 并运行 App，按本次需求的验收点检查。

不要为了验证一个小改动主动跑完整构建、完整测试或启动开发服务，除非用户明确要求。

## 编译

只是想确认改动能编译通过（不产出正式安装包）时，用 Debug 配置直接 build，不要用 Archive：

```bash
xcodebuild -project ccbar.xcodeproj -scheme ccbar -configuration Debug -destination 'platform=macOS' build
```

构建完成后不必打开 Xcode，可直接启动 Debug 版 App。启动 Debug 前先检查正式版 `/Applications/CCBar.app` 是否在运行：用户明确要求运行 / 启动 Debug 版时，由 AI 负责先结束正式版再启动 Debug；只要求编译、测试或静态检查时不要动正在运行的正式版；用户手动运行时由人从菜单栏退出正式版。

常用触发词（用户说这些时按对应范围执行，不必再确认「是否要关正式版」）：

- 「只编译」/「编译一下」：只跑上面的 Debug build，不启动、不结束任何正在运行的 CCBar。
- 「运行 Debug 版」/「编译并启动 Debug 版」：执行 Debug build，结束正式版（若在运行）和旧 Debug 实例，再启动最新 Debug 版。
- 「重启 Debug 版」：重新 build，结束旧 Debug 实例并启动最新 Debug 版。
- 「退出 Debug 版」：只结束 Debug 实例，不动正式版。
- 「打开正式版」：结束 Debug 实例后打开 `/Applications/CCBar.app`。

仅在用户明确要求启动 / 运行 Debug 版时，先结束正式版（只匹配正式版路径，不要误杀 Debug 实例）：

```bash
pkill -f '^/Applications/CCBar\.app/Contents/MacOS/CCBar' || true
```

重新启动前先结束旧的 Debug 实例：

```bash
pkill -f 'DerivedData/.*/Build/Products/Debug/CCBar.app/Contents/MacOS/CCBar' || true
```

然后启动最新 Debug 版：

```bash
open -n "$(xcodebuild -project ccbar.xcodeproj -scheme ccbar -configuration Debug -destination 'platform=macOS' -showBuildSettings 2>/dev/null | awk -F ' = ' '/ BUILT_PRODUCTS_DIR = / {print $2; exit}')/CCBar.app"
```

这属于「耗时命令」，按上面协作规则，运行前要先说明原因并征得同意。看到 `** BUILD SUCCEEDED **` 即代表本次改动没有语法/类型错误；不代表功能正确，功能验收仍需按「常用验证方式」走手动验收。

## 打包分发

打包的唯一入口是仓库自带的脚本，**不要用 Xcode 的 Archive / Export（含 Developer ID 导出）分发**，也不要手动 `codesign`/`ditto` 现拼流程：

```bash
./scripts/build.sh
```

- 更新签名需按 `docs/打包发布.md` 一次性配置公钥和 CI 私钥；本地打包传入 `SPARKLE_PUBLIC_ED_KEY`。缺失时正式打包 / 发布会停止，避免分发无法验证更新的 App。
- 首次需要把命令行工具指向完整 Xcode（一次性）：`sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`。
- 脚本用 `CODE_SIGN_IDENTITY="" CODE_SIGNING_ALLOWED=NO` 做 Release 构建，再为 Sparkle 嵌套组件和主 App 逐层 ad-hoc 签名，不需要付费 Developer ID 证书或公证。支持的 CPU 架构以实际构建产物为准。
- **产物固定输出到 `dist/CCBar.dmg` 和 `dist/CCBar.app.zip`**（`dist/` 已在 `.gitignore` 里，不进版本库）。脚本会先清空 `build/` 目录再重新构建。
- 打包好的 DMG 和 zip 上传到 GitHub Release 即可分发；不要直接替换用户本机 `/Applications/CCBar.app`——那是覆盖用户正在使用的安装，属于有风险操作，要打包验证就在 `dist/` 或临时目录里查看，不要动 `/Applications`。
- 完整背景说明见 [README.md](README.md#从源码构建) 和 [docs/打包发布.md](docs/打包发布.md)（该文档里的 Archive / Developer ID 流程只是给需要公证发布给别人用的场景保留的可选项，日常打包不要用）。

### 标准发布流程（用户说「发版」「提交代码、版本号+1、构建打包」或「升级版本、tag，提交推送」时）

这是用户预先授权的固定发布指令，出现这句话（或明显同义的表述，如「发布一下」「发个新版本」）时按下面四步顺序执行，**不用逐步等确认**。`发版` 是首选的最短触发词；tag 推送成功后，立即汇报新版本号、提交、Actions / Release 链接和本版更新说明全文即可。

1. **提交代码**：把当前工作区未提交的改动按仓库惯例的 commit message 风格提交（可用 `git-commit-messages` skill；无关改动分开提交，不要混在一起）。
2. **编写用户更新说明**：对比上一个 `v*` tag 与当前代码、提交和文档，只提炼真实、用户可感知的新增功能、问题修复、体验优化和必要注意事项；不要罗列 commit、文件、重构、CI 或版本号。创建 `release-notes/vX.Y.Z.md`，先读 [release-notes/README.md](release-notes/README.md)，按其中的撰写流程和自检问题写：开头一句话说出本版最主要的变化，下面不分组列出条目，每条一行；不用分类组头、`#` 标题和图片，不加安装说明等每版重复的固定段落。再按同一文档「近期新功能」一节检查并更新 `release-notes/highlights.md`。Release 正文由本版说明加 `highlights.md` 拼成，Release 标题沿用默认的 tag 名。
3. **版本号 +1**：修改 `ccbar.xcodeproj/project.pbxproj` 里两处 `MARKETING_VERSION`（Debug/Release 配置各一处，要同时改），patch 位 +1（如 `1.0.0` → `1.0.1`），除非用户明确要求升 minor/major。把版本号、`release-notes/vX.Y.Z.md` 和改动过的 `release-notes/highlights.md` 一起单独提交，message 形如 `chore: 发布 vX.Y.Z`。
4. **触发远程构建发布**：推送分支 + 打带 `v` 前缀的 tag 触发 [.github/workflows/release.yml](.github/workflows/release.yml)，由 GitHub 的 macOS runner 自动运行 `scripts/build.sh`、读取同名更新说明，并将 `dist/CCBar.dmg`、`dist/CCBar.app.zip`、`dist/appcast.xml`、`dist/release-notes.md` 与 `dist/version.json`（新版读取签名 appcast，version.json 保留给旧客户端；均由 workflow 生成，本地打包不产出）挂到 GitHub Release：
   ```bash
   git push origin main
   git tag vX.Y.Z
   git push origin vX.Y.Z
   ```

- **更新日志由 AI 在发布前编写**：`release-notes/vX.Y.Z.md` 是该版本唯一的 Release Notes 来源；GitHub Actions 会校验其存在且非空，然后把全文原样放在 Release 正文开头，后面追加 `release-notes/highlights.md` 的近期新功能（为空则不追加）；缺失时不会创建 Release。应用内更新内容与 Release 正文一致（本版说明在前、近期新功能在后），跨版本更新也只显示最新版这份内容。它不是传统的聚合 `CHANGELOG.md`，每个版本只保留一份面向用户的说明。
- **版本号从 `1.0.0` 重新起算**：仓库早期（`73ddff4` 之前）用过不带 `v` 前缀的 `0.x.y` 裸版本号 tag，那批是历史遗留，不再接续；新发布一律带 `v` 前缀，从 `v1.0.0` 开始。
- tag 必须和已提交的 `MARKETING_VERSION` 一致，tag 本身不改版本号，只是给已提交好的版本打标记。
- 打错 tag 可撤销：`git tag -d vX.Y.Z && git push origin :vX.Y.Z`。
- `git push origin vX.Y.Z` 成功即代表本地发版操作完成；只汇报版本号、提交、Actions / Release 链接和本版更新说明全文，**不得主动查询、等待或轮询** CI、Release 或产物状态。只有用户明确要求“看进度”“确认发布成功”或“检查产物”时，才查询远端状态。
- 如果用户只是单独说「打个正式版」但没有前面步骤的上下文（比如工作区本来就是干净的），照样按这四步走，第 1 步无改动则跳过、直接从第 2 步开始。

### 只改价格（不发版）

价格数据在 `Resources/pricing-rules.json`，`Core/Usage/Pricing.swift` 只有取价算法。新增模型价、调价、加分段价时：

- 只改规则文件，并把 `revision` 加 1；不改 `MARKETING_VERSION`，不打 tag，不写 `release-notes`。
- 价格写成十进制字符串，分段时间写 UTC 的 ISO 8601 时刻；格式与校验规则见 `docs/技术实现.md` §7.6，发布流程见 `docs/打包发布.md`「价格规则发布」。
- 改动合入 main 后由 `.github/workflows/pricing-rules.yml` 签名并上传到固定 tag `pricing-rules` 的 prerelease，用户 App 自动拉取。提交、推送仍按协作规则等用户指令。
- 数据文件表达不了的新计价方式要改代码并提高 `PricingRules.supportedSchemaVersion`，走正常发版；过渡期内不要把远端文件的 `schemaVersion` 提高。
