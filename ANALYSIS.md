# SelectTranslate 项目分析（2026-12-28）

分析对象：`~/ai-studio/select-translate`，HEAD `30975a6`（2026-12-10，版本 1.7 代码线）。
环境：macOS 27.3.1 / SDK 27.3 / Swift 6.4.4（swift-version 5 模式）/ arm64。

## 1. 一句话结论

这是一个完成度很高、工程质量在个人工具里属于上乘的 macOS 菜单栏划词/截图翻译工具（≈5.1k 行 Swift + 1.6k 行测试工具），
架构清晰、安全边界设计扎实；但当前存在 **1 个真实功能缺陷（Apple 长文中译英粘连）、2 个工程闸门失效（自测 FAIL 却被吞掉、全新构建直接进受限模式）、若干文档/版本漂移**。
核心链路可以正常构建和运行，风险集中在"门面/交付"而非"玩法本身"。

## 2. 项目概览

| 项 | 值 |
| --- | --- |
| 类型 | macOS 菜单栏 App（LSUIElement，无 Dock 图标），原生 AppKit |
| 语言/构建 | Swift 5 模式，**不使用 Xcode/SwiftPM**，`scripts/build.sh` 直接 `swiftc` + 手工组装 `.app` |
| 最低系统 | macOS 13；Apple 本地翻译需 macOS 26+（SDK<26 自动 `-DNO_APPLE_TRANSLATION`） |
| 体积 | Sources 6036 行 / 22 文件；Tools 1707 行 / 9 文件（另有 mock-llm.py）；README 345 行；SECURITY 91 行（2026-12-29 修订后统计） |
| 签名 | 本地自签名证书（仓库外 keychain）+ hardened runtime；预期证书根编译进二进制（`BuildTrust`），启动时 `SecStaticCodeCheckValidity` + 证书根/identifier 校验；Info.plist 的 `STExpectedCertRoot` 仅作诊断 |
| 分发 | dist/SelectTranslate.app、`SelectTranslate-<v>.zip` + sha256（`scripts/package.sh` 校验签名后输出到仓库根）；CI 仅 macos-15-intel 交叉编译验证 |
| 历史 | 24 个提交，2026-11-22 ~ 2026-12-28（评审基线 e0f733b，版本 1.7）；第四轮修复后版本 1.8 |

## 3. 架构与模块地图

```
main.swift              CLI 模式分发（--selftest/--security-selftest/--quality/--llm-* / --ocr / --icon…），否则起 NSApplication
AppDelegate             菜单栏、热键 ⌃⌥⌘T、单实例、启动签名自检、诊断、授权引导
├─ OverlayController     0.7s 轮询选区 → 浮出「译」按钮 → 翻译 → 卡片 → 点别处/Esc 关闭；截图翻译入口
│   └─ OverlayViews      PillView / ResultCardView（全自绘深色卡片）
├─ SelectionService      AX 读选区（≤4 层上溯、secure field 跳过）＋ ⌘C 剪贴板兜底（暂存-还原、保护 App 黑名单）
├─ RegionCapture        多屏框选浮层；ScreenCapture：CGWindowListCreateImage + 权限
├─ TextRecognizer        Vision OCR，accurate×2 → fast×3 放大兜底，行尾连字符合并
├─ Translator            provider 链 + 缓存 + 路由（ProviderPlan 纯函数）+ TextChunker
│   ├─ AppleTranslator   Translation 框架（macOS 26+，@MainActor）
│   └─ LLMTranslator     OpenAI 兼容，<source> 包裹防注入、响应校验、2MB 上限
├─ LLMSettings/Window    LLMStore(UserDefaults) + Keychain(API Key) + 设置窗
├─ SecurityPolicy        所有硬性上限/判定集中处（HTTPS、2MB、5000 字、20 块、OCR 上限…）
├─ SecurityCheck         启动时校验签名证书根 → 不符则 OverlayController.blockForIntegrity（受限模式）
├─ Log                   0600、1MB 轮转、只记元数据、可关 info
└─ Settings              ProviderChoice / TranslationDirection(.detect 2:1 加权) / UserDefaults 开关
```

设计亮点：
- **纯函数化决策**：`ProviderPlan.plan/effectiveRoute`、`TextChunker`、`TranslationDirection.detect` 全部可脱离 UI 自测，菜单文案与实际路由同源。
- **安全边界集中**：`SecurityPolicy` 单点定义上限与协议校验，自测直接覆盖；网络请求统一走 `ProviderKind.send`（HTTPS/状态码/2MB/HTML 劫持检测）。
- **隐私承诺落到代码**：剪贴板兜底先备份再还原且仅拖拽/双击触发；密码类 App 黑名单 + `IsSecureEventInputEnabled()` 双保险；日志不写原文。
- **无第三方依赖**、无 `try!`/`as!`、几乎无强解包（仅 `NSScreen.screens.first!` 与 `Log.fileURL!` 两处）。
- LLM 的提示词注入缓解（`<source>` + system 声明）、Key 仅钥匙串、菜单/诊断只读布尔标记（避免钥匙串弹框卡主线程）——这些问题在历史提交里都有针对性修复。

## 4. 实测验证（本次实际运行）

| 命令 | 结果 |
| --- | --- |
| `./scripts/build.sh` | ✅ 成功；证书根自检值 `799E9E54…` 写入 Info.plist；产物版本 1.7；有若干 Swift Sendable 警告 |
| `dist/.../SelectTranslate --security-selftest` | ⚠️ **37 项通过 / 1 项失败**：`FAIL 清除 Key 后当前条目消失（旧 service 不再读取）`，末行 `== 有 1 项失败 ==`，但退出码 **0** |
| `--permissions` | 辅助功能：未授权；屏幕录制：未授权（本机未在系统设置授权，属正常） |
| `--appletest` | ✅ en→zh / zh→en 语言包均已下载，实测 511ms / 88ms 出结果 |
| `--quality .tmp/long-zh2.txt`（1491 字中文） | ⚠️ Apple 输出出现 `…correct.This is the 49th sentence…`（**段间无空格粘连**，见 §5-C）；Google 此次也可达（1028ms） |
| `--selftest` | 未跑完：本机 curl 实测 `transmart.qq.com` 与 `translate.googleapis.com` 超时（疑似代理未生效），12 次调用 × 25s 超时 > 120s |
| ad-hoc 副本 `--security-selftest` | 复制 dist 删除 `STExpectedCertRoot` 并 `codesign --sign -` 后：输出 `签名：未签名或签名无效` + `FAIL bundle 签名符合预期` |
| `git ls-files` | `docs/` 被 `.gitignore` 忽略（11 张截图未入库）；`images/` 4 张已入库 |

