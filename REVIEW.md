# SelectTranslate 专家团队评审报告

- **评审对象**：`~/ai-studio/select-translate`，HEAD `e0f733b`（2026-12-28），版本 1.7，工作区干净
- **评审日期**：2026-12-29
- **环境**：macOS 27.3.1 (26C91) / SDK 27.3 / Swift 6.4.4（`-swift-version 5` 模式）/ arm64
- **评审方式**：4 位只读专家子代理独立评审（安全与隐私、架构与代码质量、功能正确性、测试交付与文档）+ 主代理逐条核实（读代码 + 5 项动态实验）
- **范围说明**：本次为**只读评审**，未修改任何产品代码、脚本或测试；只新增本报告文件。此前三轮修复记录见 `ANALYSIS.md`。
- **后续状态（2026-12-29）**：P0/P1 与多数 P2 已按本报告修复，版本 1.8；修复清单与实测证据见 `ANALYSIS.md` 第 12 节。GUI E2E / 真机 Key 流程待授权后复验。

---

## 0. 结论摘要

**一句话**：这是一个完成度高、安全边界意识强、工程化程度在个人工具里属上乘的 macOS 划词翻译 App —— 主链路（选区 → 按钮 → 卡片 → 翻译）可用，安全决策面集中且可自测；但**验证闸门自身已经失效**（`--selftest` 在主线程与 MainActor 互锁、CLI 退出码恒 0、CI 不编译 E2E 工具），并存在**剪贴板兜底丢数据、截图失败重试不可用、Esc 无法取消框选、菜单/诊断读不到用户选区、签名自检不验签、clean 克隆自动签名在 LibreSSL 下必败**等真实缺陷。

**综合评分：6.8 / 10**（可发布前需清掉 2 个 P0 + 13 个 P1）

| 维度 | 评分 | 评语 |
| --- | --- | --- |
| 架构与代码质量 | B+（7.5） | 纯函数决策面干净（`ProviderPlan`/`TextChunker`/`detect`/`SecurityPolicy`）；但 `OverlayController`/`AppDelegate` 双 god-object、隐式单例与线程隔离模型是最大结构风险 |
| 安全与隐私 | B（7.0） | HTTPS/上限/钥匙串/日志/仅本地等设计成熟；但签名自检不验证签名有效性、剪贴板兜底绕过 secure field、2 MB 上限事后检查、重定向未校验 |
| 功能正确性 | C+（6.5） | 主链路正常；截图失败重试、Esc 取消框选、菜单翻译/诊断、缓存指纹、方向检测、MyMemory 分块上限有明确 bug |
| 测试与 CI | C（6.0） | `--security-selftest` 是唯一真门禁；`--selftest` 死锁且恒 exit 0，CI 冒烟永远绿，CI 不编译 `Tools/`，`make e2e-llm` 会破坏用户真实 Key |
| 文档与交付 | C+（6.5） | README 信息丰富但多处漂移（About 仍写 1.2、`package.sh` 仍 1.2、`make doctor` 不查授权、Releases 徽章悬空、ANALYSIS 数字过期） |

**发布前必须先处理的 5 件事**
1. 修 `--selftest` 的 MainActor/信号量死锁，并让所有 CLI 失败返回非零；去掉 CI 的 `|| echo`。
2. 给 `make e2e-llm` 加 Key/配置快照与恢复（或检测到已有 Key 默认拒绝运行）。
3. 修剪贴板兜底的两条数据丢失路径（>4 MB 清空 / 非文本覆盖）。
4. 修 `测试连接` 依赖「启用 LLM」开关的问题；修 `setup-signing.sh` 在系统 LibreSSL 下的 `-legacy` 失败。
5. 修签名自检（`SecStaticCodeCheckValidity`）与截图翻译失败重试 / Esc 取消框选 / 菜单翻译与诊断先自激活。

---

## 1. 评审团队与方法

| 专家 | 职责 | 覆盖范围 | 产出 |
| --- | --- | --- | --- |
| 安全与隐私专家 | 威胁模型、密钥/钥匙串、网络、签名、日志、剪贴板安全 | `SecurityPolicy`/`SecurityCheck`/`Keychain`/`LLMTranslator`/`LLMSettings*`/`Log`/`SelectionService`/`ScreenCapture` + 签名脚本 + `SECURITY.md` + CI | 声明核对表 18 项、High 3 / Medium 4 / Low 9 |
| 架构与代码质量专家 | 模块边界、并发/生命周期、健壮性、可维护性 | `Sources/SelectTranslate/` 全部 21 文件 + `Package.swift` | Critical 2 / High 4 / Medium 9 / Low 4 |
| 功能正确性专家 | 路由/缓存/分块/方向/交互链路/边界条件 | 全部 Sources（重点 Translator、Apple/LLM、OCR、Overlay、Selection、菜单与诊断） | High 5 / Medium 11 / Low 14 |
| 测试交付与文档专家 | 测试体系、CI、脚本、版本、发布、文档、仓库卫生 | `Makefile`、`scripts/*`、CI、`Info.plist`、README/SECURITY/ANALYSIS、Tools、git 历史 | Critical 1 / High 4 / Medium 8 / Low 8 |

**主代理复核**：对专家提出的 P0/P1 断言逐条回到源码核对，并做了 5 个动态实验；专家间互相矛盾或夸大之处已在 §7 修正（例如「重定向会转发 Authorization」经实测**不成立**）。

### 1.1 基线验证（本次实跑）

| 命令 | 结果 |
| --- | --- |
| `./scripts/build.sh` | ✅ exit 0；产物 1.7；`Authority=SelectTranslate Local Signing`；`flags=0x10000(runtime)`；证书根 `799E9E54…`；**24 条 Swift 6 Sendable 警告** |
| `make security`（build + `--security-selftest`） | ✅ exit 0；**41 PASS / 0 FAIL / 0 SKIP**；签名项 PASS |
| `--appletest` | ✅ 两个方向语言包已装，78ms / 32ms 出结果 |
| `make tools` | ✅ exit 0，5 个 E2E 工具编译成功 |
| `--permissions` | ⚠️ 辅助功能：未授权；屏幕录制：未授权（本 shell 环境未授权，GUI E2E 无法在此复验） |
| `bash -n scripts/*.sh` | ✅ ok |

### 1.2 动态实验（本次实跑）

