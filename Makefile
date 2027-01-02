.PHONY: build test run app bundle dmg lint format check open-xcode clean

build:
	swift build

test:
	swift test

run:
	swift run GithubRunnerApp

app: bundle

bundle:
	chmod +x scripts/build-app.sh
	./scripts/build-app.sh

dmg:
	chmod +x scripts/build-app.sh scripts/build-dmg.sh
	./scripts/build-dmg.sh

lint:
	@echo "==> 校验 Shell 脚本语法..."
	@bash -n scripts/build-app.sh scripts/build-dmg.sh
	@if command -v shellcheck >/dev/null 2>&1; then \
		echo "==> 运行 ShellCheck..."; \
		shellcheck -S warning scripts/build-app.sh scripts/build-dmg.sh; \
	fi
	@echo "==> 校验 Python 脚本语法..."
	@python3 -c "import ast, pathlib; ast.parse(pathlib.Path('scripts/generate-icon.py').read_text(encoding='utf-8'))"
	@echo "==> 校验 YAML 工作流与配置语法..."
	@if command -v ruby >/dev/null 2>&1; then \
		ruby -EUTF-8 -ryaml -e '(Dir.glob(".github/workflows/*.yml") + Dir.glob(".github/actions/*/action.yml") + [".swiftlint.yml", ".pre-commit-config.yaml"].select { |f| File.exist?(f) }).each { |f| YAML.load_file(f); puts "OK: #{f}" }'; \
	elif python3 -c "import yaml" >/dev/null 2>&1; then \
		python3 -c 'import glob, os, yaml; [yaml.safe_load(open(f)) for f in glob.glob(".github/workflows/*.yml") + glob.glob(".github/actions/*/action.yml") + [p for p in [".swiftlint.yml", ".pre-commit-config.yaml"] if os.path.exists(p)]]'; \
	else \
		echo "提示：未检测到 ruby 或 PyYAML，跳过 YAML 解析检查。"; \
	fi
	@if command -v swiftlint >/dev/null 2>&1; then \
		echo "==> 运行 SwiftLint（严格模式）..."; \
		swiftlint lint --strict --config .swiftlint.yml; \
	else \
		echo "错误：未安装 swiftlint，无法执行严格静态检查（请执行 brew install swiftlint 安装）。" >&2; \
		exit 1; \
	fi

format:
	@if command -v swift-format >/dev/null 2>&1; then \
		echo "==> 使用 swift-format 格式化 Swift 源码..."; \
		swift-format format --in-place --recursive Sources Tests; \
	elif command -v swiftlint >/dev/null 2>&1; then \
		echo "==> 使用 swiftlint --fix 自动修正可修复项..."; \
		swiftlint --fix --config .swiftlint.yml; \
	else \
		echo "提示：未安装 swift-format 或 swiftlint，无法自动格式化（可通过 brew install swift-format swiftlint 安装）。"; \
	fi

check: lint build test

open-xcode:
	open Package.swift

clean:
	swift package clean
	rm -rf dist