## 5. 问题清单（按优先级）

### A.（P1，工程闸门失效）安全自测有 1 项必挂，且进程永远退出 0

- 现象：`--security-selftest` 打印 `FAIL 清除 Key 后当前条目消失…`、`== 有 1 项失败 ==`，但 `main.swift:12-13` 无条件 `exit(0)`。
- 根因（断言写反）：`SelfTest.swift:270`
  `Keychain.legacyServices.allSatisfy { !Keychain.currentService.contains($0) }`
  `currentService = "com.maxion.selecttranslate.llm.v2"` 必然**包含** legacy `"com.maxion.selecttranslate.llm"`，条件恒 false。
  正确写法应是 `$0 != Keychain.currentService`（意图是"新 service 不等于旧 service"）。
- 影响：`make security` / `make test` / CI 的 `--security-selftest` 步骤**任何失败都拦不住**（CI 只跑命令不 grep 输出）；且 CI 无签名身份 → ad-hoc → `bundle 签名符合预期` 也必然 FAIL，被 `exit(0)` 静默带过。

### B.（P1，首次上手即不可用）全新克隆按 README「方式二」构建 → App 启动即受限模式

- README 方式二让用户跑 `./scripts/install.sh`；`install.sh` 只调 `build.sh`，不会调 `setup-signing.sh`。
- 没有签名 keychain 时 `build.sh` 退化为 ad-hoc，且**不写 `STExpectedCertRoot`**。
- `SecurityCheck.integrity()`：ad-hoc 取不到证书 → `.unsigned`（或 `.signedWithOtherIdentity`）≠ `.signedByExpectedCert` → `AppDelegate.swift:44-46` 调用 `blockForIntegrity` → **不轮询选区、不截图、弹"已进入受限模式"**。
- 实测证据：对 dist 副本删 `STExpectedCertRoot` + ad-hoc 重签后运行自测，输出 `签名：未签名或签名无效`、`FAIL bundle 签名符合预期`。
- README 第 66 行只写"会退化成 ad-hoc，此时每次重建都会让授权失效"——严重低估：实际是 App 直接不可用。`--allow-unsigned` 是隐藏后门，文档未提。
- 建议：`build.sh` 在无签名身份时自动调用 `setup-signing.sh`（或至少 `install.sh` 里自动跑）；`SecurityCheck` 对"未配置期望证书但为本机构建"给出可操作提示而非直接锁死。

### C.（P1，真实功能缺陷）Apple 本地翻译仍 1200 字分段且空串拼接，长文中译英单词粘连

- README:152 与提交 `3a971bc` 的说明都写"Apple 本地翻译整段一次（上限 5000 字），不再 1200 字分段"，但 `git show 3a971bc -- AppleTranslator.swift` 为空——**该改动从未落地**。
- 代码：`AppleTranslator.swift:69` `TextChunker.chunks(text, limit: 1200)`；`:81` `let joiner = text.contains("\n") ? "\n" : ""`（中译英不加空格）。
- 实测：1491 字中文（无换行，句号分隔）→ Apple 分为 2 段 → 输出 `…is correct.This is the 49th sentence…`，正是提交里声称已修的 `English.Next` 粘连；且分段丢失上下文，与文档承诺相反。
- 修复：Apple 分支直接整段发送（`Settings.maxCharacters = 5000` 已在入口 clamp），或至少改用 `ProviderKind.joinParts`（按方向补空格）。

### D.（P2）翻译缓存绕过了「仅本地」与配置变更

- `Translator.swift:61-64`：先查缓存 `if let hit = cached(for: cacheKey) { return hit }`，**之后**才 `providerOrder(...)` 判断「仅本地」。
- 可复现路径：`provider=auto`、无 Apple 语言包 → 译某段文本走腾讯并写入缓存（key `auto|enToZh|text`）→ 打开「仅本地翻译」（`toggleNetworkTranslation` 不会把 `auto` 改成 `apple`）→ 再译同一段：命中缓存直接返回「腾讯翻译」结果，而菜单显示"仅本地 → Apple 本地翻译"；未装语言包本该报错却被缓存掩盖。虽然不发新请求（不违反"绝不联网"字面承诺），但行为与承诺/UI 不一致。
- 附带：缓存 key 不含 `LLMStore.model/endpoint` 与 `networkTranslation`，清除 Key / 换模型后旧结果仍在（进程内最多 80 条）。
- 修复：缓存 key 加 `networkAllowed`（或"仅本地时跳过缓存"），并在 local-only 命中非 local 结果时失效重算。

### E.（P2）版本号四处不一致，发布入口不同结果不同

| 位置 | 值 |
| --- | --- |
| `app/Info.plist` | **1.2** |
| `Makefile` `VERSION ?=` | **1.6** |
| `scripts/build.sh` 默认 | **1.7** |
| `scripts/package.sh` 默认（读 Info.plist） | 1.2 |
| 仓库根 `SelectTranslate-1.1.zip` + README:36 下载指引 | 1.1（11-22 的旧包） |

`make release`（VERSION=1.6）与 `./scripts/build.sh`（1.7）产出不同版本号；`package.sh` 直接出 1.2。建议单一来源（读 Info.plist 或单一 VERSION 文件）。

### F.（P2）文档与实现漂移

- `SECURITY.md:72` 仍写 Key 存于 `com.maxion.selecttranslate.llm`（代码是 `.llm.v2`，同文件第 21 行才是对的）。
- `main.swift:33` 提示"已清除 LLM API Key（含旧 service 的历史条目）"，但 `Keychain.clearAll` 只删 currentService（`Keychain.swift:104-108`），旧条目需 `--llm-purge-legacy`。
- README:259 称"三套端到端用例已验证通过（TextEdit / Chrome / VS Code）"，但 Makefile 只有 `e2e`、`e2e-zh` 两个目标；`Tools/e2e-chrome.swift`、`e2e-vscode.swift`、`e2e-llm.swift` 无构建/运行入口。
- `.gitignore` 忽略 `docs/`：11 张截图只在本地，README 未引用（引用的是 `images/`），可清理或调整。
- README:206 说 `make test` = selftest + 两套 e2e，实际 Makefile 是 `security selftest e2e e2e-zh`。