| 实验 | 命令/方法 | 结果 |
| --- | --- | --- |
| **E1 `--selftest` 死锁** | 27.5s 内用 pty 捕获 `dist/.../SelectTranslate --selftest` 输出 | 27.5s 仅完成第一次 25s 超时：`[腾讯翻译 · 英译中] → TIMEOUT(25s)`，第二条刚开始。**证明不是网络慢，而是 MainActor 饥饿** |
| **E2 篡改资源绕过签名自检** | 复制 `dist` 为 `.tmp/Tamper.app`，向 `Contents/Resources/AppIcon.icns` 追加字节 | `codesign --verify --strict` 报 `a sealed resource is missing or invalid`；副本跑 `--security-selftest` 仍输出 `签名正常` + `PASS bundle 签名符合预期`、exit 0 |
| **E3 预期证书根可改** | 复制后把 `Info.plist` 的 `STExpectedCertRoot` 改成全 0 | `--security-selftest` → `FAIL bundle 签名符合预期`、exit 1（说明只比对字符串） |
| **E4 307 重定向** | 本地两个 HTTP 服务，`URLSession` POST 带 `Authorization` 到 18091 返回 307 → 18092 | body 原样重发到新地址；**`Authorization` 头被 URLSession 剥离（`auth=None`）** |
| **E5 LibreSSL** | `/usr/bin/openssl version`；`/usr/bin/openssl pkcs12 -export -legacy …` | 系统 `/usr/bin/openssl` = **LibreSSL 3.3.6**，报 `unknown option '-legacy'`；PATH 上的 `openssl` 是 Homebrew OpenSSL 4.1.0（本机成功只因装了它） |

---

## 2. 发现：P0（阻断发布 / 破坏数据，立即修）

### P0-1 `--selftest` 在 macOS 26+ SDK 构建下必然死锁，且离开码恒 0
- **位置**：`Sources/SelectTranslate/SelfTest.swift:43-61`（`runSync` 第 57 行 `semaphore.wait`）、`Translator.swift:96-103`（第 102 行**无条件** `await AppleTranslator.isInstalled`）、`AppleTranslator.swift:7,37`（整体 `@MainActor`）、`main.swift:56-58`（`exit(0)`）、`.github/workflows/build.yml:70`（`|| echo`）
- **核实**：实测（E1）+ 代码确认
- **机制**：`runSync` 在主线程 `semaphore.wait`；内部 `Task`（非隔离）执行 `Translator.translate` → `providerOrder` 无条件 `await` `@MainActor` 的 `AppleTranslator.isInstalled`。MainActor 作业需要主线程 RunLoop 泵转，主线程被信号量堵死 → 每次都等到 25s/45s 超时。即使显式指定腾讯/Google 也一样。
- **影响**：`--selftest` 的 12 次服务调用 + 1 次长文调用全部 `TIMEOUT`，`make selftest` / `make test` 白跑约 6 分钟且无任何失败信号。`ANALYSIS.md §4` 把该现象归因为「腾讯/Google 网络超时/代理未生效」是**误判**。
- **修复**：
  1. `providerOrder` 只在 `preferred == .auto || preferred == .apple || !Settings.networkTranslation` 时查询 Apple 可用性；
  2. `AppleTranslator.status/isInstalled` 改 `nonisolated`（`statusCache` 用 `NSLock` 或独立 actor 保护），只让 `translate` 留在 `@MainActor`；
  3. `runSync` 改为 `runQualityTranslate` 那套 RunLoop 泵转（`SelfTest.swift:114-141`），或 CLI 用 async main；
  4. 让 `--selftest` 返回失败计数并 `exit(1)`（见 P1-11）；CI 去掉 `|| echo`。
- **置信度**：98（已实测）

### P0-2 `make e2e-llm` 不可逆覆盖用户真实 API Key 与 LLM 配置
- **位置**：`Tools/e2e-llm.swift:117-127`（填 `http://127.0.0.1:18080/v1`、`test-model`、`sk-test-123456` 后保存）、`:86`（先 `terminate()` 用户正在运行的 App）、`Makefile:103-111`、`README.md:207`
- **核实**：代码确认
- **问题**：保存路径 `LLMSettingsWindow.swift:154-168` → `LLMStore.saveKey` → `Keychain.set` 先删后写直接覆盖；全文件无任何恢复逻辑；测试结束也不关闭被测 App。README/Makefile 只说「需先 make install」，没有警告；只有 `ANALYSIS.md:246` 私下记录了该风险并因此跳过运行。
- **影响**：开发者一跑 `make e2e-llm`，真实 DeepSeek/OpenAI Key 即被 `sk-test-123456` 覆盖，端点/模型/开关也被改为测试值，之后长文本翻译先撞 127.0.0.1 连接拒绝；用户配置不可恢复。
- **修复**：
  1. 测试开始快照 `LLMStore` 配置（`presetID/endpoint/model/enabled/hasSavedKey`），结束时（`defer` + 信号处理）回填并恢复 Key（用 `Keychain.read` 备份到内存，不落盘）；
  2. 或使用独立 `service` 的测试 Key（`Keychain.set(..., service:)` 已支持），或在 `llmHasKey=1` 时默认拒绝运行、要求 `E2E_ALLOW_KEY_OVERWRITE=1`；
  3. 结束时关闭被测 App；`Makefile`/`README` 写明风险。
- **置信度**：95

---

## 3. 发现：P1（发布前必须修）

### P1-1 剪贴板兜底两条路径会丢用户数据
- **位置**：`Sources/SelectTranslate/SelectionService.swift:259-303`（`canRestore` 273；`clearContents` 290；`stillOurs` 287）
- **核实**：代码确认
- **路径 A（>4 MB）**：原剪贴板超过 `maxPasteboardBytes`（4 MB，`SecurityPolicy.swift:19`）→ `canRestore = false`；仍发 ⌘C 并读到文本 → `stillOurs = true` → 第 290 行 `clearContents()`，但 `if canRestore` 不成立 → **原剪贴板被清空、什么也没写回**。注释写「只拷贝不还原」与实现相反。
- **路径 B（非文本）**：在 Finder 拖选文件、Preview 拖选图片等触发兜底 → ⌘C 写入非文本 → `copied = pasteboard.string(forType: .string)` 为 `nil` → `stillOurs` 为 false → 日志误报「changed by another app, skip restore」→ **原剪贴板被文件/图片覆盖且不还原**。
- **影响**：与 README:175 / README:319 / SECURITY.md:35「读完原样还原，不会污染剪贴板」的无条件承诺直接冲突；复制大图后划词会静默清空剪贴板。
- **修复**：备份超预算时不要发起兜底（在 `sendCopyKeystroke()` 前直接返回，或先估算大小再决定）；用 `changeCount` 增量判定「本次 ⌘C 是否改动了剪贴板」，即使 `string` 为 nil 也要还原；无法还原时不要调用 `clearContents()`；补一条 >4 MB / 非文本的回归用例。
- **置信度**：95

### P1-2 ⌘C 兜底绕过「安全输入字段」判定
- **位置**：`SelectionService.swift:62`（secure field 直接 `return nil`）、`:118-132`（拿到 nil 后继续兜底）、`:249-259`（只有全局 `IsSecureEventInputEnabled()` + 8 个黑名单）；`OverlayController.swift:161`
- **核实**：代码确认；GUI 未复现（本环境无 AX 授权）
- **问题**：`currentSelection` 在 `AXSecureTextField` 上返回 nil 后，`currentSelectionAfterMouseUp` 会继续模拟 ⌘C；这条路径不再检查焦点元素是否 secure field。未列入黑名单、且未开启 secure event input 的密码字段（自研 App、部分 Electron/网页表单）拖选后可能被复制进剪贴板、弹出按钮、点击后作为待翻译文本发给第三方服务。
- **修复**：让 `currentSelection` 返回原因枚举（`secureField`/`noSelection`/`noFocused`），`secureField` 时禁止兜底；兜底前重新检查焦点元素；把黑名单补全常见密码管理器；读取剪贴板前检查 `org.nspasteboard.ConcealedType`/`TransientType`；文档如实说明黑名单无法穷举。
- **置信度**：82

