# PersonalInputService: one app that holds the macOS permissions and runs the repo's services.
ROOT   := $(abspath ..)
NAME   := PersonalInputService
LABEL  := dev.smallboss.personal-input-service
BUILD  := $(ROOT)/service/build
BUNDLE := $(BUILD)/$(NAME).app
APP    := $(HOME)/Applications/$(NAME).app
AGENT  := $(HOME)/Library/LaunchAgents/$(LABEL).plist
DOMAIN := gui/$(shell id -u)
# Extra swiftc flags, e.g. "-target arm64-apple-macos13.0" for a release that runs on older macOS
# (scripts/package.sh sets this; plain swiftc targets the macOS it runs on).
SWIFTFLAGS ?=
# Hash of everything that goes into the app bundle. scripts/install.sh only replaces an installed
# bundle (and so loses its permissions) when this changes.
BUNDLE_SHA = $(shell cat Sources/main.swift Info.plist icon/make-icon.swift | shasum -a 256 | cut -d' ' -f1)

.PHONY: all app services build install uninstall restart reload logs status package

all: build

# Everything the service runs. Rebuilding these never needs new permissions.
services:
	cargo build --release --manifest-path $(ROOT)/app/Cargo.toml
	$(MAKE) -C $(ROOT)/driver daemon tools SWIFTFLAGS='$(SWIFTFLAGS)'

# The app bundle. Rebuilding it changes its signature, so macOS asks for the permissions again:
# only needed when Sources/main.swift, Info.plist or the icon change.
app:
	rm -rf $(BUNDLE) && mkdir -p $(BUNDLE)/Contents/MacOS $(BUNDLE)/Contents/Resources
	cp Info.plist $(BUNDLE)/Contents/Info.plist
	swift icon/make-icon.swift $(BUILD) >/dev/null
	iconutil -c icns $(BUILD)/$(NAME).iconset -o $(BUNDLE)/Contents/Resources/$(NAME).icns
	swiftc -O $(SWIFTFLAGS) Sources/main.swift -o $(BUNDLE)/Contents/MacOS/$(NAME)
	echo $(BUNDLE_SHA) > $(BUNDLE)/Contents/Resources/bundle.sha
	codesign --force --sign - --identifier $(LABEL) $(BUNDLE)

build: services
	@test -d $(BUNDLE) || $(MAKE) app

# Copies the app to ~/Applications and starts it at login.
# This may run inside the service itself (web app → "Rebuild & reinstall"): stopping the agent
# kills this make too. So copy everything first, then let launchd restart the agent (kickstart -k
# finishes even if we die), and only when the agent is not loaded or its plist changed, re-load
# it from a shell that ignores the SIGTERM the bootout sends to our process group.
install: build
	@mkdir -p $(dir $(APP)) $(dir $(AGENT)) $(ROOT)/service/logs
	rm -rf $(APP).new && cp -R $(BUNDLE) $(APP).new && rm -rf $(APP) && mv $(APP).new $(APP)
	sed -e 's#@APP@#$(APP)#g' -e 's#@ROOT@#$(ROOT)#g' launchagent.plist > $(AGENT).new
	@echo "Installed $(APP). If macOS asks, grant it Input Monitoring + Accessibility."
	@if launchctl print $(DOMAIN)/$(LABEL) >/dev/null 2>&1 && cmp -s $(AGENT).new $(AGENT); then \
		rm -f $(AGENT).new; echo "restarting the agent"; launchctl kickstart -k $(DOMAIN)/$(LABEL); \
	else \
		mv -f $(AGENT).new $(AGENT); echo "loading the agent"; \
		/bin/sh -c "trap '' TERM HUP INT; launchctl bootout $(DOMAIN)/$(LABEL) 2>/dev/null; launchctl bootstrap $(DOMAIN) $(AGENT)" </dev/null >/dev/null 2>&1 & \
	fi

# Release tarball for other Macs (same script as .github/workflows/release.yml): dist/*.tar.gz
package:
	$(ROOT)/scripts/package.sh $(ROOT)/dist

uninstall:
	-launchctl bootout $(DOMAIN)/$(LABEL)
	rm -f $(AGENT)
	rm -rf $(APP)

restart:
	launchctl kickstart -k $(DOMAIN)/$(LABEL)

# Re-read services.json (enable/disable services).
reload:
	launchctl kill HUP $(DOMAIN)/$(LABEL)

status:
	@cat $(ROOT)/service/run/state.json 2>/dev/null || echo "not running"

logs:
	tail -n 40 -f $(ROOT)/service/logs/*.log