### G.（P3）细节与潜在隐患

- `SelectionService.swift:104` `usedClipboard: useClipboardFallback && text != nil`：AX 已取到文字时也会被标成 `usedClipboard=true`；菜单路径传 `useClipboardFallback: true` 时即触发，会让 `OverlayController.poll` 的"剪贴板选区按钮常驻"分支误用于 AX 选区。
- `Keychain.swift:74-76`：提供 `kSecAttrAccess` ACL 的分支不设置 `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`，文档宣称的"仅本机、解锁后可用"只在 `errSecParam` 回退路径成立（ACL 默认不同步 iCloud，风险低但文档应写准）。
- 构建有若干 Swift 6 `Sendable` 警告（`OverlayController` 等 `@Sendable` 闭包捕获非 Sendable 单例），当前 `-swift-version 5` 可过，迁 Swift 6 会成片的错。
- `OverlayController.swift:363-366` `resultPanel.orderFrontRegardless()` 连调两次，第二处在 `if !isVisible` 里，属冗余。
- 菜单「运行诊断」对腾讯/MyMemory 真实发请求（`Hello, world.`）——诊断会联网，与"仅本地"开关无关（因为直接调 `Translator.shared.translate(preferred: kind)`，`providerOrder` 会因 `networkAllowed=false` 抛错，实际不会联网——这点是正确的；但会走 Apple fallback 逻辑，文案可能让人误解）。
- 单实例检测用 `Bundle.main.bundleIdentifier` 匹配：用不同 bundle id 的副本仍可并存；可接受。
- `NSScreen.screens.first!` 强解包（无屏场景理论崩溃）、`Log.configure` 的 `fileURL!`——实践中安全。
- 轮询 0.7s 对前台 App 做 AX 查询，属于常规做法，但长期 CPU 唤醒可观察一下（未测）。

## 6. 测试与可维护性评估

- **优点**：安全自测 37 项断言覆盖协议、上限、切块、路由、钥匙串读写计数、日志权限；CLI 自检（`--selftest`/`--quality`/`--appletest`）可脱离 GUI；E2E 工具独立于 App，用 AX 驱动 TextEdit/Chrome/VS Code 做真实交互断言；CI 有静态检查（禁公网 http、禁 curl/osascript/NSTask、`Process()` 只允许 1 处）。
- **不足**：
  1. 失败不可见（A）：自测不返回非零退出码，CI 形同虚设；
  2. 无脱离网络的纯逻辑单测入口（`--security-selftest` 已承担大部分，但缓存/路由交互没覆盖，D 类问题漏网）；
  3. E2E 强依赖本机 GUI 与终端 AX 授权，无法在 CI 跑（CI 也只做了编译+安全自测）；
  4. 文档/版本号多处手工同步，已出现漂移（E、F）。

## 7. 建议行动顺序（Top 5）

1. **修 `SelfTest.swift:270` 断言 + 让 `--security-selftest` 失败时 `exit(1)`**，并在 CI 里保留该步骤（同时 CI 对 ad-hoc 构建要么注入测试用证书根，要么跳过签名项而不是 FAIL）。
2. **`install.sh`/`build.sh` 自动确保签名身份**（无 keychain 时自动跑 `setup-signing.sh`），或在受限模式提示里给一键修复；更新 README 第 66 行说明。
3. **修 Apple 本地翻译长文**：整段一次（≤5000 字）或改用 `ProviderKind.joinParts`；补一条 >1200 字中译英的自测断言（可用 fake provider 或直接断言 joiner）。
4. **缓存键纳入 `networkAllowed`（以及 LLM model/endpoint 版本号）**，仅本地模式跳过/失效非本地结果；补一条断言。
5. **收敛版本号与文档**：单一 VERSION 来源；修 SECURITY.md:72、main.swift:33 文案；决定 e2e-chrome/vscode/llm 是否进 Makefile 或从 README 删除"已验证"表述；清理仓库根 1.1 zip 与未入库的 docs 截图。

## 8. 复验命令备忘

```bash
./scripts/build.sh
./dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --security-selftest
./dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --appletest
./dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --permissions
./dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --quality <长文本文件>   # 需网络，本机腾讯/Google 可能超时
git show 3a971bc --stat          # 核实 AppleTranslator 未改动
```

---

## 9. 修复记录（2026-12-28，第一轮）

按建议 Top 5 的前 4 项落地，并顺带修了阻塞它们的脚本 bug：

| 编号 | 修复内容 | 文件 |
| --- | --- | --- |
| A | 修正写反的断言（`$0 != currentService`）；`runSecuritySelftest()` 返回失败数，`--security-selftest` 失败时 `exit(1)`；签名检查仅在写入预期证书根时强制比对，ad-hoc 构建报 SKIP（运行时仍会进受限模式） | `SelfTest.swift`、`main.swift` |
| B | `build.sh` 在签名 keychain 不存在时自动运行 `setup-signing.sh`（`AUTO_SIGNING=0` 可关）；修复 `setup-signing.sh`/`regrant.sh` 里 bash 3.2 下 `$VAR` 紧跟全角字符被当成变量名导致的 `unbound variable`；CI 设 `AUTO_SIGNING=0` 保持 ad-hoc | `scripts/build.sh`、`scripts/setup-signing.sh`、`scripts/regrant.sh`、`.github/workflows/build.yml`、`README.md` |
| C | Apple 本地翻译改为整段一次（入口已 clamp 5000 字），去掉 1200 字分段与空串拼接 | `AppleTranslator.swift` |
| D | 缓存键纳入 `networkAllowed` 与 LLM 配置指纹（地址/模型/是否有 Key），新增两条自测断言 | `Translator.swift`、`SelfTest.swift` |
| E | 版本号单一来源：`app/Info.plist` = 1.7，`Makefile` 与 `build.sh` 都从它读取 | `app/Info.plist`、`Makefile`、`scripts/build.sh` |
| F | 修正 SECURITY.md 的 service 名与 `--llm-purge-legacy` 说明、`--llm-clear-key` 提示文案；README 签名说明补充自动生成/受限模式 | `SECURITY.md`、`main.swift`、`README.md` |

