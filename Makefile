# 划词翻译（SelectTranslate）常用命令
#
#   make            # 显示所有命令
#   make setup      # 构建 + 安装到 ~/Applications + 重新授权（最常用）
#   make e2e e2e-zh # 端到端自测

SHELL := /bin/bash
APP_NAME := SelectTranslate
APP_DIR := $(HOME)/Applications/$(APP_NAME).app
APP_BIN := $(APP_DIR)/Contents/MacOS/$(APP_NAME)
DIST_DIR := dist/$(APP_NAME).app
DIST_BIN := $(DIST_DIR)/Contents/MacOS/$(APP_NAME)
LOG := $(HOME)/Library/Logs/$(APP_NAME).log
VERSION ?= $(shell /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' app/Info.plist 2>/dev/null || echo 1.8)
TARGET_ARCH ?= $(shell uname -m)
SWIFT_FLAGS := -O -swift-version 5 -target $(TARGET_ARCH)-apple-macos13.0 -module-cache-path .tmp/modcache
E2E_ARGS ?= --no-close-docs
export VERSION TARGET_ARCH

.DEFAULT_GOAL := help
.PHONY: help build install regrant setup run stop logs doctor \
        selftest appletest axtest snapshot icon tools e2e e2e-zh e2e-chrome e2e-vscode e2e-llm e2e-securefield e2e-nontext mock-llm \
        security offline-selftest verify-integrity test test-online clean release

help: ## 显示可用命令
	@echo ""
	@echo "  划词翻译 SelectTranslate · 版本 $(VERSION) · $(TARGET_ARCH)"
	@echo ""
	@grep -E '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-11s\033[0m %s\n", $$1, $$2}'
	@echo ""

build: ## 编译到 dist/SelectTranslate.app
	./scripts/build.sh

install: ## 构建 + 安装到 ~/Applications 并启动
	./scripts/install.sh

regrant: ## 重新授予辅助功能权限（macOS 27+ 改为打开面板手动引导）
	./scripts/regrant.sh

setup: install regrant ## 一步到位：构建 + 安装 + 重新授权（推荐）
	@echo "==> 完成：试试选中一段文字"

run: ## 启动已安装的 App
	open "$(APP_DIR)"

stop: ## 退出正在运行的 App（含测试进程）
	-@pkill -f "$(APP_NAME).app/Contents/MacOS/$(APP_NAME)" >/dev/null 2>&1 || true

logs: ## 实时查看日志
	tail -f "$(LOG)"

doctor: ## 检查环境：SDK、安装位置、辅助功能授权
	@echo "SDK:        $$(xcrun --sdk macosx --show-sdk-version)"
	@echo "架构:       $$(uname -m)"
	@echo "安装位置:   $(APP_DIR)"
	@if [ -x "$(APP_BIN)" ]; then echo "已安装:     是"; else echo "已安装:     否（先跑 make setup）"; fi
	@if [ -x "$(APP_BIN)" ]; then "$(APP_BIN)" --permissions || true; fi
	@if [ -f "$(LOG)" ]; then echo "最近启动:   $$(grep 'launched' "$(LOG)" | tail -1)"; fi

selftest: build ## 命令行翻译自测（腾讯 / MyMemory / Google，中英双向）
	"$(DIST_BIN)" --selftest

appletest: build ## Apple 本地翻译状态 + 中英双向计时
	"$(DIST_BIN)" --appletest

axtest: build ## 打印前台 App 的选区信息（排查权限 / 选区问题）
	"$(DIST_BIN)" --axtest

snapshot: build ## 渲染结果卡片三种状态截图到 .tmp/snap
	"$(DIST_BIN)" --snapshot .tmp/snap

icon: build ## 重新生成 App 图标（app/AppIcon.icns）
	rm -f app/AppIcon.icns
	./scripts/build.sh

tools: ## 编译端到端测试工具
	mkdir -p .tmp
	swiftc $(SWIFT_FLAGS) Tools/e2e.swift -o .tmp/e2e
	swiftc $(SWIFT_FLAGS) Tools/e2e-zh.swift -o .tmp/e2e-zh
	swiftc $(SWIFT_FLAGS) Tools/e2e-chrome.swift -o .tmp/e2e-chrome
	swiftc $(SWIFT_FLAGS) Tools/e2e-vscode.swift -o .tmp/e2e-vscode
	swiftc $(SWIFT_FLAGS) Tools/e2e-llm.swift -o .tmp/e2e-llm
	mkdir -p .tmp/E2ESecureFieldHost.app/Contents/MacOS
	swiftc $(SWIFT_FLAGS) Tools/SecureFieldHost.swift -o .tmp/E2ESecureFieldHost.app/Contents/MacOS/SecureFieldHost
	cp Tools/SecureFieldHost-Info.plist .tmp/E2ESecureFieldHost.app/Contents/Info.plist
	swiftc $(SWIFT_FLAGS) Tools/e2e-securefield.swift -o .tmp/e2e-securefield
	mkdir -p .tmp/E2ENonTextCopyHost.app/Contents/MacOS
	swiftc $(SWIFT_FLAGS) Tools/NonTextCopyHost.swift -o .tmp/E2ENonTextCopyHost.app/Contents/MacOS/NonTextCopyHost
	cp Tools/NonTextCopyHost-Info.plist .tmp/E2ENonTextCopyHost.app/Contents/Info.plist
	swiftc $(SWIFT_FLAGS) Tools/e2e-nontext.swift -o .tmp/e2e-nontext

e2e: build tools ## 英文划词端到端（TextEdit：选区、按钮、卡片、✕、复制、点别处）
	@$(MAKE) stop
	rm -rf .tmp/e2e-out
	./.tmp/e2e "$(DIST_BIN)" $(E2E_ARGS)

e2e-zh: build tools ## 中文划词端到端（中译英方向识别 + 复制英文）
	@$(MAKE) stop
	rm -rf .tmp/e2e-zh-out
	./.tmp/e2e-zh "$(DIST_BIN)" $(E2E_ARGS)

e2e-chrome: build tools ## Chrome 划词端到端（拖选 → 按钮 → 翻译 → 关闭；AX 或 ⌘C 兜底均可，E2E_REQUIRE_FALLBACK=1 强制兜底）
	@$(MAKE) stop
	rm -rf .tmp/e2e-chrome-out
	./.tmp/e2e-chrome "$(DIST_BIN)"

e2e-vscode: build tools ## VS Code 划词端到端（硬断言 Electron ⌘C 剪贴板兜底链路）
	@$(MAKE) stop
	rm -rf .tmp/e2e-vscode-out
	./.tmp/e2e-vscode "$(DIST_BIN)"

e2e-llm: build tools ## LLM 设置窗端到端（本地 mock LLM；已有真实 Key 时默认拒绝，E2E_ALLOW_KEY_OVERWRITE=1 后自动备份/恢复）
	@test -x "$(APP_BIN)" || { echo "找不到 $(APP_BIN)，请先 make install"; exit 1; }
	@$(MAKE) stop
	@if command -v lsof >/dev/null 2>&1 && lsof -ti tcp:18080 >/dev/null 2>&1; then \
		echo "端口 18080 被占用，清理残留进程"; lsof -ti tcp:18080 | xargs kill 2>/dev/null || true; sleep 0.5; \
	fi
	@python3 Tools/mock-llm.py > .tmp/mock-llm.log 2>&1 & echo $$! > .tmp/mock-llm.pid
	@sleep 1
	@./.tmp/e2e-llm "$(APP_DIR)"; rc=$$?; \
		if [ $$rc -ne 0 ]; then echo "---- mock-llm.log ----"; cat .tmp/mock-llm.log 2>/dev/null; fi; \
		kill "$$(cat .tmp/mock-llm.pid 2>/dev/null)" 2>/dev/null || true; \
		rm -f .tmp/mock-llm.pid; \
		exit $$rc

e2e-securefield: build tools ## 密码框（AXSecureTextField）不弹按钮/不碰剪贴板 + 普通文本框对照
	@$(MAKE) stop
	rm -rf .tmp/e2e-securefield-out
	./.tmp/e2e-securefield "$(DIST_BIN)"

e2e-nontext: build tools ## 复制到非文本（如 Finder 文件/图片）后还原原剪贴板
	@$(MAKE) stop
	rm -rf .tmp/e2e-nontext-out
	./.tmp/e2e-nontext "$(DIST_BIN)"

mock-llm: ## 启动本地假 LLM（127.0.0.1:18080，供 e2e-llm / 手动测试，Ctrl+C 退出）
	python3 Tools/mock-llm.py

security: build ## 安全自检（HTTPS/上限/日志/仅本地/签名）
	"$(DIST_BIN)" --security-selftest

offline-selftest: build ## 离线自测（纯函数，不依赖网络/钥匙串/GUI，可作 CI 门禁）
	"$(DIST_BIN)" --offline-selftest

verify-integrity: build ## 签名自检回归：篡改副本必须被拒绝
	./scripts/verify-integrity.sh

test: security offline-selftest verify-integrity e2e e2e-zh ## 全部离线门禁 + 中英两套 E2E（不依赖腾讯网络）

test-online: test selftest ## 额外的在线链路自测（腾讯/MyMemory/Google，需要网络）

clean: ## 清理构建产物与临时文件
	rm -rf .tmp dist .build
	rm -f $(APP_NAME)-*.zip $(APP_NAME)-*.zip.sha256

release: ## 打发布包（zip + sha256，校验签名后输出到仓库根目录）
	./scripts/package.sh
