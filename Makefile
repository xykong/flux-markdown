.PHONY: all check_node build_renderer generate app app-debug test test-web test-app test-scripts check-fast ci-linux doctor install install-debug dmg release delete-release check_toolchain clean

HOST_ARCH := $(shell uname -m)
DEBUG_DERIVED_DATA := $(CURDIR)/build/DerivedData-Debug

all: app

check_node:
	@node -e 'const [maj,min]=process.versions.node.split(".").map(Number); const ok=(maj===20&&min>=19)||(maj===22&&min>=12)||maj>22; if(!ok){console.error("Error: Node.js "+process.versions.node+" does not satisfy Vite 7 engine requirement (^20.19.0 || >=22.12.0; CI uses Node 24)."); process.exit(1);}'

web-renderer/node_modules/.dependencies-installed: web-renderer/package.json web-renderer/package-lock.json
	@$(MAKE) check_node
	cd web-renderer && npm ci --no-audit --no-fund --loglevel=warn
	touch $@

build_renderer: check_node web-renderer/node_modules/.dependencies-installed
	@if bash scripts/lib/renderer-stamp.sh check; then \
		echo "✅ web-renderer/dist up to date (set FORCE_RENDERER=1 to force rebuild)"; \
	else \
		(cd web-renderer && npm run build) && \
		if [ -f scripts/issue64/asset-closure.py ]; then \
			bash scripts/lib/python.sh scripts/issue64/asset-closure.py >/dev/null || exit 1; \
		fi && \
		bash scripts/lib/renderer-stamp.sh write; \
	fi