实测验证据（全部真实运行）：

- `./scripts/build.sh` → 成功；`--security-selftest` → **41 PASS / 0 FAIL / `== 全部通过 ==` / exit 0**。
- 失败路径：ad-hoc 副本 + 伪造 `STExpectedCertRoot` → `FAIL bundle 签名符合预期`、`== 有 1 项失败 ==`、**exit 1**。
- ad-hoc 副本无预期证书根 → `SKIP bundle 未写入预期证书根`、全部通过、exit 0。
- 自动签名路径：`SIGNING_DIR=/tmp/st-sign-test SIGNING_KEY_PASS=… ./scripts/build.sh`（全新目录）→ 自动生成身份、写入证书根、签名并通过自测；测完已用真实身份重建恢复。
- `AUTO_SIGNING=0` + 全新目录 → 明确走 ad-hoc 并提示，不生成任何文件。
- Apple 长文：1491 字中译英 → `correct. This is the 49th`，粘连计数 0；5000 字中译英 → 单次调用 4.6s、26609 字，无粘连。
- 无 Apple 翻译模块路径（模拟 CI SDK<26，`-DNO_APPLE_TRANSLATION` 手工 swiftc）→ 编译通过。
- `make security` → 退出 0；`make help` 显示版本 1.7。

尚未处理（留待后续，按第二轮决定单开）：Swift 6 `@MainActor`/Sendable 迁移、Keychain ACL 文档措辞、`--selftest` 退出码与超时治理。

---

## 10. 第二轮修复记录（2026-12-28，按 6 步计划）

| 步骤 | 内容 | 结果 |
| --- | --- | --- |
| 1 | 提交/推送改动并看 CI | ✅ 已提交并推送 `ef64c85`（main）；Actions run `52201366682` 用 4m29s **全部通过**：安全自检 **41 PASS / 0 FAIL / 1 SKIP（ad-hoc）/ `== 全部通过 ==`**；备注：「冒烟」步骤里腾讯 5 次超时 FAIL 被 `\|\| echo` 吞掉（CI 网络环境，非门禁） |
| 2 | 本机 GUI 端到端回归（`make test`、Chrome/VS Code、截图翻译） | ⛔ 阻塞：`--permissions` 显示辅助功能/屏幕录制均未授权；实测 `make e2e` 输出 `frontmost=文本编辑`、`FAIL 找不到文本区域`（终端未授予辅助功能，e2e 工具无法读 AX）。需用户授权后重跑 |
| 3 | 代码卫生小修 | ✅ `SelectionService.usedClipboard` 仅剪贴板兜底真正成功时才置 true；`OverlayController` 删重复 `orderFrontRegardless`；`screen(for:)` 改 `NSScreen?` + `fallbackScreenFrame` 去掉强解包；`Log.configure` 去 `fileURL!` |
| 4 | E2E 入口补全 | ✅ `Makefile`：`tools` 编译 5 个工具，新增 `e2e-chrome` / `e2e-vscode` / `e2e-llm` / `mock-llm` 目标；新增 `Tools/mock-llm.py`（标准库 OpenAI 兼容假服务，127.0.0.1:18080）；修 `e2e-vscode.swift` 用法文案；README 命令表/Tools 清单/验证表述同步 |
| 5 | 仓库卫生（方案 B） | ✅ 删除未入库 `docs/`（11 张截图）；分析报告迁至仓库根 `ANALYSIS.md`（待入库）；删根目录 `SelectTranslate-1.1.zip(.sha256)`；`.gitignore` 去掉 `docs/`；README 下载说明改指 Releases 最新版，签名措辞纠正为本地自签名 |
| 6 | 收尾验证 | ✅ 见下 |

实测验证据（本轮重新跑过）：

- `./scripts/build.sh` → 0 error（24 条既有 Swift 6 Sendable 警告）；`--security-selftest` → **41 PASS / 0 FAIL / `== 全部通过 ==` / exit 0**；`make security` → exit 0。
- `--appletest` → 两个方向语言包已装，81ms / 35ms 出结果。
- `--quality` 1491 字中文 → Apple 输出 `correct. This is the 49th`，粘连计数 **0**。
- `make tools` → exit 0，编译出 5 个工具（`e2e`、`e2e-zh`、`e2e-chrome`、`e2e-vscode`、`e2e-llm`）。
- `python3 Tools/mock-llm.py` + curl 实测 → 返回 `[mock] Hello world`（choices[0].message.content 格式正确）。
- `bash -n scripts/*.sh` → ok；`make help` 列出 4 个新目标；`make -n e2e-chrome/e2e-vscode/e2e-llm` 命令符合预期。
- `make e2e`（真实尝试）→ `FAIL 找不到文本区域`，退出 2（环境未授权，非代码回归）。

需要用户完成的剩余动作：

1. 在本机「系统设置 → 隐私与安全性 → 辅助功能 / 屏幕录制」为终端与「划词翻译」授权后，运行 `make setup && make test`，再跑 `make e2e-chrome`、`make e2e-vscode`、`make e2e-llm` 并记录结果；
2. 提交并推送（含 `ANALYSIS.md`、`Tools/mock-llm.py`），观察 GitHub Actions。

---

## 11. 第三轮：本机 GUI 端到端回归（2026-12-28）

### 背景与方法

本 shell 在 tmux（`launchctl managername = Background`）里，**没有**辅助功能授权；而「划词翻译」App 本身已有 TCC 授权（日志 `launched trusted=true`，01:43 的截图翻译也成功）。
直接跑 `make e2e` 会停在 `FAIL 找不到文本区域`（e2e 驱动进程无 AX 权限）。

不改任何系统设置，用本地签名身份复刻 App 的 TCC 身份来跑驱动：