### P1-3 截图翻译失败后的「重试」永远失败，OCR 原文丢失
- **位置**：`OverlayController.swift:286-289`（`retryTapped` 用 `activeSelection`）、`:294-346`（`translateScreenshot` 只存 `text: ""` 的虚拟 anchor）；`OverlayViews.swift:194-206`（失败无条件显示重试、默认方向 `.enToZh`）
- **核实**：代码确认
- **问题**：截图 OCR 或翻译失败后点「重试」→ `startTranslation(for: anchor)` → `Translator.translate("")` 立即抛 `emptyInput` → 卡片变成「没有可翻译的文本」；原始图片/OCR 文本均未保存，无法重跑。失败卡片还会把标题重置成「翻译」并显示错误的「英 → 中」徽标。
- **修复**：保存截图上下文（image / rect / OCR 文本 / `isScreenshot`），`retryTapped` 按模式分派（重跑 OCR 或重译已识别文本）；失败卡片保留 `sourceText`；`configureFailure` 增加可选 `direction`/`title`，截图失败隐藏徽标。
- **置信度**：96

### P1-4 Esc 无法取消截图框选
- **位置**：`OverlayController.swift:169-173`（local key monitor 对所有 Esc 调 `dismissAll` 并 `return nil`）、`RegionCapture.swift:83-89`（`RegionCaptureWindow.keyDown` 自己处理 Esc，但永远收不到）
- **核实**：代码确认；GUI 未复验（本环境未授权屏幕录制）
- **问题**：`OverlayController` 的 local key monitor 先于窗口 `keyDown` 截获 Esc 并吞掉事件；框选遮罩保持 `active=true`，只能靠鼠标点一下或拖选退出。与 README:110「按 Esc 取消框选」不符。
- **修复**：key monitor 中先判断 `RegionCaptureController.shared.isActive`，是则调用 `RegionCaptureController.shared.cancel()` 并返回 nil（或直接返回 event 交给窗口处理）。
- **置信度**：92

### P1-5 菜单「翻译当前选中的内容」与「运行诊断」先激活自身 → 读不到用户选区
- **位置**：`AppDelegate.swift:239-241`、`:381-400`（`runDiagnostics` 先 `NSApp.activate`，之后读 `frontmostApplication` 与选区）；`SelectionService.swift:43-45`（`pid == myPID` 直接返回 nil）
- **核实**：代码确认（诊断 92；菜单需真机确认 80）
- **问题**：`runDiagnostics` 一开头 `NSApp.activate(ignoringOtherApps: true)`，随后 `NSWorkspace.shared.frontmostApplication` 读到的就是本 App；`SelectionService` 又排除自身 pid → 诊断里「前台 App」恒为 `com.maxion.selecttranslate`、「当前选区」恒为「未检测到」。菜单路径同样在读取前调用 `NSApp.activate`。
- **修复**：在激活自身**之前**捕获目标 App（或在 `menuWillOpen`/`NSWorkspace.didActivateApplicationNotification` 里持续记录最近非自身前台 App 的 pid + AX 元素），让 `currentSelection` 支持传入目标 pid；激活自身放到展示 `NSAlert` 之前。
- **置信度**：诊断 92 / 菜单 80（需 GUI 复验）

### P1-6 签名完整性自检不验证签名有效性（实测：篡改资源仍通过）
- **位置**：`SecurityCheck.swift:25-35, 43-68`（只 `SecStaticCodeCreateWithPath` + `SecCodeCopySigningInformation` 取证书 SHA-1，从未 `SecStaticCodeCheckValidity`；`!isBundled` 直接返回「符合预期」）；`AppDelegate.swift:42-55`；`main.swift:79-95`（CLI 全部先于完整性检查退出）；`--allow-unsigned` 后门
- **核实**：实测（E2/E3）
- **问题**：
  1. E2 证明：篡改资源后 `codesign --verify --strict` 明确失败，但 `--security-selftest` 仍报「签名正常 / PASS」、exit 0；
  2. 预期证书根存在**可被重签名者修改**的 `Info.plist`（E3 证明只比字符串）——重签并改 plist 即自洽；
  3. 非 `.app` 直接放行；`--allow-unsigned` 一行参数关掉受限模式；`--capture`/`--ocr`/`--axtest` 等 CLI 模式在完整性检查之前就 `exit`。
- **影响**：与 SECURITY.md:33,55、README:321「重打包副本进入受限模式」的承诺有差距。实际兜底还有 macOS TCC/内核签名校验，因此不是可直接 RCE 的 Critical，但作为已宣称的安全控制是失效的。
- **修复**：把预期证书根与 bundle identifier 编译进二进制（源码常量或 build `-D` 注入）；`integrity()` 前先 `SecStaticCodeCheckValidity(code, [.checkAllArchitectures, .strictValidate], nil)`；`!isBundled` 不应视为受信（裸二进制只用于调试）；删除 `--allow-unsigned`（或 `#if DEBUG` + 环境变量）；高权限 CLI 子命令先做完整性校验；`--security-selftest` 增加「篡改资源必须 FAIL」用例。
- **置信度**：95（已实测）

### P1-7 干净 CLT-only 环境自动签名必败（LibreSSL 不认 `-legacy`），且失败后半成品导致无法自愈
- **位置**：`scripts/setup-signing.sh:63-74`（`openssl pkcs12 -export -legacy … 2>/dev/null`）、`:86`（`security import identity.p12`）；`scripts/build.sh:96-102`
- **核实**：实测（E5）+ 代码确认
- **问题**：系统 `/usr/bin/openssl` 是 LibreSSL 3.3.6，没有 `-legacy` 选项（实测报 `unknown option '-legacy'`）；脚本调用 PATH 里的裸 `openssl`，只有装了 Homebrew OpenSSL 才能过（本机即如此）。错误被 `2>/dev/null` 吞掉，`set -e` 静默中止；`cert.pem` 已生成但 `identity.p12` 缺失，重跑时 `[[ ! -f cert.pem ]]` 为假跳过生成 → `security import` 找不到 p12 → **永久卡死，只能手动删 `cert.pem`**。
- **影响**：README:14-16「无需 Xcode，只要 Command Line Tools」+ README:66-68「全新克隆 build.sh 自动生成签名身份」在 CLT-only 机器上不成立；回退 ad-hoc → App 进受限模式，反复 `make setup` 也修不好，且没有任何错误信息。
- **修复**：按能力探测决定是否传 `-legacy`（`openssl pkcs12 -help 2>&1 | grep -q -- '-legacy'`）；去掉 `2>/dev/null`，失败时打印可操作的错误（缺少 OpenSSL 3）；判据改为 `[[ ! -f cert.pem || ! -f identity.p12 ]]`，失败时清理半成品保证幂等；`build.sh` 失败时打印 stderr 而非只吞掉。
- **置信度**：95（已实测）

