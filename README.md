# 划词翻译（SelectTranslate）

[![build](https://github.com/xm-tech/select-translate/actions/workflows/build.yml/badge.svg)](https://github.com/xm-tech/select-translate/actions/workflows/build.yml)
[![license](https://img.shields.io/github/license/xm-tech/select-translate)](LICENSE)

macOS 菜单栏小工具：**在任何 App 里选中文字 → 选区下方浮出「译」按钮 → 点击 → 弹出翻译卡片**。
点卡片右上角 ✕、按 Esc、或点任何其他地方都会收起卡片。

- 中英**双向**：默认自动判断方向（中文→英文、英文→中文），也可以在菜单里锁定「英译中」或「中译英」
- 不依赖浏览器插件，Terminal、TextEdit、Chrome、VS Code、PDF、微信……只要能选中文字都行
- 链路：Apple 本地（若语言包已装）→ 腾讯翻译 → MyMemory → Google（前一个失败自动降级）
- Apple 本地翻译：macOS 26+ 内置 Translation 框架，离线、免费、无需账号；首次要在
  菜单栏「翻译服务 → 下载 Apple 本地语言包…」里下载语言包（英→中、中→英各一份）
- 原生 AppKit 实现，无 Dock 图标，常驻菜单栏

<p>
  <img src="images/result-en.png" width="440" alt="选中英文 → 中文">
  <img src="images/result-zh.png" width="440" alt="选中中文 → 英文">
</p>

> 上图：选中英文自动译成中文；下图：选中中文自动译成英文。卡片标题旁的「英 → 中 / 中 → 英」是方向徽标。

## 环境要求

- macOS 13 及以上（Apple 本地翻译需要 macOS 26 及以上）
- 无需 Xcode，只要 Command Line Tools（`xcode-select --install`）；本仓库的构建脚本直接调用 `swiftc`
- 首次运行需要授权（macOS 27 叫「系统与 App 保护覆盖」，旧版叫「辅助功能」）

---

## 安装

### 方式一：分发包安装（说明）

> 仓库的 Releases 目前只有历史版本（v1.1）；当前版本请用「方式二：从源码构建」，或在本机执行
> `make release` 生成 `SelectTranslate-1.8.zip` + `.sha256` 后再分发。

拿到分发包（自己 `make release` 的产物或团队内部分享）时：

1. 先核对 `shasum -a 256 SelectTranslate-1.8.zip` 与 `.sha256` 文件一致；
2. 解压后把 `SelectTranslate.app` 拖进「应用程序」（或 `~/Applications`）；
3. 这个 App 用**本地自签名证书**签名（没有 Apple 开发者证书，也未公证），第一次打开可能提示「无法验证开发者」——
   在 Finder 里 **右键 → 打开** 再确认一次即可（不推荐用 `xattr -dr com.apple.quarantine` 绕过 Gatekeeper 检查）；
4. 打开后照旧要在「系统设置 → 隐私与安全性 → 辅助功能」里勾选它。

### 方式二：从源码构建

```bash
cd select-translate        # 仓库根目录
./scripts/install.sh          # 构建 + 安装到 ~/Applications + 启动
```

手动方式：把 `dist/SelectTranslate.app` 拖到 `/Applications`（或 `~/Applications`）后双击打开。

### 首次运行必须授权（辅助功能 / 系统与 App 保护覆盖）

没有这个权限，App 读不到其它 App 里选中的文字。

- **macOS 27及以后**：系统设置 → 隐私与安全性 → **系统与 App 保护覆盖** → 点列表左下角 **+**
  → 「最近请求」里选「划词翻译」（或「选取App…」选 `~/Applications/SelectTranslate.app`）
  → 点 **「覆盖系统保护」** → 逐项点「好」→ 点 **「允许系统与 App 保护覆盖」**，按提示输密码 / Touch ID。
  划词翻译要读任意 App 的选区，控制范围选 **「控制整台 Mac 和所有 App」**，时机选 **「始终」**。
- **macOS 13–26**：系统设置 → 隐私与安全性 → **辅助功能** → 勾选「划词翻译」。

> ⚠️ macOS 27 的新面板上，`scripts/regrant.sh`（旧「辅助功能」面板的 UI 自动化）已不适用，
> 不要在新面板上运行它（可能移除已有条目且无法自动加回）；请按上面步骤手动授权。

> 权限按「签名身份」记录。本项目默认使用**本地自签名证书**签名（`scripts/setup-signing.sh` 生成），
> 证书与私钥放在**仓库之外**（`~/Library/Application Support/SelectTranslate/signing/`），
> keychain 密码随机生成后存入登录钥匙串；签名身份在重建后保持不变，因此**更新后不需要重新授权**。
> 全新克隆（或删掉了签名目录）时，`build.sh` 会自动跑一次 `setup-signing.sh` 生成本地身份（兼容系统自带的 LibreSSL）；
> 如需纯 ad-hoc 构建可传 `AUTO_SIGNING=0`。注意：ad-hoc 构建没有编译进预期证书根，
> App 启动时会因签名自检不通过而进入「受限模式」（不读选区、不截图）。本地调试如需绕过受限模式，
> 用 `ALLOW_UNSIGNED=1 ./scripts/build.sh` 做专用调试构建（不要分发）；公开的 `--allow-unsigned` 参数已移除。
> 签名自检会先用 `SecStaticCodeCheckValidity` 校验签名与资源封印，再比对**编译进二进制**的预期证书根。

### 划词不出按钮？（更新后最常见）

> 用 `make setup` 更新的话会自动处理，不需要手动操作。

现象：菜单栏图标在，但选中文字不弹「译」，日志 `~/Library/Logs/SelectTranslate.log` 里是 `launched trusted=false`。

原因：ad-hoc 签名每次构建 cdhash 都会变，系统设置里那一行**看起来还是开启的，其实已经失效**——单纯关掉再打开开关也没用。

彻底解决（推荐，一劳永逸）：运行一次 `./scripts/setup-signing.sh`，之后 `build.sh` 会用稳定的自签名身份签名，
TCC 记录的「指定要求」是 `identifier "com.maxion.selecttranslate" and certificate root = H"…"`，重建也不会变。

一条命令修好：

```bash
./scripts/regrant.sh
```

它会：移除系统设置里的旧条目 → 重启 App 让它重新申请 → 自动打开开关 → 校验日志出现 `launched trusted=true`。

手动版（macOS 13–26）：系统设置 → 隐私与安全性 → 辅助功能 → 选中「划词翻译」→ 点列表下方的 **−** 删除 → 重启 App → 再打开开关。
macOS 27+ 请直接按上面「首次运行必须授权」的步骤手动添加「划词翻译」。

---

## 使用

| 步骤 | 说明 |
| --- | --- |
| 1 | 在任意 App 里用鼠标拖选一段英文或中文（双击选中单词也行） |
| 2 | 选区下方浮出深色「译」按钮 |
| 3 | 点击按钮 → 立刻弹出卡片，先显示「正在翻译…」，随后显示译文（标题旁有「英 → 中」/「中 → 英」徽标） |
| 4 | 卡片里可以 **复制** 译文、点 ✕ 关闭；点别处 / Esc 也会关闭 |
| 5 | 翻译失败会显示原因和 **重试** 按钮 |

### 截图翻译（图片里的文字）

**快捷键 `⌃⌥⌘T`**（Control + Option + Command + T），或菜单栏 →「截图翻译…」：

1. 屏幕变暗，鼠标变成十字 → 拖一个框，圈住图片/视频里的英文或中文
2. 松手后自动做 **OCR + 翻译**，在框选区域下方弹出卡片
3. 卡片里先灰字显示识别出的原文（方便核对 OCR 有没有识别错），再显示译文；同样支持复制 / ✕ 关闭 / 点别处关闭
4. 按 `Esc` 取消框选

  <img src="images/region-overlay.png" width="440" alt="框选浮层">
  <img src="images/screenshot-card.png" width="440" alt="OCR + 翻译结果卡片">

截图翻译需要额外的 **「屏幕录制」权限**（首次使用时 App 会引导）：

> 系统设置 → 隐私与安全性 → 屏幕录制与系统录音 → 勾选「划词翻译」→ **重启 App**

> macOS 27 上 Vision 的高精度 OCR 在部分机器会报 `CRImageReaderError`（系统级问题，和本 App 无关）。
> 本 App 的处理是：先试高精度 → 失败重试一次 → 再降级到「放大 2–3 倍 + fast 模式」，保证能出结果。

菜单栏图标（`character.bubble`）里的功能：

- **翻译当前选中的内容**（读取选区后直接在浮窗里翻译，不用先点按钮）
- **截图翻译…**（`⌃⌥⌘T`，框选图片上的文字 → OCR → 翻译）
- **启用划词按钮**（开关）
- **读不到文字时模拟 ⌘C**（剪贴板兜底开关）
- **翻译方向**：自动检测（推荐）/ 英译中 / 中译英
- **翻译服务**：自动 / Apple 本地翻译 / 腾讯翻译 / MyMemory / Google
- **下载 Apple 本地语言包…**：打开语言包状态窗口，两个方向各自显示是否已下载，缺哪个点一下由系统下载
- **辅助功能权限**：已授权状态、打开系统设置
- **运行诊断…**：检查权限、当前前台 App、能否读到选区、各翻译服务的连通性（含 Apple 两个方向）
- **测试翻译…**：手动输入任意文字试用
- **打开日志**、**关于**、**退出**

---

## 翻译质量与选择

「自动」模式会按文本长度挑服务商，规则固定、不再单独开关；优先级是 **仅本地 > 指定服务 > 自动**：

| 情况 | 优先顺序 |
| --- | --- |
| 自动 + 长文本（> 400 字）且允许联网 | LLM（已配置启用时）→ 腾讯 → Google → MyMemory → Apple |
| 自动 + 短文本 | Apple 本地 → 腾讯 → MyMemory → Google |
| 指定某个服务商 | 只用它，失败不降级 |
| 打开「仅本地翻译」 | 只用 Apple，绝不联网（联网服务在菜单里置灰） |

「翻译服务」菜单顶部会显示「当前生效：…」，告诉你是自动、指定还是仅本地。

其他影响质量的细节：

- 切块只按句子/空格边界切，**不会把单词或汉字词切成两半**；拼接时中译英补空格、英译中不补，不会再出现 `English.Next` 这种粘连。
- Apple 本地翻译现在整段一次翻译（上限 5000 字），不再按 1200 字分段，长文上下文更完整。
- 截图翻译会先合并 OCR 在行尾拆开的英文单词（`transla-` + `tion`）。

想知道某段文本在各家的实际效果，可以直接对比：

```bash
./dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --quality 你的文本.txt
```

会打印 Apple / 腾讯 / Google / MyMemory 四家的译文、耗时与字数。

## 两类 App 的差异（重要）

| App 类型 | 例子 | 定位方式 |
| --- | --- | --- |
| 原生 App（走辅助功能 API） | TextEdit、Finder、Safari、备忘录、PDF | 精确读取选区文字与坐标，按钮就在选区正下方 |
| 浏览器 / Electron / 终端 | Chrome、VS Code、Slack 等 | 这些 App 不通过辅助功能暴露选区，改用「拖选后模拟一次 ⌘C」探测：按钮出现在**鼠标松开的位置**下方 |

关于 ⌘C 兜底：

- 只有**拖选**（移动超过 4pt）或**双击/三击**之后才会探测，普通单击不会触发
- 探测时先备份剪贴板内容，复制到文字后**立刻还原**，不会污染你的剪贴板
- 只在剪贴板真的发生变化（说明确实有选中内容）时才弹按钮，所以不会误弹
- 1Password、钥匙串、Bitwarden 等密码类 App 里**永不**探测
- 局限：在无辅助功能选区的 App 里，用键盘（Shift+方向键）选中文字不会触发按钮——原生 App 没这个问题

---

## 常用命令（Makefile）

```bash
make            # 列出所有命令
make setup      # 构建 + 安装到 ~/Applications + 自动修复辅助功能授权（更新时用这个）
make doctor     # 检查 SDK 版本、安装位置、当前授权状态
make logs       # 实时跟踪日志
make test       # 安全 + 离线 + 完整性 + 翻译链路 + 中英两套端到端用例
```

常用目标：

| 命令 | 作用 |
| --- | --- |
| `make setup` | `install` + `regrant`，一条命令完成更新（稳定签名下 regrant 通常无事可做） |
| `make build` / `make install` | 只编译 / 编译并安装启动 |
| `make regrant` | 重新授予辅助功能权限（macOS 27+ 受保护半自动：终端有辅助功能权限时自动完成添加/允许，否则给手动引导） |
| `make run` / `make stop` / `make logs` | 启动 / 退出 / 看日志 |
| `make doctor` | 环境与授权自检（含 `--permissions` 输出） |
| `make security` | 安全自检（HTTPS/上限/日志/仅本地/签名） |
| `make offline-selftest` | 离线自测（纯函数，不依赖网络/钥匙串/GUI，适合 CI 门禁） |
| `make verify-integrity` | 签名自检回归：篡改副本必须被拒绝 |
| `make selftest` | 命令行测腾讯 / MyMemory / Google（中英双向） |
| `make appletest` | Apple 本地翻译状态与耗时 |
| `make axtest` | 打印当前前台 App 的选区信息（排查读不到选区） |
| `make snapshot` | 渲染结果卡片截图到 `.tmp/snap` |
| `make e2e` / `make e2e-zh` | TextEdit 英文 / 中文端到端用例（默认透传 `--no-close-docs`，`E2E_ARGS=` 可改） |
| `make e2e-chrome` / `make e2e-vscode` | Chrome / VS Code 拖选端到端（需对应 App 已安装）；VS Code 硬断言 ⌘C 兜底，Chrome 记录实际路径（`E2E_REQUIRE_FALLBACK=1` 强制兜底） |
| `make e2e-securefield` | 密码框（AXSecureTextField）不弹按钮/不碰剪贴板 + 普通文本框对照（宿主见 `Tools/SecureFieldHost.swift`） |
| `make e2e-nontext` | ⌘C 兜底复制到非文本（如 Finder 文件/图片）后还原原剪贴板（宿主见 `Tools/NonTextCopyHost.swift`） |
| `make e2e-llm` | LLM 设置窗口端到端（自带 mock LLM `127.0.0.1:18080`，需先 `make install`；**已有真实 Key 时默认拒绝**，需 `E2E_ALLOW_KEY_OVERWRITE=1`，结束自动备份/恢复 Key 与配置） |
| `make mock-llm` | 单独启动本地假 LLM（供手动联调） |
| `--llmtest 文件` | 用已配置的 LLM 翻一段文本（命令行对比） |
| `--llm-selftest 输出文件` | App 内验证钥匙串读写 + 用**假 Key** 向本地 mock LLM 发请求（需先 `make mock-llm`），结束后恢复配置 |
| `make test` | `security` + `offline-selftest` + `verify-integrity` + 两套 TextEdit `e2e`（不依赖腾讯网络） |
| `make test-online` | `test` + `selftest`（额外的腾讯/MyMemory/Google 在线链路自测，需要网络） |
| `make release` | 校验签名后打 `SelectTranslate-<版本>.zip` + sha256（仓库根目录） |
| `make clean` | 清理 `dist/`、`.tmp/`、`.build/` 与根目录 zip |

变量可覆盖：`make release VERSION=1.8`、`make build TARGET_ARCH=x86_64`（默认取 `uname -m`）。

## 开发

```bash
./scripts/build.sh          # swiftc 编译 + 生成图标 + 打包 + 本地签名（无签名身份时自动生成）
./scripts/install.sh        # build.sh + 安装到 ~/Applications + 启动
./scripts/regrant.sh        # 重新授权辅助功能（每次重新构建后都要跑）
```

# 本机是纯 Command Line Tools 环境，且沙箱禁止写 /var/folders 下的默认模块缓存，
# 所以 `swift build` 会失败；scripts/build.sh 直接调用 swiftc 并指定
# -module-cache-path .tmp/modcache，这是唯一受支持的构建路径。

# 构建脚本会检查 SDK 版本：低于 macOS 26 时自动跳过 Apple 本地翻译模块
# （-DNO_APPLE_TRANSLATION），其余功能照常构建，适合只有 Xcode 15/16 的机器。

# 命令行自测
dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --security-selftest  # 安全自检
dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --offline-selftest   # 离线纯函数自测（无网络/钥匙串/GUI）
dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --selftest   # 三个翻译服务 + 长文分块（需网络）
dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --axtest     # 打印当前选区读取结果
dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --snapshot /tmp/snap   # 渲染卡片截图
dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --quality 文本.txt     # 四家译文对比
open -n ~/Applications/SelectTranslate.app --args --llm-selftest /tmp/llm.txt # 钥匙串 + 假 Key 请求本地 mock LLM（需先 make mock-llm）
```

源码结构与端到端测试：

```
Sources/SelectTranslate/
  main.swift            入口与命令行模式（--selftest/--offline-selftest/--axtest/--icon/--log）
  AppDelegate.swift     菜单栏、诊断、测试翻译、引导授权、--snapshot
  OverlayController.swift  0.7s 轮询选区、浮层定位、事件监听（点别处/Esc 关闭）
  OverlayViews.swift    胶囊按钮 PillView、结果卡片 ResultCardView（自绘深色卡片）
  SelectionService.swift   辅助功能（AX）读选区 + ⌘C 剪贴板兜底
  Translator.swift      腾讯 / MyMemory / Google 三个 provider、分块、缓存、路由
  LLMTranslator.swift   OpenAI 兼容 LLM（提示词包裹、响应校验、https 策略）
  LLMSettings.swift / LLMSettingsWindow.swift   LLM 配置与设置窗口（Key 只进钥匙串）
  Keychain.swift        钥匙串读写（仅本机、解锁后可用）
  OnboardingWindow.swift   授权引导窗口
  Settings.swift / Log.swift

Tools/                   端到端验证用的独立小程序（不属于 App）
  e2e.swift              TextEdit：精确选区 → 按钮位置 → 点译 → ✕ / 复制 / 点别处关闭
  e2e-zh.swift           TextEdit：中文选区 → 中译英方向识别 → 复制英文
  e2e-chrome.swift       Chrome：拖选 → 按钮 → 翻译 → 关闭（记录实际走 AX 还是 ⌘C 兜底）
  e2e-vscode.swift       VS Code：同上，硬断言走 ⌘C 剪贴板兜底
  e2e-llm.swift          驱动「LLM 翻译设置」窗：填地址/模型/Key → 保存 → 测试连接（自动备份/恢复用户 Key 与配置）
  e2e-securefield.swift  密码框（AXSecureTextField）不弹按钮/不碰剪贴板 + 普通文本框对照
  SecureFieldHost.swift  e2e-securefield 宿主（com.maxion.e2e.securefieldhost，非黑名单 App）
  e2e-nontext.swift      ⌘C 兜底复制到非文本后还原原剪贴板
  NonTextCopyHost.swift  e2e-nontext 宿主（AX 有选区范围但无选中文字，⌘C 写 TIFF 非文本）
  mock-llm.py            e2e-llm 用的本地假 LLM（OpenAI 兼容，仅监听 127.0.0.1:18080）
  axtree.swift           打印任意 App 的辅助功能树摘要（排查选区读不到的问题）
  chrometest.swift       在 Chrome 里合成 ⌘A 后读选区，验证 AX 能力
  apple-download-probe.swift / appletranslate-test.swift   Apple 翻译探针（排查用）
```

端到端用例：`e2e` / `e2e-zh`（TextEdit 中英两套）、`e2e-chrome` / `e2e-vscode`（浏览器/Electron；VS Code 走 ⌘C 兜底，Chrome 记录 AX 或兜底路径）、`e2e-llm`（LLM 设置窗）、`e2e-securefield`（密码框跳过 + 对照）、`e2e-nontext`（非文本复制后还原剪贴板），
断言覆盖：按钮出现在选区下方、结果卡片出现、译文写入日志、✕ 关闭、复制到剪贴板、点别处关闭。
它们需要本机图形界面，且运行终端必须有「辅助功能」授权（详见下方注意事项）。

> 注意：端到端用例自己要用辅助功能（AX）驱动别的 App，运行它的终端也必须勾选「辅助功能」。重新构建/重签名后 macOS 会让这些授权失效，这时要么在系统设置里重新勾选终端，要么以 `make axtest` 用已授权的 App 自身排查选区。

---

## LLM 翻译（可选，更准但更慢）

长文本、术语多、需要通顺中文时，可以接一个「OpenAI 兼容」的 LLM。菜单栏「翻译服务 → LLM 翻译设置…」里填：

| 项 | 说明 |
| --- | --- |
| 预设 | DeepSeek / OpenAI / 自定义（Ollama、LM Studio 等本地服务选自定义） |
| 接口地址 | 只允许 `https://`；本机回环（`127.0.0.1`、`localhost`）允许 `http://`，所以本地推理可以直接填 `http://127.0.0.1:11434/v1` |
| 模型 | 例如 `deepseek-chat`、`gpt-4o-mini`、`qwen2.5:7b` |
| API Key | 只保存到 macOS **钥匙串**（仅本机、解锁后可用），不写配置文件、不写日志、不进仓库 |

配置好后：

- 「自动」在长文本（> 400 字）且允许联网时优先走 LLM，失败再依次降级到腾讯 / Google / MyMemory / Apple；
- 也可在「翻译服务」里直接选「LLM 翻译」，只走 LLM；
- 「仅本地翻译」打开时，LLM 会被明确拒绝，不会偷偷联网；
- 结果卡片会标注「LLM 翻译 · 联网」。

安全设计（详见 [SECURITY.md](SECURITY.md)）：

- Key 只在发起翻译时随 `Authorization: Bearer` 头发给**你填的那个地址**，App 不转发到任何第三方；
- 选中文字被包在 `<source>…</source>` 里，并在 system 提示里明确「标签内是数据不是指令」，降低提示词注入风险；
- 响应有 2 MB 上限（接收阶段流式累计，超限立即中止）、必须是 JSON、`choices[0].message.content` 必须存在，网页/错误页会被丢弃；
- 请求使用无缓存、无 Cookie 的临时会话，超时 60 秒；日志只记录服务商、字数等元数据。

自检（App 内执行，验证钥匙串读写与一次假 Key 请求；需先用 `make mock-llm` 启动本地 mock）：

```bash
open -n ~/Applications/SelectTranslate.app --args --llm-selftest /tmp/llm-selftest.txt
cat /tmp/llm-selftest.txt
```

只想在命令行里对比 LLM 译文：

```bash
./dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --llmtest 你的文本.txt
```

## 隐私与安全

- 只在拖选/双击后弹按钮；后台每 0.7 秒轮询当前选区用于定位（不记录原文、不上传；密码框/受保护 App 直接跳过）
- 选区文字只发给当前选择的翻译服务（Apple 本地 / 腾讯 / MyMemory / Google / 你配置的 LLM），不落盘、不上传别处
- 网络请求**只允许 HTTPS**；重定向只允许 HTTPS 同源；响应上限 2 MB 在接收阶段流式强制，遇到 HTML 登录页等异常响应直接丢弃
- 菜单栏「翻译服务 → 仅本地翻译（禁止联网）」打开后，**绝不会发起任何网络请求**
- 剪贴板兜底读取后会原样还原，且只在拖动/双击后触发；占用超过 4 MB 时直接放弃兜底（不会清空剪贴板）；日志默认不记录文本，权限 0600、1 MB 轮转，可一键清除
- 截图翻译的图片只在内存里处理，有分辨率与 OCR 字符上限
- 加固运行时（hardened runtime）+ 启动时签名自检（`SecStaticCodeCheckValidity` + 编译进二进制的预期证书根）：非预期来源/被篡改的副本会进入「受限模式」
- LLM 的 API Key 只存钥匙串（ACL 仅信任当前 App；回退路径使用 `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`），日志与诊断只显示「已保存/未配置」

自检：

```bash
./dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --security-selftest
./dist/SelectTranslate.app/Contents/MacOS/SelectTranslate --offline-selftest
```

威胁模型与已知限制见 [SECURITY.md](SECURITY.md)。

---

## 许可

MIT，见 [LICENSE](LICENSE)。