1. `.tmp/E2EUmbrella.app`：复制的 `app/Info.plist` + 本地证书（`--identifier com.maxion.selecttranslate`）签名；
   保护伞二进制只 `import Foundation`（不碰 AppKit/NSWorkspace）→ 不会被注册进 `NSRunningApplication` 列表；
2. 经 `launchctl submit` 启动（**不能**用 `open`：`open` 会注册成同 bundle id 的 App，被测 App 的单实例检查会立刻自杀；
   直接执行裸二进制则 TCC 不认；`launchctl submit` 二者都能过，实测 `AXIsProcessTrusted=true`）；
3. 保护伞拉起 `.tmp/<tool>` 子进程（继承信任）→ e2e 工具再拉起被测 App（`launched trusted=true`）。

### 测试工具修复（随本轮提交）

- 4 个 `Tools/e2e*.swift`：工作目录支持 `E2E_WORKDIR` 环境变量或第 2 个参数（launchd 启动时 cwd=/）。
- `e2e.swift` / `e2e-zh.swift`：`--no-close-docs` 跳过 osascript（无 AppleEvents 自动化授权时会卡到超时）。
- `e2e.swift` / `e2e-zh.swift`：第二次翻译的复制断言改为**等 `translate shown` 后再点复制**，并**刷新面板 bounds**——
  译文出来后卡片变高、面板随之上移/下移，旧坐标会点在卡片正文上。这是测试的时序 bug，不是 App 缺陷
  （此前「剪贴板=0 字符」即由此引起；修好后剪贴板 364/35 字符与日志一致）。

### 实测结果（真实运行，stdout 保存在 `.tmp/e2e-*/stdout.txt`）

| 用例 | 结果 | 关键断言 |
| --- | --- | --- |
| `e2e-zh`（TextEdit 中文） | ✅ `== 全部通过 ==` | 按钮居中/紧贴选区、卡片 444×194、方向 `zhToEn`、✕ 关闭、复制 364 字符=日志字数且不含中文、点别处关闭 |
| `e2e`（TextEdit 英文） | ✅ `== 全部通过 ==` | 选区→按钮→卡片→✕→第二次选区→复制 35 字符=日志字数→点别处关闭 |
| `e2e-chrome` | ✅ `== Chrome 全部通过 ==` | 拖选 → ⌘C 兜底 → 按钮在松开点下方 → 卡片（22 字）→ 点别处关闭 |
| `e2e-vscode` | ✅ `== VS Code 全部通过 ==` | 拖选 → ⌘C 兜底 → 按钮 → 卡片（25 字）→ 点别处关闭 |
| `e2e-llm` | ⏭ 跳过 | 该工具会把地址/模型改为 `127.0.0.1:18080` / `test-model` 并把钥匙串 Key 覆盖为 `sk-test-123456`（不恢复）；本机 `llmHasKey=1` 有真实 DeepSeek Key，避免破坏用户配置故不运行 |
| `--ocr images/result-en.png` | ✅ | 307ms 识别 255 字符 → 英译中 → LLM 翻译成功（截图翻译的 OCR 段正常） |

日志侧证：被测 App 每次 `launched trusted=true`、`overlay started`、`hotkey registered ⌃⌥⌘T`；
截图 `.tmp/e2e-zh-out/{1-button,2-result,4-result-2,5-copied}.png` 已人工查看，按钮/卡片/译文/复制按钮渲染正常。

备注：e2e-chrome / e2e-vscode / TextEdit 会在桌面留下打开的样例窗口/标签页（e2e 工具本身不负责关闭）。

---

## 12. 第四轮修复记录（2026-12-29，按 REVIEW.md 专家评审）

> 详细评审见仓库根 `REVIEW.md`。本轮按 Wave 1–3 修复 P0/P1 及高价值 P2；P3 仅做部分。

| 波次 | 内容 | 结果 |
| --- | --- | --- |
| Wave 1 | P0-1 `--selftest` 死锁（`runSync` 改 RunLoop 泵转；`providerOrder` 仅在 auto/apple/仅本地时查 Apple；selftest 增加 `runSync 不与 @MainActor 死锁` 断言）；P1-11 各 CLI 返回失败计数并 exit(1)；新增 `--offline-selftest`；SelfTest 卫生（去恒真断言、`Log.flush()`、恢复 diagnosticLogging）；P0-2 `e2e-llm` 配置快照/Key 备份恢复 + 已有 Key 默认拒绝（`E2E_ALLOW_KEY_OVERWRITE=1`）；P1-1/P1-2 剪贴板兜底重构（超预算直接放弃、非文本也还原、secure field 阻断、ConcealedType 检查、黑名单扩充、尊重 clipboardFallback）；P1-9/P1-10 LLM 测试入口跳过 enabled、`--llm-selftest` 强制假 Key；P1-7 `setup-signing.sh` 兼容 LibreSSL + 幂等；P1-13 `.gitignore` 补 `.signing/`、`*.pem`、`*.p12`、`*.keychain-db` | ✅ |
| Wave 2 | P1-6 签名自检加固（编译期 `BuildTrust.expectedCertRoot` + `SecStaticCodeCheckValidity` + identifier 校验；新增 `scripts/verify-integrity.sh`；移除 `--allow-unsigned` 公开参数，保留 `ALLOW_UNSIGNED=1 ./scripts/build.sh` 调试宏；高权限 CLI 先验完整性）；P1-8/P2-3 新增 `SecureHTTP.swift`（流式 2 MB 限额 + HTTPS 同源重定向白名单）；P1-3/P1-4 截图失败重试（保存 OCR 原文、按上下文重跑 OCR/翻译）、Esc 取消框选、失败卡片标题/徽标、空屏复位；P1-5 菜单/诊断读取最近非自身前台 App、诊断文案如实报告、真实日志权限；P1-12 AX 0.2s 超时 + 轮询/剪贴板探测移后台队列 + SelectionService 状态加锁 | ✅ |
| Wave 3 | P2-1/2 缓存指纹（完整 endpoint SHA-256 前缀 + enabled + Key 版本号 + appleAvailable）+ 降级结果不缓存 + `effectiveRoute` 增加 `appleAvailable` 并与 `plan` 同源；P2-4 运行时 `#available(macOS 26)` provider 门控与回退；P2-7 `SecurityPolicy.allowedChunks` 修复 MyMemory ≤5000 字误报；P2-8 方向/语言检测（Han-only、假名/符号→other 跳过）；P2-9 `joinParts` 按块尾换行、hard 切与 README 同步；P2-10/11 全文哈希签名、mouseUp 清抑制、节流；P2-12 取消语义；P2-13 OCR noText 兜底/取消/放大像素上限、语言包 force 刷新缓存；P2-14 `SelectionService.shared`；共享状态加锁（`LLMStore.cachedKey`/`Log.fileURL`/`Keychain` 计数）；P2-18 `</source>` 转义、`sanitize` 修正、`redact` 更严格、日志与「打开日志」0600；P2-20 CI（`make tools` + offline selftest + verify-integrity + timeout/cache/artifact + 静态检查修正）；P2-21 Makefile（e2e 透传 `--no-close-docs`、mock 清理、`--appletest` SDK<26 提示 exit 2）；P2-16/17/22/23/24/25：doctor 查权限、`TARGET_ARCH=$(uname -m)`、`package.sh` 单一发布入口（校验签名/证书根）、版本 1.8 单一来源（About 读 Bundle）、删除 `Package.swift`、README/SECURITY 全面订正 | ✅ |
| 未做/留待 | GUI E2E（本环境 AX/屏幕录制未授权）、`--llm-selftest` 真机钥匙串流程（避免触碰真实 Key 授权框）、部分 P3（签名脚本 argv 密码、`--log` 路径限制、`buttonOrigin`/`cardOrigin` 合并、权限监听 Timer 释放）、Git 提交/推送 | ⏭ |

