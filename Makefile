# Makefile for Flutter projects

.PHONY: all clean install run test format analyze build apk web logs restart killall b64 \
	help init hook fix test-coverage deps \
	create-platform remove-platform \
	create-android create-ios create-linux create-macos create-web create-windows \
	remove-android remove-ios remove-linux remove-macos remove-web remove-windows \
	build-apk build-aab build-ios build-web build-linux build-macos build-windows \
	run-web run-chrome serve

# ==============================================================================
# Variables
# ==============================================================================
APP_NAME = $(shell grep 'name:' pubspec.yaml | awk '{print $$2}')
DEV_DEVICE ?= macos # Default device for 'run'
LAST_LOG_LINES ?= 25 # Default number of lines for 'logs'
WEB_PORT_FILE = .web_port
LAST_RUN_COMMAND_FILE = .last_run_command
FLUTTER ?= flutter
BUILD_ARGS ?=
RELEASE_ROOT ?= .artifacts/releases

# Define color codes for output
INFO := [0;32m
WARN := [0;33m
ERROR := [0;31m
RESET := [0m

# Reusable logic to show URLs
define _SHOW_URLS
	@bash -c ' \
		for i in {1..60}; do \
			if [ -f .$(APP_NAME).log ]; then \
				URL_LINE=$$(grep -m 1 -E "is being served at|is available at|listening on" .$(APP_NAME).log); \
				if [ -n "$$URL_LINE" ]; then \
					URL=$$(echo "$$URL_LINE" | awk '\''{print $$NF}'\''); \
					IP=$$(ip -4 addr show | grep '\''inet '\'' | grep -v 127.0.0.1 | awk '\''{print $$2}'\'' | cut -d/ -f1 | head -n 1); \
					PORT=$$(echo "$$URL" | sed '\''s/.*://'\''); \
					echo "$(INFO)[INFO]$(RESET) App running on $$URL or http://$$IP:$$PORT"; \
					exit 0; \
				fi; \
			fi; \
			sleep 1; \
		done; \
		echo "$(ERROR)[ERROR]$(RESET) Could not determine web server URL from logs after 60 seconds."; \
		tail -n 20 .$(APP_NAME).log; \
		exit 1; \
	'
endef

# ==============================================================================
# Default Target
# ==============================================================================
all: help

help: ## Show this help message
	@echo "Usage: make [target]"
	@echo ""
	@echo "Targets:"
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}'

init: hook ## Initialize the checkout's versioned Git hooks

hook: ## Enable the repository's Git hooks
	@set -e; \
		test -x .github/hooks/pre-push && test -x .github/hooks/pre-push.sh && \
		test -x .github/hooks/commit-msg || { \
			echo "Run make hook from the WebexLite repository root with executable hook scripts." >&2; exit 1; \
		}; \
		active_hooks=$$(git rev-parse --path-format=absolute --git-path hooks); \
		target_hooks=$$(cd .github/hooks && pwd -P); \
		active_dir=$$(cd "$$active_hooks" 2>/dev/null && pwd -P) || active_dir=; \
		if [ "$$active_dir" = "$$target_hooks" ] && \
			[ "$$(git config --local --get core.hooksPath)" = .github/hooks ]; then exit 0; fi; \
		if [ "$$active_dir" != "$$target_hooks" ]; then \
			for existing in "$$active_hooks"/*; do \
				case "$$existing" in *.sample) continue ;; esac; \
				if [ -f "$$existing" ] && [ -x "$$existing" ]; then \
					printf 'Existing Git hook at %s. Keep its configuration and chain the WebexLite hook.\n' "$$existing" >&2; \
					exit 1; \
				fi; \
			done; \
			case "$$(git config --show-scope --get core.hooksPath)" in \
				worktree*|command*) echo "A worktree or command setting overrides core.hooksPath." >&2; exit 1 ;; \
			esac; \
		fi; \
		worktrees=$$(git worktree list --porcelain); \
		if [ "$$(printf '%s\n' "$$worktrees" | grep -c '^worktree ')" -ne 1 ]; then \
			echo "Run make hook in an independent clone to avoid changing shared worktree configuration." >&2; exit 1; \
		fi; \
		git config --local core.hooksPath .github/hooks

# ==============================================================================
# Dependency Management
# ==============================================================================
install: ## Install dependencies
	@echo "$(INFO)[INFO]$(RESET) Getting Flutter dependencies..."
	@flutter pub get

deps: install ## Alias for install

# ==============================================================================
# Running the App
# ==============================================================================
run: clean install ## Run the app on a specified device (default: macos). Usage: make run DEV_DEVICE=linux
	@echo "run" > $(LAST_RUN_COMMAND_FILE)
	@$(MAKE) -s killall
	@echo "$(INFO)[INFO]$(RESET) Running $(APP_NAME) on $(DEV_DEVICE)..."
	@nohup flutter run -d $(DEV_DEVICE) > .$(APP_NAME).log 2>&1 &
	@echo $$! > .$(APP_NAME).pid
	@echo "$(INFO)[INFO]$(RESET) App is running in the background. Logs are in .$(APP_NAME).log"

run-chrome: ## Run the app on Chrome. Uses port 30303.
	@echo "run-chrome" > $(LAST_RUN_COMMAND_FILE)
	@$(MAKE) -s killall
	@echo "$(INFO)[INFO]$(RESET) Running $(APP_NAME) on chrome with random port..."
	@nohup stdbuf -o0 flutter run -d chrome --web-hostname=0.0.0.0 --web-port=30303 --web-enable-dart-profiling > .$(APP_NAME).log 2>&1 &
	@echo $$! > .$(APP_NAME).pid
	@echo "$(INFO)[INFO]$(RESET) App is running in the background. Waiting for server to start..."
	$(_SHOW_URLS)

serve: ## Serve the web app on 0.0.0.0. Uses port 30303.
	@echo "serve" > $(LAST_RUN_COMMAND_FILE)
	@$(MAKE) -s killall
	@echo "$(INFO)[INFO]$(RESET) Running $(APP_NAME) in web server mode..."
	@nohup stdbuf -o0 flutter run -d web-server --web-hostname=0.0.0.0 --web-port=30303 --web-enable-dart-profiling > .$(APP_NAME).log 2>&1 &
	@echo $$! > .$(APP_NAME).pid
	@echo "$(INFO)[INFO]$(RESET) App is running in the background. Waiting for server to start..."
	$(_SHOW_URLS)

restart: ## Restart the app using the last run command
	@$(MAKE) -s killall
	@echo "$(INFO)[INFO]$(RESET) Restarting $(APP_NAME)..."
	@sleep 2 # Give some time for processes to terminate
	@if [ -f "$(LAST_RUN_COMMAND_FILE)" ]; then \
		LAST_COMMAND=$$(cat $(LAST_RUN_COMMAND_FILE)); \
		echo "$(INFO)[INFO]$(RESET) Restarting with last command: 'make $$LAST_COMMAND'"; \
		$(MAKE) -s $$LAST_COMMAND; \
	else \
		echo "$(WARN)[WARN]$(RESET) '.last_run_command' file not found, defaulting to 'make run'"; \
		$(MAKE) -s run; \
	fi

# ==============================================================================
# Testing & Analysis
# ==============================================================================
test: install ## Run tests
	@echo "$(INFO)[INFO]$(RESET) Running tests for $(APP_NAME)..."
	@flutter test

test-coverage: install ## Run tests and generate coverage report
	@echo "$(INFO)[INFO]$(RESET) Running tests with coverage for $(APP_NAME)..."
	@flutter test --coverage
	@echo "$(INFO)[INFO]$(RESET) Coverage report generated in coverage/lcov.info"

format: ## Format code
	@echo "$(INFO)[INFO]$(RESET) Formatting code..."
	@flutter format .

analyze: ## Analyze code
	@echo "$(INFO)[INFO]$(RESET) Analyzing code..."
	@flutter analyze

fix: ## Apply dart fixes
	@echo "$(INFO)[INFO]$(RESET) Applying dart fixes..."
	@dart fix --apply

# ==============================================================================
# Building
# ==============================================================================
# Every invocation gets its own diagnostics directory, including incremental builds.
# BUILD_ARGS is shell syntax: quote individual arguments containing spaces.
define _RELEASE_DIRECTORY
version=$$(awk '/^version:/{printf "%s", $$2; exit}' pubspec.yaml | tr -c 'A-Za-z0-9._+-' '_'); \
root="$(RELEASE_ROOT)/$(1)"; \
mkdir -p "$$root"; \
release_dir=$$(mktemp -d "$$root/$${version}-$$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX");
endef

define _BUILD_NATIVE
@set -eu; \
$(call _RELEASE_DIRECTORY,$(1)) \
echo "Building $(APP_NAME) release for $(1); diagnostics: $$release_dir"; \
"$(FLUTTER)" build $(2) --release $(3) --split-debug-info="$$release_dir/symbols" $(BUILD_ARGS); \
case "$(1)" in apk|aab) \
	if [ ! -f build/app/outputs/mapping/release/mapping.txt ]; then \
		echo "ERROR: Missing mandatory Android R8 mapping; release diagnostics incomplete." >&2; exit 1; \
	fi; \
	cp build/app/outputs/mapping/release/mapping.txt "$$release_dir/r8-mapping.txt" ;; \
esac; \
echo "Release build complete: $(4); archive matching package and $$release_dir privately."
endef

build: ## Build for a specific platform. Usage: make build PLATFORM=linux
	@case "$(PLATFORM)" in \
		android|apk) target=apk ;; \
		appbundle|aab) target=aab ;; \
		ios|macos|linux|windows|web) target="$(PLATFORM)" ;; \
		*) echo "ERROR: Set PLATFORM=android|apk|appbundle|aab|ios|macos|linux|windows|web" >&2; exit 1 ;; \
	esac; \
	$(MAKE) --no-print-directory "build-$$target"

build-apk: ## Build release Android APKs, split per ABI
	$(call _BUILD_NATIVE,apk,apk,--split-per-abi,build/app/outputs/flutter-apk/)

build-aab: ## Build release Android App Bundle
	$(call _BUILD_NATIVE,aab,appbundle,,build/app/outputs/bundle/release/)

build-ios: ## Build unsigned release iOS .app (not an installable IPA)
	$(call _BUILD_NATIVE,ios,ios,--no-codesign,build/ios/iphoneos/)

build-web: ## Build isolated release web bundle without source maps
	@set -eu; \
	$(call _RELEASE_DIRECTORY,web) \
	"$(FLUTTER)" build web --release --no-source-maps --output="$$release_dir/bundle" $(BUILD_ARGS); \
	runtime_env="$$release_dir/bundle/assets/.env"; \
	if [ ! -f "$$runtime_env" ]; then \
		echo "ERROR: Missing web runtime environment asset; release is not safe to publish." >&2; exit 1; \
	fi; \
	awk '/^CLIENT_ID=/{print; exit}' "$$runtime_env" > "$$release_dir/web.env.public"; \
	printf 'CLIENT_SECRET=\n' >> "$$release_dir/web.env.public"; \
	mv "$$release_dir/web.env.public" "$$runtime_env"; \
	echo "Release build complete: $$release_dir/bundle (no upload or deployment)."

build-linux: ## Build release Linux app on a Linux host
	$(call _BUILD_NATIVE,linux,linux,,build/linux/<architecture>/release/bundle/)

build-macos: ## Build release macOS app on a macOS host
	$(call _BUILD_NATIVE,macos,macos,,build/macos/Build/Products/Release/)

build-windows: ## Build release Windows app on a Windows host
	$(call _BUILD_NATIVE,windows,windows,,build/windows/<architecture>/runner/Release/)

# ==============================================================================
# Platform Management
# ==============================================================================
create-platform: ## Create platform-specific code. Usage: make create-platform PLATFORM=windows
	@if [ -z "$(PLATFORM)" ]; then \
		echo "$(ERROR)[ERROR]$(RESET) PLATFORM variable is not set. Usage: make create-platform PLATFORM=<platform>"; \
		exit 1; \
	fi
	@echo "$(INFO)[INFO]$(RESET) Creating platform code for $(PLATFORM)..."
	@flutter create --platforms=$(PLATFORM) .

remove-platform: ## DANGEROUS: Remove platform-specific code. Usage: make remove-platform PLATFORM=windows
	@if [ -z "$(PLATFORM)" ]; then \
		echo "$(ERROR)[ERROR]$(RESET) PLATFORM variable is not set. Usage: make remove-platform PLATFORM=<platform>"; \
		exit 1; \
	fi
	@echo "$(WARN)[WARN]$(RESET) This will permanently delete the '$(PLATFORM)' directory. Are you sure? [y/N]" && read ans && [ $${ans:-N} = y ]
	@echo "$(INFO)[INFO]$(RESET) Removing platform code for $(PLATFORM)..."
	@rm -rf $(PLATFORM)

create-android: ## Create Android platform code
	@$(MAKE) -s create-platform PLATFORM=android

create-ios: ## Create iOS platform code
	@$(MAKE) -s create-platform PLATFORM=ios

create-linux: ## Create Linux platform code
	@$(MAKE) -s create-platform PLATFORM=linux

create-macos: ## Create macOS platform code
	@$(MAKE) -s create-platform PLATFORM=macos

create-web: ## Create web platform code
	@echo "$(INFO)[INFO]$(RESET) Creating platform code for $(PLATFORM)..."
	@flutter create --platforms=$(PLATFORM) .

create-windows: ## Create Windows platform code
	@echo "$(INFO)[INFO]$(RESET) Creating platform code for $(PLATFORM)..."
	@flutter create --platforms=$(PLATFORM) .

remove-android: ## DANGEROUS: Remove Android platform code
	@$(MAKE) -s remove-platform PLATFORM=android

remove-ios: ## DANGEROUS: Remove iOS platform code
	@$(MAKE) -s remove-platform PLATFORM=ios

remove-linux: ## DANGEROUS: Remove Linux platform code
	@$(MAKE) -s remove-platform PLATFORM=linux

remove-macos: ## DANGEROUS: Remove macOS platform code
	@$(MAKE) -s remove-platform PLATFORM=macos

remove-web: ## DANGEROUS: Remove web platform code
	@$(MAKE) -s remove-platform PLATFORM=web

remove-windows: ## DANGEROUS: Remove Windows platform code
	@$(MAKE) -s remove-platform PLATFORM=windows

# ==============================================================================
# Utilities & Cleanup
# ==============================================================================
clean: ## Clean build artifacts
	@echo "$(INFO)[INFO]$(RESET) Cleaning build artifacts..."
	@flutter clean
	@rm -f .$(APP_NAME).log .$(APP_NAME).pid $(LAST_RUN_COMMAND_FILE)

logs: ## Show logs. Usage: make logs LAST_LOG_LINES=50
	@echo "$(INFO)[INFO]$(RESET) Showing last $(LAST_LOG_LINES) lines of .$(APP_NAME).log"
	@tail -n $(LAST_LOG_LINES) .$(APP_NAME).log

killall: ## Kill all running instances of the app
	@echo "$(INFO)[INFO]$(RESET) Killing all instances of $(APP_NAME)..."
	@if [ -f .$(APP_NAME).pid ]; then \
		PID=$$(cat .$(APP_NAME).pid); \
		if [ -n "$$PID" ]; then \
			echo "$(INFO)[INFO]$(RESET) Found PID $$PID from .$(APP_NAME).pid. Killing it..."; \
			kill -9 $$PID 2>/dev/null || true; \
		fi; \
	fi
	@if [ -f $(WEB_PORT_FILE) ]; then \
		PORT=$$(cat $(WEB_PORT_FILE)); \
		if [ -n "$$PORT" ]; then \
			PID=$$(ss -tulnp | grep ":$$PORT" | awk -F'pid=' '{print $$2}' | awk -F',' '{print $$1}') ; \
			if [ -n "$$PID" ]; then \
				echo "$(WARN)[WARN]$(RESET) Found process $$PID listening on port $$PORT. Killing it..."; \
				kill -9 $$PID 2>/dev/null || true; \
			fi; \
		fi; \
	fi
	@rm -f .$(APP_NAME).pid $(WEB_PORT_FILE)
	@echo "$(INFO)[INFO]$(RESET) All instances of $(APP_NAME) killed."

b64: ## Convert Android keystore to base64
	@if [ -f android/android-prod.keystore ]; then \
		echo "$(INFO)[INFO]$(RESET) Converting android/android-prod.keystore to base64..."; \
		base64 -i android/android-prod.keystore > android/.android-prod.keystore.base64; \
		echo "$(INFO)[INFO]$(RESET) Base64 content written to android/.android-prod.keystore.base64"; \
	else \
		echo "$(ERROR)[ERROR]$(RESET) android/android-prod.keystore not found."; \
		exit 1; \
	fi

icons: ## Generate app icons
	@echo "$(INFO)[INFO]$(RESET) Generating app icons..."
	@dart run flutter_launcher_icons