### P1-8 2 MB 响应上限在整包下载完成后才检查
- **位置**：`Translator.swift:478-482`、`LLMTranslator.swift:59,78`（`session.data(for:)` 后 `guard data.count <= SecurityPolicy.maxResponseBytes`）
- **核实**：代码确认（两位专家独立提出）
- **问题**：`URLSession.data(for:)` 先把完整响应体缓冲进内存；异常/被劫持/出错的服务端返回几百 MB 页面时，App 先收完再丢弃，`SecurityPolicy` 注释「防止超大响应打爆内存」实际失效；SECURITY.md:48 / README:297 的「超限丢弃」只是解析前丢弃。
- **修复**：改用 `session.bytes(for:)` 流式累计字节，超限立即 `break`/取消；或 `URLSessionDataDelegate` 在 `didReceive data` 里累计超限 `task.cancel()`；`expectedContentLength` 作为提前拒绝线索；补本地 mock 洪泛响应自测。
- **置信度**：95

### P1-9 「测试连接」在未勾选「启用 LLM 翻译」时必然失败
- **位置**：`LLMSettingsWindow.swift:193-201`（`testTapped` 先 `saveTapped()`；`:154-159` 把 `enabled` 写成复选框当前状态）、`LLMTranslator.swift:14-20`（`guard LLMStore.enabled`）；`Tools/e2e-llm.swift:117-133`（工具流程不勾选启用）
- **核实**：代码确认
- **问题**：`LLMStore.enabled` 默认 false（`LLMSettings.swift:29-32`）；用户填完地址/模型/Key 不勾选启用直接点「测试连接」→ 保存后立即被 `LLMTranslator` 拒绝，提示「还没开启 LLM 翻译（菜单：翻译服务 → LLM 翻译）」——诊断按钮在最需要它时不可用，且指向错误位置。`make e2e-llm` 同样按此流程驱动，因此必失败。
- **修复**：`LLMTranslator` 增加不检查 `LLMStore.enabled` 的测试入口（或参数 `requireEnabled: Bool = true`），`testTapped` 走该入口；或测试成功后自动把启用开关置 on 并同步 UI。
- **置信度**：97

### P1-10 `--llm-selftest` 在用户已有 Key 时把真实 Key 明文发往 `127.0.0.1:18080`
- **位置**：`SelfTest.swift:374-395`（`if !hadUserKey { saveKey("sk-test-…") }`，随后把 endpoint 改成 `http://127.0.0.1:18080/v1` 并发起真实翻译）、`LLMTranslator.swift:21-26`（`LLMStore.apiKey` 读出真实 Key 放进 `Authorization: Bearer`）；对照 `SECURITY.md:78`「`--llm-selftest` 使用假 Key」
- **核实**：代码确认
- **影响**：用户已配置真实 Key 时，运行 README 推荐的 `--llm-selftest` 会把真实 Key 经明文 HTTP 发给本机 18080；该端口无归属保护，同机任意进程先监听即可拿到 Key。文档描述与实现相反。
- **修复**：无论是否已有 Key，自测都只用假 Key（临时覆盖后恢复，或注入测试 Key/engine）；如确需真实请求，用不可预测端口 + 明确交互确认，并修正 SECURITY.md。
- **置信度**：90

### P1-11 除 `--security-selftest` 外，CLI 子命令失败也恒 `exit(0)`
- **位置**：`main.swift:16-18,21-23,56-58,79-81,84-91`；`.github/workflows/build.yml:70`
- **核实**：代码确认
- **问题**：`--selftest`/`--quality`/`--llmtest`/`--llm-selftest`/`--ocr`/`--capture`/`--axtest` 内部只 `print("FAIL …")`，`main.swift` 无条件 `exit(0)`。`make selftest`、`make test`、CI 冒烟都不具备门禁能力；再叠加 P0-1，`make test` 会在全部 TIMEOUT 的情况下「成功」。
- **修复**：各 `run*` 返回失败计数或 `Bool`，`exit(rc == 0 ? 0 : 1)`；`--ocr` 加进 Makefile；CI 要么把 `--selftest` 变硬门禁，要么删掉该步骤并改文档，不要保留永远绿的步骤。
- **置信度**：96

### P1-12 AX 查询无超时且在主线程，剪贴板兜底可阻塞主线程最长 ~500 ms
- **位置**：`OverlayController.swift:107`（0.7s Timer 挂 `RunLoop.main`）、`SelectionService.swift:42-112`（主线程串行跨进程 AX IPC，全仓无 `AXUIElementSetMessagingTimeout`）、`:278-284`（`usleep(20_000)` × 25）、`:321`（`usleep(12_000)`）
- **核实**：代码确认（两位专家独立提出）
- **影响**：前台 App 无响应/繁忙（Electron、重页面）时 AX 调用可挂数秒，菜单栏 UI、按钮、浮层全部卡死；正常兜底也会冻结主线程几十到 500 ms。`AppDelegate` 菜单动作与 `runDiagnostics` 同样在主线程走这条路径。
- **修复**：对每个 AX 元素调用 `AXUIElementSetMessagingTimeout(element, 0.2)`；把 AX 探测与 ⌘C 兜底移出主线程（后台串行队列/`Task.detached`），结果回主线程发布并检查状态；剪贴板等待改为 RunLoop 泵转或 async sleep + `changeCount` 轮询。
- **置信度**：90

### P1-13 `.gitignore` 丢失 `.signing/`，签名私钥存在误提交风险
- **位置**：`.gitignore:1-6`（无 `.signing/`）；`git show 30975a6 -- .gitignore`（该提交删掉了 `.signing/` 行）；`scripts/setup-signing.sh:29`（仍在迁移仓库内旧 `.signing/`，旧密码固定为 `selecttranslate-local`）
- **核实**：git 历史实测；`git log --all` 未发现 `.signing/` 曾入库（历史目前干净）
- **影响**：仍保留旧 `.signing/` 的克隆、或手动 `SIGNING_DIR=.signing` 的构建，一旦 `git add -A` 就会把私钥提交，且不可逆；SECURITY.md:13-16 的承诺只剩「用户记得不 add」。
- **修复**：`.gitignore` 补 `.signing/`、`signing/`、`*.pem`、`*.p12`、`*.keychain-db`、`*.key`；迁移后清理/提示删除 `.signing/`。
- **置信度**：90

---

## 4. 发现：P2（应该修）

### 4.1 功能正确性