generate: build_renderer
	@if ! command -v xcodegen >/dev/null; then \
		echo "Error: xcodegen is not installed. Please install it with 'brew install xcodegen'"; \
		exit 1; \
	fi
	@if [ -L .version ] || [ ! -f .version ]; then \
		echo "Error: Missing or non-regular tracked .version file; restore it with 'git checkout -- .version' and retry." >&2; \
		exit 1; \
	fi; \
	full_v=$$(/usr/bin/awk 'NR==1{v=$$0} END{if(NR==1 && v ~ /^[0-9]+\.[0-9]+\.[0-9]+$$/) print v; else exit 1}' .version 2>/dev/null) || { \
		echo "Error: Malformed .version file; expected a single MAJOR.MINOR.BUILD numeric line. Restore it with 'git checkout -- .version' and retry." >&2; \
		exit 1; \
	}; \
	major=$${full_v%%.*}; \
	rest=$${full_v#*.}; \
	minor=$${rest%%.*}; \
	build=$${rest#*.}; \
	ver_stamp="build/xcodegen-version.stamp"; \
	mkdir -p build; \
	prev_v=$$(cat "$$ver_stamp" 2>/dev/null || true); \
	if [ "$$prev_v" != "$$full_v" ] || [ ! -d FluxMarkdown.xcodeproj ]; then \
		echo "Generating Project with Version: $$full_v (Major: $$major, Minor: $$minor, Build: $$build)"; \
		MARKETING_VERSION=$$full_v CURRENT_PROJECT_VERSION=$$build xcodegen generate --quiet; \
		printf '%s\n' "$$full_v" > "$$ver_stamp"; \
	else \
		MARKETING_VERSION=$$full_v CURRENT_PROJECT_VERSION=$$build xcodegen generate --use-cache --quiet; \
	fi

app: check_toolchain generate
	@echo "🔨 Building application in $(or $(CONFIGURATION),Release) configuration ($(HOST_ARCH))..."
	@err_log=$$(mktemp "$${TMPDIR:-/tmp}/flux-xcodebuild-err.XXXXXX") || exit 1; \
	trap 'rm -f "$$err_log"' EXIT INT TERM HUP; \
	if ! xcodebuild -project FluxMarkdown.xcodeproj -scheme Markdown -configuration $(or $(CONFIGURATION),Release) -destination 'platform=macOS,arch=$(HOST_ARCH)' $(if $(LOCAL_DEPLOYMENT_TARGET),MACOSX_DEPLOYMENT_TARGET=$(LOCAL_DEPLOYMENT_TARGET)) build -quiet 2>"$$err_log"; then \
		cat "$$err_log" >&2; \
		exit 1; \
	fi; \
	if [ -f scripts/issue64/asset-closure.py ]; then \
		settings_out=$$(mktemp "$${TMPDIR:-/tmp}/flux-build-settings.XXXXXX") || exit 1; \
		trap 'rm -f "$$err_log" "$$settings_out"' EXIT INT TERM HUP; \
		if ! xcodebuild -project FluxMarkdown.xcodeproj -scheme Markdown -configuration $(or $(CONFIGURATION),Release) -destination 'platform=macOS,arch=$(HOST_ARCH)' $(if $(LOCAL_DEPLOYMENT_TARGET),MACOSX_DEPLOYMENT_TARGET=$(LOCAL_DEPLOYMENT_TARGET)) -showBuildSettings >"$$settings_out" 2>"$$err_log"; then \
			cat "$$err_log" >&2; \
			echo "Error: failed to read Markdown build settings for packaged renderer verification." >&2; \
			exit 1; \
		fi; \
		built_dir=$$(awk '/^[[:space:]]*BUILT_PRODUCTS_DIR = /{sub(/^[[:space:]]*BUILT_PRODUCTS_DIR = /, ""); print; exit}' "$$settings_out"); \
		if [ -z "$$built_dir" ]; then \
			echo "Error: BUILT_PRODUCTS_DIR missing from Markdown build settings; refusing to skip packaged renderer verification." >&2; \
			exit 1; \
		fi; \
		app_bundle="$$built_dir/FluxMarkdown.app"; \
		appex_bundle="$$app_bundle/Contents/PlugIns/MarkdownPreview.appex"; \
		bash scripts/lib/python.sh scripts/issue64/asset-closure.py --extension-bundle "$$appex_bundle" >/dev/null || exit 1; \
		bash scripts/lib/python.sh scripts/issue64/asset-closure.py "$$app_bundle" >/dev/null || exit 1; \
	fi
	@echo "✅ Build completed: $(or $(CONFIGURATION),Release) configuration"

app-debug: check_toolchain generate
	@echo "🔨 Building Debug application ($(HOST_ARCH)) with per-worktree DerivedData..."
	@xcodebuild -project FluxMarkdown.xcodeproj -scheme Markdown -configuration Debug -derivedDataPath "$(DEBUG_DERIVED_DATA)" -destination 'platform=macOS,arch=$(HOST_ARCH)' $(if $(LOCAL_DEPLOYMENT_TARGET),MACOSX_DEPLOYMENT_TARGET=$(LOCAL_DEPLOYMENT_TARGET)) build -quiet
	@app_bundle="$(DEBUG_DERIVED_DATA)/Build/Products/Debug/FluxMarkdown.app"; \
	appex_bundle="$$app_bundle/Contents/PlugIns/MarkdownPreview.appex"; \
	if [ -f scripts/issue64/asset-closure.py ]; then \
		bash scripts/lib/python.sh scripts/issue64/asset-closure.py --extension-bundle "$$appex_bundle" >/dev/null || exit 1; \
		bash scripts/lib/python.sh scripts/issue64/asset-closure.py "$$app_bundle" >/dev/null || exit 1; \
	fi
	@echo "✅ Debug build completed: $(DEBUG_DERIVED_DATA)/Build/Products/Debug/FluxMarkdown.app"

check-fast: check_node web-renderer/node_modules/.dependencies-installed
	@cd web-renderer && npm run typecheck
	@bash scripts/lib/python.sh scripts/check-architecture-guardrails.py
	@bash scripts/check-links.sh
	@node go/check.cjs
	@node --test scripts/tests/feishu-notify.test.cjs scripts/tests/feishu-upstream-watch.test.cjs scripts/tests/workflow-security.test.cjs

test-web: check_node web-renderer/node_modules/.dependencies-installed
	@if [ -n "$(FILE)" ]; then \
		cd web-renderer && npx jest --runTestsByPath "$(FILE)"; \
	else \
		cd web-renderer && npm test; \
	fi

test-app: check_toolchain generate
	@xcodebuild test -project FluxMarkdown.xcodeproj -scheme Markdown -configuration Debug -derivedDataPath "$(DEBUG_DERIVED_DATA)" -destination 'platform=macOS,arch=$(HOST_ARCH)' $(if $(LOCAL_DEPLOYMENT_TARGET),MACOSX_DEPLOYMENT_TARGET=$(LOCAL_DEPLOYMENT_TARGET)) $(if $(ONLY),-only-testing:$(ONLY),-skip-testing:MarkdownTests/RenderBenchmarkTests)

test-scripts:
	@bash scripts/lib/python.sh scripts/run-py-tests.py $(if $(SUITE),--suite "$(SUITE)") $(if $(WORKERS),--workers "$(WORKERS)")

ci-linux: check-fast
	@$(MAKE) build_renderer
	@cd web-renderer && npm test && npm run test:bundle

doctor:
	@echo "=== FluxMarkdown Toolchain Doctor ==="
	@echo "Host arch:   $(HOST_ARCH)"
	@echo "Node:        $$(node --version 2>/dev/null || echo MISSING)"
	@echo "Xcode:       $$(xcodebuild -version 2>/dev/null | tr '\n' ' ' || echo MISSING)"
	@echo "XcodeGen:    $$(xcodegen --version 2>/dev/null || echo MISSING)"
	@echo "uv:          $$(uv --version 2>/dev/null || echo MISSING)"
	@echo "Python 3.14: $$(bash scripts/lib/python.sh 2>&1 || true)"

test: check_toolchain generate
	@cd web-renderer && npm run typecheck:test && npm test && npm run test:bundle
	@xcodebuild test -project FluxMarkdown.xcodeproj -scheme Markdown -configuration Debug -destination 'platform=macOS,arch=$(HOST_ARCH)' $(if $(LOCAL_DEPLOYMENT_TARGET),MACOSX_DEPLOYMENT_TARGET=$(LOCAL_DEPLOYMENT_TARGET)) -skip-testing:MarkdownTests/RenderBenchmarkTests

install:
	@echo "🚀 Building and installing Release configuration..."; \
	make app CONFIGURATION=Release && \
	./scripts/install.sh Release true development

install-debug:
	@echo "🚀 Building and installing Debug configuration..."; \
	make app CONFIGURATION=Debug && \
	./scripts/install.sh Debug true development

dmg:
	./scripts/create_dmg.sh

RELEASE_ARGS := $(filter-out release,$(MAKECMDGOALS))
ifeq ($(firstword $(MAKECMDGOALS)),release)
.PHONY: major minor patch
major minor patch:
	@:
ifneq ($(filter-out major minor patch,$(RELEASE_ARGS)),)
$(error Invalid release goal(s): '$(RELEASE_ARGS)'. Usage: make release [major|minor|patch])
endif
ifneq ($(words $(RELEASE_ARGS)),0)
ifneq ($(words $(RELEASE_ARGS)),1)
$(error Too many release goals: '$(RELEASE_ARGS)'. Usage: make release [major|minor|patch])
endif
endif
endif

release:
	./scripts/release.sh $(firstword $(RELEASE_ARGS))

delete-release:
	@if [ -z "$(VERSION)" ]; then \
		echo "Usage: make delete-release VERSION=X.Y.Z" >&2; exit 2; \
	fi
	./scripts/delete_release.sh "$(VERSION)"

check_toolchain:
	@./scripts/check-build-toolchain.sh $(or $(LOCAL_DEPLOYMENT_TARGET),12.0)

clean:
	@if [ -d FluxMarkdown.xcodeproj ]; then \
		xcodebuild -project FluxMarkdown.xcodeproj -scheme Markdown clean; \
	else \
		echo "FluxMarkdown.xcodeproj not found; nothing to clean."; \
	fi
