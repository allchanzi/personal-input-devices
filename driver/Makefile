# personalinputd: input driver (macOS) for the Razer Tartarus Pro, Logitech mice and Sofle driver keys. Runs under PersonalInputService (see ../service).
DIR   := $(abspath .)
BUILD := $(DIR)/build
RUN   := $(DIR)/tools/run-in-service.sh
SWIFTFLAGS ?=

.PHONY: all daemon tools check reload listen ledtest sideled

all: daemon tools

daemon:
	swift build -c release
	@mkdir -p $(BUILD) && rm -f $(BUILD)/personalinputd && cp .build/release/personalinputd $(BUILD)/personalinputd

tools:
	@mkdir -p $(BUILD)
	rm -f $(BUILD)/listen $(BUILD)/razercmd
	swiftc -O $(SWIFTFLAGS) tools/listen.swift -o $(BUILD)/listen
	swiftc -O $(SWIFTFLAGS) tools/razercmd.swift -o $(BUILD)/razercmd

check: daemon
	$(BUILD)/personalinputd --config config.yaml --check

# Re-read config.yaml in the running driver.
reload:
	pkill -HUP -f '$(BUILD)/personalinputd' || echo "personalinputd is not running"

# Raw HID dump for 30 s, under PersonalInputService's permissions.
listen: tools
	$(RUN) $(BUILD)/listen 30

# Lighting test (stops personalinputd while it runs, then starts it again).
ledtest: tools
	@curl -s -H 'X-Devices: 1' -X POST http://localhost:7700/api/service/personalinputd/disable >/dev/null; sleep 1
	-$(RUN) /bin/sh $(DIR)/tools/ledtest.sh
	@curl -s -H 'X-Devices: 1' -X POST http://localhost:7700/api/service/personalinputd/enable >/dev/null

# Probe for the side profile LEDs (stops personalinputd while it runs).
sideled: tools
	@curl -s -H 'X-Devices: 1' -X POST http://localhost:7700/api/service/personalinputd/disable >/dev/null; sleep 1
	-$(RUN) /bin/sh $(DIR)/tools/sideled.sh
	@curl -s -H 'X-Devices: 1' -X POST http://localhost:7700/api/service/personalinputd/enable >/dev/null