- **P2-1 缓存键/缓存策略不完整**（`Translator.swift:63-68, 122-133`；`LLMSettings.swift:134-138`）
  `llmFingerprint = hostDescription(scheme://host) | model | hasSavedKey`：**丢端口与路径**、不含 `LLMStore.enabled`、不含 Key 身份（换 Key 仍 `"key"`）、不含 Apple 语言包可用状态；配置/语言包变化后仍命中旧缓存。另降级成功的结果以原始 key 缓存（不区分 `preferred` 与实际 provider），瞬时失败会把低优先级结果固化 80 条缓存周期。→ key 用完整 endpoint 不可逆哈希 + enabled + Key 哈希前缀 + appleAvailable；保存配置/装完语言包清 cache；降级结果加短 TTL 或标记。核实：代码确认（95）。
- **P2-2 「当前生效」文案与实际路由不一致**（`Translator.swift:161-185` vs `:187-234`）
  `effectiveRoute` 不接收 `appleAvailable`：未装语言包/macOS<26 时仍显示「短文本 → Apple 本地」；「仅本地 + 指定 LLM」文案说「→ Apple 本地」，而 `plan` 直接 `.failure("LLM 属于联网服务，已拒绝")`。→ `effectiveRoute` 增加 `appleAvailable` 参数并与 `plan` 同源；统一 `.llm` 在仅本地下的规则。核实：代码确认（95）。
- **P2-3 重定向未校验**（`Translator.swift:474-490`、`LLMTranslator.swift:44-84`；全仓无 `willPerformHTTPRedirection`/`URLSessionTaskDelegate`）
  实测 E4：307 会把 POST body 原样重发到新地址；`Authorization` 被 URLSession 剥离（**未泄露 Key**）。风险是「只允许 HTTPS」的承诺依赖 URLSession/ATS 默认行为，服务端 3xx 可把原文重发到跨源地址（若 ATS 未拦截 http 即明文）。→ 给两个 session 加 delegate，校验 `newRequest.url` 仍满足 HTTPS（LLM 还需同 host），不满足则取消并剥离敏感头。核实：实测+代码（90）。
- **P2-4 macOS 13–15 上仍可选 Apple 本地翻译，选中后必失败且不降级**（`Settings.swift:34-45`；`Translator.swift:224, 263-270`）
  `isSupportedInThisBuild` 只看编译宏 `NO_APPLE_TRANSLATION`，不做运行时 `#available` 判断；README 声明支持 macOS 13+。→ 运行时不支持时禁用该菜单项或自动回退 `.auto`。核实：代码确认（95）。
- **P2-5 受限模式仍读选区/剪贴板，且会把 `translating` 永久卡在 true**（`OverlayController.swift:498-506, 352-354`；`SelectionService.swift:81-94`）
  `translateCurrentSelectionForMenu` 先读 AX/剪贴板并 `translating = true`，随后 `startTranslation` 在 `guard !isBlockedForIntegrity` 早退 → 没有卡片、状态不复位。菜单路径的 `currentSelection(useClipboardFallback: true)` 还不检查 `Settings.clipboardFallback` 开关。→ 入口先检查锁定态；把 `translating = true` 移到 guard 之后；兜底条件纳入 `Settings.clipboardFallback`。核实：代码确认（95）。
- **P2-6 诊断结果误导**（`AppDelegate.swift:388, 423-430`）
  仅本地模式下对腾讯/MyMemory 仍调 `translate`，`plan` 实际降级到 Apple 并成功，诊断却打印「腾讯翻译：可用」「MyMemory：可用」；未检查 Google/LLM；「权限 0600」是硬编码文案而非读取实际权限。→ 仅本地时输出「已禁用」；校验 `result.provider` 与实际一致；补 Google/LLM 或修正 README；权限读实际值。核实：代码确认（95）。
- **P2-7 MyMemory 20 块上限会在 ≤5000 字合法输入上误报「文本过长」**（`Translator.swift:277, 291-294`；`SecurityPolicy.swift:10`）
  MyMemory `limit=420`，`TextChunker` 每块最多装 `limit/2+1` 的单句，约 4500–5000 字含 211 字长句时块数 > 20，先于网络请求直接抛「文本过长（5000 字）」。→ 按 `limit` 反算允许块数或提高上限，错误文案给出实际块数。核实：代码确认（90）。
- **P2-8 方向检测误判**（`Settings.swift:93-109`）
  把 `0x3000-0x303F`/`0xFF00-0xFFEF` 标点全角计为 cjk、不识别假名、纯数字/符号也会翻译；例「使用 URLSession 的 delegate 回调处理 JSON 数据」按 2:1 加权得 18<22 → 误判 `enToZh`；日文假名被当英文或中文。→ 只统计 Han 表意文字、排除标点；处理假名；数字/符号不计；补充测试用例。核实：代码确认（90）。
- **P2-9 `joinParts` 与硬切边界**（`Translator.swift:306-320, 552-570`；README:153）
  `joinParts` 只要 source 含 `\n` 就对**所有**块间用 `\n`，长句跨块时句中插换行，中译英也不补空格；无标点/空格超长串 `hard` 硬切，与 README「不会把单词或汉字词切成两半」不符。→ 按块边界元数据决定分隔符；CJK 退化按字符/词边界切或修正文档。核实：代码确认（95）。
- **P2-10 「关闭后 30s 内重选同一段不再弹按钮」+ 160 字前缀碰撞**（`OverlayController.swift:238-246, 491-494`）
  `dismissedSignature = pid|前160字`，30s 内同一签名直接 return（即使中间选区清空、用户重新选择）；选区扩展但前 160 字不变时签名相同 → 不更新 `lastSelection`，翻译的是旧文本。→ 签名用 `pid + count + 全文哈希`；检测到选区为 nil 或新的 mouseUp 时清除 dismissed；把 30s 缩短为 0.5–1s 抖动保护。核实：代码确认（90）。
- **P2-11 快速连选 0.7s 节流会让按钮停留在旧选区**（`SelectionService.swift:129-130`；`OverlayController.swift:225-230`）
  mouseUp 后 0.12s 的探测若命中 0.7s 节流返回 nil，而 `buttonPanel.isVisible && lastSelection.usedClipboard` 分支直接 return，按钮保留旧文本；若第一次未弹按钮，B 完全无按钮。→ mouseUp 显式检查绕过节流或记录 pending 重试一次；节流命中 nil 时不要沿用旧按钮。核实：代码确认（90）。
- **P2-12 取消/重试语义不严**（`Translator.swift:83-89`；`OverlayController.swift:286, 319-323, 498-505`）
  `Translator` 捕获 `CancellationError` 继续尝试下一个 provider；`Task.detached` 的 OCR 不随 `translateTask.cancel()` 取消；`retryTapped`/菜单入口绕过 `translating` 守卫且不取消旧任务。→ catch 中检测 `Task.isCancelled` 立即抛；去掉 `Task.detached` 并在 OCR 每级重试前 `Task.checkCancellation()`；统一入口 guard + cancel 旧任务。核实：代码确认（88）。