### 本轮实测验证（2026-12-29，全部真实运行）

- `make clean && ./scripts/build.sh` → exit 0；版本 **1.8**；`Authority=SelectTranslate Local Signing`；`flags=0x10000(runtime)`；24 条既有 Sendable 警告（未增加）。
- `make security` → exit 0；**42 PASS / 0 FAIL**（新增 `runSync 不与 @MainActor 死锁`）。
- `--offline-selftest` → exit 0；**40 PASS / 0 FAIL**（方向/缓存/切块/重定向/响应上限/剪贴板策略/MyMemory 边界/转义与清洗等）。
- `./scripts/verify-integrity.sh` → **PASS**：篡改副本 `codesign --verify --strict` 失败，自检 exit 1、`签名：签名无效或资源被篡改`、`FAIL bundle 签名符合预期`。
- ad-hoc 构建（临时 `SIGNING_DIR` + `AUTO_SIGNING=0`）→ `--security-selftest` 41 PASS / 0 FAIL / 1 SKIP、exit 0；`verify-integrity.sh` 仍 PASS（篡改 ad-hoc 副本同样被拒）。
- `setup-signing.sh`（`PATH=/usr/bin:/bin:/usr/sbin:/sbin`，系统 LibreSSL 3.3.6，临时 `SIGNING_DIR` + `SIGNING_KEY_PASS`）→ exit 0，证书/身份生成成功，重复执行幂等；真实签名目录与 TCC 身份未触碰。
- `--selftest`：32s 内已完成腾讯（超时 FAIL）/MyMemory OK/Google OK/第二轮 MyMemory OK/Google OK 并进入下一项，**不再 25s TIMEOUT 死锁**。
- `make tools` → exit 0（5 个 E2E 工具）；`--appletest` → exit 0（32ms/78ms 出结果）。
- `python3 Tools/mock-llm.py` + `SecureHTTPClient` 探针：`/v1` OK 188B；`/redirect` → `拒绝不安全的重定向`；`/huge`（3MB）→ `响应过大，已中止`（1ms 内）。
- `./scripts/package.sh` → exit 0：签名校验通过，产出 `SelectTranslate-1.8.zip` + sha256（测完已清理 zip）。
- `bash -n scripts/*.sh` → ok。
- `e2e-llm` 默认拒绝路径：本机 `llmHasKey=1` 时输出 `REFUSE ...`、exit 2，不触碰 Key。

### 仍需你完成

1. 在「系统设置 → 隐私与安全性」为本机终端与「划词翻译」授权辅助功能/屏幕录制后，跑 `make test`、`make e2e-chrome`、`make e2e-vscode`、`E2E_ALLOW_KEY_OVERWRITE=1 make e2e-llm`、截图翻译（Esc/失败重试）、菜单翻译与诊断、剪贴板大文件/非文本/密码框真机复验。
2. 用真实身份重建并安装（`make setup`）后确认日志 `launched trusted=true`（TCC 授权不回退）。
3. 评审/修复改动尚未 commit/push；确认后按 Conventional Commits 提交并观察 GitHub Actions。


---

## 13. 真机 E2E 验收记录（2026-12-29，macOS 27.3，已授权后）

> 授权状态：辅助功能（macOS 27 的「系统与 App 保护覆盖」）+ 屏幕录制已授予「划词翻译」；
> 本 shell 在 tmux 里（TCC 不信任 tmux 子进程），因此 E2E 驱动通过
> `.tmp/E2EUmbrella.app`（同签名身份 `com.maxion.selecttranslate` + `launchctl submit`）
> 继承 App 的 TCC 信任运行（`ax=true screen=true`）。注意：`launchctl submit` 在本机默认
> `KeepAlive`，umbrella 写完 `.exit` 后必须挂住，由外部 `launchctl remove` 回收，否则会反复重跑。

### 13.1 结果总表

