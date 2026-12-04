# PersonalInputService: one app that holds the macOS permissions and runs the repo's services.
ROOT   := $(abspath ..)
NAME   := PersonalInputService
LABEL  := dev.smallboss.personal-input-service
BUILD  := $(ROOT)/service/build
BUNDLE := $(BUILD)/$(NAME).app
APP    := $(HOME)/Applications/$(NAME).app
AGENT  := $(HOME)/Library/LaunchAgents/$(LABEL).plist
DOMAIN := gui/$(shell id -u)

.PHONY: all app services build install uninstall restart reload logs status

all: build

# Everything the service runs. Rebuilding these never needs new permissions.
services:
	cargo build --release --manifest-path $(ROOT)/app/Cargo.toml
	$(MAKE) -C $(ROOT)/driver daemon tools

# The app bundle. Rebuilding it changes its signature, so macOS asks for the permissions again:
# only needed when Sources/main.swift, Info.plist or the icon change.
app:
	rm -rf $(BUNDLE) && mkdir -p $(BUNDLE)/Contents/MacOS $(BUNDLE)/Contents/Resources
	cp Info.plist $(BUNDLE)/Contents/Info.plist
	swift icon/make-icon.swift $(BUILD) >/dev/null
	iconutil -c icns $(BUILD)/$(NAME).iconset -o $(BUNDLE)/Contents/Resources/$(NAME).icns
	swiftc -O Sources/main.swift -o $(BUNDLE)/Contents/MacOS/$(NAME)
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