- **P2-13 OCR `noText` 直接抛，跳过 README 承诺的 fast-upscaled 兜底**（`TextRecognizer.swift:28-40`；README:120）
  只有 Vision 引擎抛错才走三级兜底；accurate 返回空 `noText` 立即抛。→ 首轮 `noText` 存为 lastError 继续尝试 fast-upscaled；或修正 README。`AppleLanguagePackWindow.swift:41-47` 的 `refresh(force: true)` 也未清除 3s 状态缓存（`AppleTranslator.swift:12-42`）。核实：代码确认（88）。
- **P2-14 三个 `SelectionService` 实例各自维护剪贴板节流状态**（`AppDelegate.swift:12, 400`；`OverlayController.swift:38`）
  菜单路径与轮询路径节流/缓存互不共享，0.7s 内可能重复 ⌘C。→ 单一共享实例由父级注入。核实：代码确认（80）。
- **P2-15 截图相关 UI 细节**：`Retry` 后 `configureFailure` 默认 `.enToZh` 徽标（见 P1-3）；`TextRecognizer.upscaled` 无总像素上限，细长选区可能放大到 ~150 MB 位图（`TextRecognizer.swift:70-89`）；`RegionCapture.begin` 在 `NSScreen.screens` 为空时 `active` 永久卡 true（`RegionCapture.swift:15-33`，78）。

### 4.2 安全与隐私（P2 级）

- **P2-16 Keychain 主路径未设 `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`**（`Keychain.swift:72-84`）
  ACL 分支成功时只设 `kSecAttrAccess`；只有 `errSecParam` 回退才设 accessible。README:322 / SECURITY.md:73 的「仅本机、解锁后可用」只在回退路径成立（登录钥匙串默认不同步 iCloud，实际风险低）。→ 补属性或修正文档，补自测断言。核实：代码确认（90）。
- **P2-17 签名脚本把 keychain 密码放进 argv，且 `-T /usr/bin/security` 过宽**（`scripts/setup-signing.sh:43-45, 55-59, 73, 79-88`；`scripts/build.sh:84`）
  同用户任意进程可免授权通过 `/usr/bin/security find-generic-password` 读取签名 keychain 密码；`ps` 可见密码参数。SECURITY.md:16「只有能读主目录且解锁登录钥匙串的人才能冒充」措辞过强。→ 密码改 stdin/环境变量传入；只保留 `-T /usr/bin/codesign`；`umask 077`；文档如实描述边界。核实：代码确认（80，未做敏感项读取实验）。
- **P2-18 日志与脱敏小项**
  `Log.write` 先按 umask 落盘再 chmod（非原子，`Log.swift:67-76`）；菜单「打开日志」新建文件不设 0600（`AppDelegate.swift:323-329`）；`--log <path>` 可写/删任意路径且跟随符号链接（`main.swift:4-9`、`Log.swift:15-24`）；`SecurityPolicy.redact` 对短 Key 泄露过多（`SecurityPolicy.swift:46-49`）；`</source>` 未转义（`LLMTranslator.swift:104`）；`sanitize` 无条件剥首尾引号、单行围栏误删（`LLMTranslator.swift:140-152`）。→ 逐项小修 + 自测。核实：代码确认（85）。

### 4.3 测试与 CI

- **P2-19 自测设计缺陷**
  - 「旧 service 不再读取」断言 `Keychain.legacyServices.allSatisfy { $0 != currentService }` 是**常量比较**，恒真，不测行为（`SelfTest.swift:281-282`）；
  - 用 `usleep(250_000)` 等异步日志落盘，存在偶发假失败（`SelfTest.swift:296-309`）→ 加 `Log.flush()`；
  - 自测结束无条件 `Settings.diagnosticLogging = true`，会把用户关掉的诊断日志永久打开（`SelfTest.swift:305-310`）→ 保存/恢复原值；
  - 2 MB 响应上限、版本一致性、`TranslationDirection.detect`、Settings 往返、缓存命中/淘汰、日志轮转均无断言（SECURITY.md:65 声称覆盖了响应上限，实际没有）。核实：代码确认（88）。
- **P2-20 CI 覆盖与健壮性**（`.github/workflows/build.yml`）
  - 完全不编译 `Tools/*.swift`（`Makefile:75-81` 的 `tools` 目标不在 CI），E2E 工具坏了无信号；
  - 无 `timeout-minutes`、无 `.tmp/modcache` 缓存、无 artifact 上传；
  - 静态检查 `grep -v 'SelfTest.swift'` 整文件排除 `http://` 扫描；`Process()` 计数管道在无命中时可能被 `pipefail` 触发提前退出；`actions/checkout@v4` 未 pin SHA。
  → 加 `make tools`、timeout/cache/artifact，按行过滤 http 检查。核实：代码/配置确认（85）。
- **P2-21 自测与 E2E 环境问题**
  - `make e2e`/`e2e-zh` 未传 `--no-close-docs`（`Makefile:83-91`），无 AppleEvents 授权时 `osascript` 会卡系统授权框（工具已有该开关）；
  - `make e2e-llm` 的 mock 后台进程只在正常路径 kill，Ctrl-C/中断会残留占用 18080（`Makefile:106-111`），下次可能连到旧进程「假通过」；
  - `--appletest` 在 SDK<26 构建里被 `#if` 编译掉，落到启动 GUI 常驻（`main.swift:98-103`）——CI/旧 SDK 会挂住；应打印提示并 exit 2。核实：代码确认（88）。

### 4.4 构建、交付与文档

- **P2-22 架构硬编码 arm64**（`Makefile:15`、`scripts/build.sh:15`、`scripts/regrant.sh:143`）
  Intel Mac 上 `make setup`/`make build` 产物不可执行、`make security` 直接 `Bad CPU type`；CI 已专门用 `TARGET_ARCH="$(uname -m)"` 绕过，证明默认值不可移植。→ `TARGET_ARCH ?= $(shell uname -m)`；`regrant.sh` 用 `uname -m`；或做通用二进制。核实：代码确认（92）。
- **P2-23 发布入口双份且不校验产物**（`scripts/package.sh:10-11`；`Makefile:124-126`；README:212）
  `package.sh` 版本回退仍是 **1.2**、产物在 `dist/`；`make release` 产物在仓库根且不校验 `codesign --verify` 与 `STExpectedCertRoot`（`AUTO_SIGNING=0 make release` 能打出受限模式包）；`make clean` 不清根目录 zip。→ 保留一个入口并读 plist；发布前强制签名/证书根校验；`clean` 清理 zip。核实：代码确认（90）。