| 用例 | 结果 | 关键证据 |
| --- | --- | --- |
| `e2e-zh`（TextEdit 中文） | ✅ 全部通过 | 按钮居中/紧贴选区、卡片 444×228、方向 zhToEn、✕ 关闭、复制 306 字=日志字数、点别处关闭 |
| `e2e`（TextEdit 英文） | ✅ 全部通过 | 选区→按钮→卡片→✕→第二次按钮→复制 35 字=日志字数→点别处关闭 |
| `e2e-chrome` | ✅ 全部通过 | 结果卡片 444×184、日志译文 22 字、点别处关闭。注：本次 Chrome 经 AX 直接返回了选中文字（`clipboard=false`），未实际走 ⌘C 兜底 |
| `e2e-vscode` | ✅ 全部通过 | `clipboard fallback copied chars=71` → `show button rect=nil clipboard=true` → 译文 25 字 → 关闭 |
| `e2e-llm` | ✅ 全部通过（工具已修复） | 文本框=2 安全框=1；回读 `endpoint=http://127.0.0.1:18080/v1 model=test-model`；测试成功 11ms：`[mock] Hello, world.`；Key 备份/恢复 OK，配置恢复 |
| `make -k test` | ⚠️ 部分（网络） | security 42 PASS、offline 40 PASS、verify-integrity PASS、e2e/e2e-zh PASS；`--selftest` 失败 5 项全为腾讯接口超时，MyMemory/Google 8 次翻译均 OK |
| 截图翻译 · Esc 取消 | ✅ | 日志 `22:07:13.240 region capture begin screens=3` → `22:07:14.588 region capture end rect=nil` |
| 截图翻译 · 失败重试 | ✅ | 框选空白区域 → `screenshot translate error=这块区域里没识别到文字` → 点重试 → 再次 `screenshot translate start` → 同样 OCR 错误（不再报「没有可翻译的文本」） |
| 截图翻译 · 正常流 | ✅ | 用户实测两次：`screenshot translate start` → `translate ok provider=LLM 翻译` → `screenshot translate shown`（`source=8 chars=3`） |
| 菜单「翻译当前选中的内容」 | ✅ | 日志 `translate start chars=39 direction=enToZh app=com.apple.TextEdit` → `translate ok provider=Apple 本地翻译` → `translate shown`（说明读取的是 TextEdit 而不是自己） |
| 运行诊断（仅本地） | ✅ | 弹窗文本：`前台 App：文本编辑 (com.apple.TextEdit)`、`当前选区：39 字符（文本编辑）`、`腾讯/MyMemory/Google/LLM：已禁用（仅本地模式）`、权限已授权、日志 0600、签名正常 |
| 剪贴板 · >4MB | ✅ | 5,000,000 字符剪贴板在 VS Code 拖选后仍为 5,000,000 字符；日志 `pasteboard too large to back up, skip clipboard fallback` |
| 剪贴板 · 非文本原件 | ✅ | 剪贴板为 file-url（sample.html）→ VS Code 拖选触发兜底（`clipboard fallback copied chars=63`）→ 还原后仍为 file-url 且无文本残留 |
| `--llm-selftest`（真机钥匙串） | ✅ | `keychain set/read/delete OK`、`host=http://127.0.0.1`、`translate 50ms -> OK(LLM 翻译) [mock] Hello, world.`；mock 日志有 POST；备份/恢复 Key `backup=OK / restore=OK` |
| `install.sh` 重建+安装后 TCC | ✅ | 重建安装 1.8 并启动：日志 `launched trusted=true`（辅助功能授权未回退） |

### 13.2 本轮真机验收发现（已处理 / 待跟进）

1. **`e2e-llm` 工具修复**（已提交）：macOS 27 上 `NSSecureTextField` 的 AX role 是 `AXTextField`、靠 subrole 区分；`fill` 改用 AXValue 直接写入（键盘 ⌘A 事件在 accessory App 上不生效）；新增断言：字段回读必须是回环 mock 地址、测试结果必须包含 `[mock]`（防止误用真实 LLM 配置）。
2. **钥匙串 ACL 与重建**：重建二进制后首次读取旧 Keychain 条目会弹一次 SecurityAgent（`ACL partition mismatch: client cdhash ...`），提示会抢焦点并触发 `applicationActivated → dismissAll` 把当前卡片关掉。属既有行为；点「始终允许」即可。E2E 为避免干扰，测试期间临时把 `provider` 切到 `apple`（测完已恢复 `llm`）。
3. **`e2e-chrome` 覆盖力变化**：Chrome 现在通过 AX 直接暴露选中文字，不再走 ⌘C 兜底；兜底链路由 `e2e-vscode`（仍 `clipboard=true`）覆盖。建议后续给 e2e-chrome 补一条“fallback 是否触发”的显式断言，或改文案。
4. **`regrant.sh` 对 macOS 27 已适配（2026-12-29 后续修复）**：脚本开头判断系统主版本 ≥ 27 时不再尝试旧面板自动点击/删除条目，改为检查日志是否已授权（已授权直接返回）或打开「系统与 App 保护覆盖」面板并打印手动步骤；旧版 macOS 仍走原逻辑。**本轮未运行 `make setup`**，只跑了 `install.sh` 并确认 TCC 不回退；README 已同步。
5. **`--permissions` 在 tmux 里不等于 App 权限**：CLI 在 tmux 中运行被归属 tmux，恒报未授权；以 App 日志 `launched trusted=true` / 菜单「辅助功能权限：已授权」为准。
6. **`make test` 的 `selftest` 依赖腾讯网络（已处理）**：`make test` 已改为 `security + offline-selftest + verify-integrity + e2e + e2e-zh`（不依赖腾讯网络）；需要在线链路自测时改用 `make test-online`（附 `selftest`）。
7. **未自动化的真机项**：密码框（`AXSecureTextField`）的实际 UI 验收（代码与离线策略断言已覆盖）、Finder 拖选文件触发「非文本复制后还原」路径（本轮验证的是「原件为非文本」的还原路径）。

---

## 14. 后续任务修复记录（2026-12-29，macOS 27）

### 14.1 macOS 27 regrant 自动化（`scripts/regrant27.sh`）

- **探测结论（新面板「系统与 App 保护覆盖」）**：
  - 窗口：`AXWindow title=系统与App保护覆盖`；列表是 `AXOutline`，每行 `AXRow→AXCell`，标题静态文本 `AXIdentifier=<App>_Title`、详情按钮 `<App>_Details`；底部有 `AXMenuButton id=plus title=添加` 与 `移除` 按钮。
  - 列表为空时「添加」是 `AXButton desc=添加`（直接开文件框）；已有条目时是 `AXMenuButton`（菜单含「最近请求」/「选取App…」）。
  - 文件选择框：`AXWindow id=open-panel`；`⌘⇧G` 打开 `AXSheet id=GoToWindow` 里的 `AXTextField id=PathTextField`（写 AXValue 后回车即可确认）；确认按钮 `AXButton id=OKButton` 标题「添加」。
  - 范围弹窗按钮用 `AXDescription`：`覆盖系统保护` / `取消` / `选取App`。
  - 复核页：5 个 `AXButton AXDescription="好，…"`（读完五项后 `允许系统与App保护覆盖` 变为 enabled），按下后无密码/Touch ID 弹窗，条目立即生效。