- **P2-24 版本与文档多处漂移**
  - About 对话框硬编码「版本 1.2」（`AppDelegate.swift:339`），`CFBundleVersion` 恒 1；
  - `make doctor` 不查辅助功能授权（`Makefile:52-57`），与 README:187,200「环境与授权自检」不符（`--permissions` 现成可用）；
  - README:244 把 `--snapshot` 归到 `main.swift`（实际在 `AppDelegate.swift:21-27`）；Tools 清单漏 `apple-download-probe.swift`、`appletranslate-test.swift`；示例 `VERSION=1.2`；
  - SECURITY.md:57 写成 `SelectionService.isSecureEventInputEnabled`（实际是 `IsSecureEventInputEnabled()`）；:65 称自检覆盖「响应上限」；:78 称 `--llm-selftest` 用假 Key（见 P1-10）；
  - README:39-43 推荐 `xattr -dr com.apple.quarantine`，与 SECURITY.md:84「从别处下载的副本永远应被视为不可信」冲突；
  - README 徽章/下载指引指向 Releases 最新版，但 `release.yml` 已删、仓库只有 `v1.1` tag（1.7 无产物）；
  - `ANALYSIS.md:17,22` 数字过期：称 10 个提交 / Sources 5063 行 / Tools 1558 行 / README 326 行；实测 24 个提交 / 5102 行 / 1614 行 / 336 行，且 E 项「版本单一来源」不成立（About/package.sh）。
  → 一次性文档回归。核实：代码/文件确认（90）。
- **P2-25 `Package.swift` 是死配置、且与唯一构建路径冲突**（`Package.swift:1-16`；README:224-226）
  没有目标用它，也无法表达 `-DNO_APPLE_TRANSLATION`，SDK<26 时 `swift build` 会因 `import Translation` 失败；建议删除或在 README 注明仅 IDE 索引。核实：代码确认（85）。

---

## 5. 发现：P3（可选打磨，简表）

| 项 | 位置 | 说明 |
| --- | --- | --- |
| 死代码 | `AppleTranslator.swift:56-60`（`isReadyForAuto`）、`OverlayController.swift:509`（`isPanelVisible`）、`RegionCapture.swift:35-37`（`cancel` 无调用，注：取消框选修复会用到） | 误导维护者 |
| 权限监听 Timer 不释放 | `AppDelegate.swift:563-577` | 引导窗被手动关闭后仍每 1.5s 调 `AXIsProcessTrusted()`，窗口对象不释放 |
| 按钮/卡片定位算法重复 | `OverlayController.swift:427-467` | 两份「下方→上方→夹取」，gap/边距不同，易漂移 |
| 全局单例 + 隐式耦合 | `Translator.shared`/`OverlayController.shared`/`RegionCaptureController.shared` | 难注入 fake provider/session 做行为级单测 |
| god-object | `OverlayController.swift`（510 行）、`AppDelegate.swift`（590 行） | 各自承担 6+ 职责，后续拆分轮询/定位/翻译编排 |
| 空屏环境 | `RegionCapture.swift:15-33` | `NSScreen.screens` 为空时 `active` 卡 true |
| OCR 放大内存 | `TextRecognizer.swift:70-89` | `upscaled` 未受 `maxImagePixels` 约束，细长选区可到 ~150 MB 位图 |
| 强解包 | 现仅剩极少（此前已修 `NSScreen.screens.first!`、`Log.fileURL!`） | 保持 |
| 单实例按 bundle id | `AppDelegate.swift:30-39` | 不同 bundle id 的副本可并存（可接受） |
| `SecurityPolicy.redact` | `SecurityPolicy.swift:46-49` | 短 Key 显示 7/9 字符 |
| `--log` 任意路径 | `main.swift:4-9`、`Log.swift:15-24` | 可写/删任意路径、跟随符号链接 |
| 菜单/诊断不读钥匙串 | `LLMSettings.swift:58-63`、`SelfTest.swift:274-288` | ✅ 做得好（自测断言 `readCount == 0`） |
| 文档细节：轮询措辞 | README:315「只在拖选/双击后才读取文字」 | 实际每 0.7s 读 AX 选区用于定位（不记录/不上传） |
| README `--snapshot` 归属/Tools 清单 | README:244, 250-262 | 见 P2-24 |
| Announcement：`make e2e-llm` 的 Key 恢复 | 同 P0-2 | 优先修 |

---

## 6. 专家结论的复核修正（避免照单全收）

1. **「3xx 重定向会转发 `Authorization`，导致 Key 泄露」——不成立**（安全专家 High 2）。
   实测 E4：307 重发 body，但 `URLSession` 跨源时剥离了 `Authorization`。因此该问题从 High 降为 P2（重定向未校验仍违反 HTTPS-only 承诺、可能把原文重发到跨源/明文目标，但未泄露 Key）。
2. **`--selftest` 的 `TIMEOUT` 不是网络问题**（`ANALYSIS.md §4` 的归因）。
   实测 E1 证明是 MainActor + 信号量死锁；这解释了为何本机 `--selftest` 从未跑完，而安全性自测（无网络）正常。
3. **「签名自检被绕过」的定性下调一档**（安全专家列为 High，主审确认）。
   E2 证明自检对篡改资源无感，E3 证明只比字符串；但运行时仍有 `codesign`/TCC 兜底，不构成可直接 RCE 的 Critical，按「宣称的安全控制失效 + 纵深防御缺口」定 High。
4. **专家对 `--llm-selftest` 的「文档说假 Key」核对准确**（SECURITY.md:78 vs `SelfTest.swift:380`），保留 P1-10。
5. **交付专家称 `.gitignore` 丢 `.signing/`**：`git show 30975a6` 确认，保留 P1-13。

---

## 7. 做得好的地方

1. **纯函数决策面**：`ProviderPlan.plan/effectiveRoute`、`TextChunker`、`TranslationDirection.detect`、`SecurityPolicy` 均可脱离 UI 自测；`--security-selftest` 41 项覆盖 HTTPS/上限/HTML/切块/路由/钥匙串读计数/日志 0600/仅本地。
2. **安全边界集中且实现扎实**：仅本地模式由 `ProviderPlan` 保证不返回网络 provider，`LLMTranslator` 再二次拒绝，缓存键纳入 `networkAllowed`；`isAllowedEndpoint` 对 `127.0.0.1.evil.com`/userinfo 混淆判定正确；`.ephemeral` 会话清空 cache/cookie/credential。
3. **钥匙串访问克制**：菜单/诊断/状态用非敏感 `hasSavedKey` 布尔标记，自测断言 `readCount == 0`；Key 仅输入框 `NSSecureTextField`；`clearAll` 不碰旧 service。
4. **隐私落到代码**：日志只记元数据、0600 + 1 MB 轮转；剪贴板兜底有 `IsSecureEventInputEnabled`、密码 App 黑名单、拖动 >4pt/多击触发、`changeCount`/`stillOurs` 判断、4 MB 预算（方法是对的，差在边界修复）；OCR 图片只在内存。
5. **提示词注入缓解**：`<source>` 包裹 + system 声明，输出只作文本展示/复制（`NSTextView` 非编辑、`isRichText=false`），无求值面。
6. **构建/签名工程**：签名身份迁出仓库、随机 keychain 密码、hardened runtime（实测 `flags=0x10000`）、CI 校验 `codesign --verify --strict`、历史中无私钥/真实 Key 入库。
7. **证据链**：历史修复有 `ANALYSIS.md` 记录 + E2E 工具覆盖 TextEdit/Chrome/VS Code/LLM 设置窗；`Tools/mock-llm.py` 用标准库 mock LLM，设计合理。

---

## 8. 建议修复路线

### Wave 1（半天，恢复门禁 + 止血）
1. **P0-1** `--selftest` 死锁：`providerOrder` 按需查 Apple；`AppleTranslator` 状态查询 `nonisolated` + 锁；`runSync` 改 RunLoop 泵转。
2. **P1-11** 所有 CLI 返回失败计数并 `exit(1)`；CI 去掉 `|| echo`，改用离线自测（方向检测/切块/路由/缓存键/版本一致性）当门禁。
3. **P0-2** `e2e-llm` 加配置/Key 快照恢复或默认拒绝已有 Key；结束时关闭被测 App。
4. **P1-1** 剪贴板兜底数据丢失：超预算不发起兜底；`changeCount` 增量判定 + 非文本也还原；无法还原时不清空。
5. **P1-9** 测试连接不再依赖 `enabled`，改走测试入口。
6. **P1-7** `setup-signing.sh` 能力探测 `-legacy`、保留 stderr、`identity.p12` 幂等判据。
7. 顺手：`.gitignore` 补 `.signing/`/`*.pem`/`*.p12`/`*.keychain-db`（P1-13）。

### Wave 2（安全语义 + 主链体验）
1. **P1-6** 签名自检：`SecStaticCodeCheckValidity` + 证书根/identifier 进二进制；处理 `--allow-unsigned`/裸二进制/CLI 绕过。
2. **P1-2** `secureField` 时禁止 ⌘C 兜底；补 `Settings.clipboardFallback` 生效（P2-5）。
3. **P1-3 / P1-4** 截图失败重试重跑 OCR+翻译并保留原文/标题/徽标；Esc 取消框选。
4. **P1-5** 菜单/诊断在激活前捕获目标 App；诊断按实际 provider 报告。
5. **P1-8 / P2-3** 响应流式 2MB 上限；重定向 delegate 校验 HTTPS/同源。
6. **P1-10** `--llm-selftest` 永不用真实 Key 发回环 http；同步 SECURITY.md。
7. **P1-12** AX messaging timeout + 把 AX/⌘C 移出主线程。

### Wave 3（一致性 + 质量）
1. 缓存指纹（P2-1）、`effectiveRoute`/`plan` 同源（P2-2）、macOS 版本门控（P2-4）、MyMemory 分块（P2-7）、方向检测（P2-8）、joinParts/硬切（P2-9）。
2. 签名/关闭态（P2-10/11/12）、OCR noText/语言包缓存（P2-13）、SelectionService 单实例（P2-14）。
3. Swift 6 就绪：`cachedKey`/`Log.fileURL`/`Keychain.readCount` 加锁，消掉 24 条 Sendable 警告（P2-12/13 关联）。
4. 交付脚本：`TARGET_ARCH=$(uname -m)`（P2-22）、版本单一来源 About/package.sh（P2-23/24）、`--appletest` 兜底（P2-21）、`make e2e` 透传 `--no-close-docs`、mock-llm trap（P2-21）。
5. CI 补 `make tools`、timeout/cache/artifact（P2-20）；自测质量 P2-19。

### Wave 4（收尾）
- README/SECURITY/ANALYSIS 事实修正（P2-24）、`Package.swift` 决策（P2-25）、P3 打磨、补 §9 测试。

---

## 9. 建议补充的测试用例

**可进 CI 的离线断言（不依赖网络/GUI）**
- `TranslationDirection.detect`：`使用 URLSession 的 delegate 回调处理 JSON 数据`、中英混排、`こんにちは`、`こんにちは世界`、`12345`、`---`、`！？`。
- 缓存键矩阵：`networkTranslation` true↔false、endpoint 仅改端口/路径、`enabled` false→true、换 Key、`appleAvailable` false→true，断言键变化/旧缓存不命中。
- `ProviderPlan.plan` 与 `effectiveRoute` 在所有 `(preferred, networking, appleAvailable, llmReady, len)` 组合上语义一致。
- `TextChunker`/`joinParts`：5000 字/每句 211 字 MyMemory 用例；含换行+超长句；500 字无标点中文；
- 版本一致性：Info.plist / About / package 产物；2 MB 上限（mock 洪泛响应）；日志轮转。

**GUI / E2E（授权后跑）**
- 框选后按 Esc：`RegionCaptureController.isActive == false`、遮罩窗口全部关闭。
- 截图 OCR 失败 → 点重试走 OCR+翻译；失败卡片标题/徽标正确。
- Finder 拖选文件 / Preview 拖选图片 / 复制 5 MB 文件后划词：原剪贴板完整保留；关闭 `clipboardFallback` 后菜单翻译不触发 ⌘C。
- TextEdit 选中文字 → 菜单「翻译当前选中的内容」出现卡片；诊断显示 TextEdit 与选区字符数。
- 选同一单词 → Esc → 取消选区 → 30s 内重选：按钮重新出现；扩展选区 >160 字后翻译完整新文本。
- 受限模式（ad-hoc 构建）下点菜单翻译不读选区且 `translating == false`。

---

## 10. 复验命令与评审局限

### 复验命令
```bash
cd ~/ai-studio/select-translate

# 1) 构建与基线（本报告已跑）
./scripts/build.sh
make security                                   # 41 PASS / 0 FAIL / exit 0
dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --appletest
make tools
bash -n scripts/*.sh

# 2) 死锁复现（约 27s，看是否只有 TIMEOUT）
dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --selftest   # 当前会在 25s 后逐条 TIMEOUT

# 3) 签名自检绕过复现
cp -R dist/SelectTranslate.app .tmp/Tamper.app
printf tampered >> .tmp/Tamper.app/Contents/Resources/AppIcon.icns
codesign --verify --strict .tmp/Tamper.app            # 失败
.tmp/Tamper.app/Contents/MacOS/SelectTranslate --security-selftest  # 当前仍 PASS

# 4) LibreSSL
/usr/bin/openssl pkcs12 -export -legacy -help 2>&1 | head -1   # unknown option '-legacy'
```

### 局限
- 本 shell 的辅助功能与屏幕录制均未授权，**未重跑** `make e2e`/`e2e-zh`/`e2e-chrome`/`e2e-vscode`；与菜单自激活、Esc 框选、剪贴板 secure field 相关的运行时结论以代码路径为主，已标注置信度，修复后需真机复验。
- 未在真实网络下跑 `--quality` 与翻译服务连通性；`--selftest` 已由死锁实验覆盖。
- 安全评审为白盒静态 + 小规模动态实验，未做 fuzzing、完整渗透或系统级绕过测试。
- 评审基于 HEAD `e0f733b`；本报告只新增 `REVIEW.md`，未暂存/提交，也未改动任何产品代码。