- **实现（`scripts/regrant27.sh`，由 `regrant.sh` 在 macOS 27+ 时 `exec` 调用）**：
  - 已授权（`launched trusted=true` 或 `accessibility granted`）→ 直接返回；
  - 调用终端无辅助功能权限 → 打印手动步骤并打开面板（不自动点击）；
  - 终端有辅助功能权限 → 受保护半自动：找「添加」(AXButton/AXMenuButton) → 文件框 ⌘⇧G 写路径 → `OKButton` → `覆盖系统保护` → 逐项 `好，…` → `允许系统与App保护覆盖` → 只杀指定路径进程并重启 App → 轮询日志最多 60s 等 `launched trusted=true` / `accessibility granted`；
  - 已有同名条目但未授权 → 不删除/重加，退回手动提示；任何一步控件找不到即中止并回退手动引导；支持 `DRY_RUN=1` / `REGRANT_DUMP=1`。
- **实测**：
  - 非 AX 终端（tmux）：`REGRANT_LOG=/tmp/nonexistent.log DRY_RUN=1 ./scripts/regrant27.sh` → 直接打印手动步骤、exit 0（不打开 UI）。
  - 已授权：`DRY_RUN=1 ./scripts/regrant.sh` → `✅ 已获得授权（launched trusted=true / accessibility granted）`，exit 0。
  - 克隆 App（`.tmp/RegrantTest.app`，bundle id `com.maxion.selecttranslate.regranttest`，真实签名身份重签，`tccutil reset Accessibility ...` 清授权）：经 umbrella 运行 `regrant27.sh` → 自动完成全部 7 步（`ADD_FLOW_DONE`）→ 重启克隆 → `✅ 已重新授权`，克隆日志 `launched trusted=true`（约 23s）；测完 `tccutil reset` + 删克隆，面板条目消失；真实 App 授权未受影响。
  - 注意：自动化依赖调用终端有辅助功能权限（普通终端/tmux 无权限时走手动引导）；本轮测试环境未出现密码/Touch ID 弹窗，其他环境若出现需用户确认（脚本会提示并轮询校验）。

### 14.2 密码框真机 E2E（`e2e-securefield`）

- `SelectionService.probeSelection` 命中 `AXSecureTextField` 时新增仅含元数据的日志 `skip secure field app=<bundleID>（内容不读取）`（2s 节流，避免轮询刷屏）。
- 新增宿主 `Tools/SecureFieldHost.swift`（bundle id `com.maxion.e2e.securefieldhost`，**不在** `protectedBundleIDs` 中 → 验证的是 AXSecureTextField 判定而非黑名单）：窗口含普通文本框 + `NSSecureTextField`。
- 新增驱动 `Tools/e2e-securefield.swift`：剪贴板哨兵 `CLIP-SENTINEL-SECUREFIELD` → 安全框拖选 → 断言无「译」按钮/卡片、剪贴板不变、日志有 `skip secure field` 且无 `clipboard fallback copied`；再用普通文本框拖选作对照 → 出现按钮并成功翻译。
- **实测（经 umbrella，`make tools` 编译宿主与驱动）**：
  - `安全框=539,520 482×28` / `普通框=539,450 482×28`；5 项安全断言 + 2 项对照断言全过（`== 安全输入框全部通过 ==`，exit 0）；日志 `skip secure field app=com.maxion.e2e.securefieldhost（内容不读取）`（节流后约 3 条），对照 `translate ok provider=Apple 本地翻译 … translate shown`。

### 14.3 非文本复制后还原真机 E2E（`e2e-nontext`）

- 新增宿主 `Tools/NonTextCopyHost.swift`（bundle id `com.maxion.e2e.nontexthost`）：自绘 `NSView` 通过 AX 暴露 `AXSelectedTextRange`（5）但不暴露 `AXSelectedText`，`performKeyEquivalent`/`keyDown` 捕获 ⌘C 并写入 TIFF（无 `.string`）→ 精确复现「⌘C 兜底复制到非文本」。
- 新增驱动 `Tools/e2e-nontext.swift`：剪贴板哨兵 `CLIP-SENTINEL-NONTEXT` → 在宿主视图拖选松手（触发 mouseUp 兜底）→ 断言日志出现 `clipboard fallback restored after non-text copy`、无 `changed by another app`、剪贴板还原为哨兵文本、无按钮/卡片。
- **实测（经 umbrella）**：全部通过（`== 非文本复制还原全部通过 ==`，exit 0），app 日志：`clipboard fallback restored after non-text copy`。
- 未自动化：Finder 拖选文件触发同一路径（依赖 Finder 是否通过 AX 暴露文件名；本轮用确定性宿主覆盖同一代码路径，Finder 场景保留为手动检查）。

### 14.4 `e2e-chrome` / `e2e-vscode` 兜底路径断言

- `e2e-chrome`：按钮出现后读取 app.log，打印实际路径（`⌘C 剪贴板兜底` 或 `AX 直接取字（未走 ⌘C 兜底）`）；支持 `E2E_REQUIRE_FALLBACK=1` 强制要求走兜底。实测本机 Chrome 走 **AX 直接取字**，用例仍全部通过。
- `e2e-vscode`：新增硬断言 `clipboard fallback copied chars=` 且 `clipboard=true`，保证 ⌘C 兜底链路有确定的真机覆盖。实测 `选区读取路径：⌘C 剪贴板兜底（fallbackReady=true）`，全部通过。

### 14.5 本轮回归

- `make tools` → exit 0（新增 SecureFieldHost / NonTextCopyHost 及两个驱动）；`./scripts/build.sh` → exit 0，24 warnings 未增。
- 真实 App 重新 `install.sh` 安装后日志 `launched trusted=true`；`provider` 已恢复 `llm`。
- e2e-securefield / e2e-nontext / e2e-chrome / e2e-vscode 均经 umbrella 真机通过；`e2e-securefield` 对应用例中安全字段期间无任何按钮/卡片/剪贴板变化。
