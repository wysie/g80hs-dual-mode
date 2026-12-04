SWIFTC ?= swiftc
BUILD_DIR ?= .build
MACOS_DEPLOYMENT_TARGET ?= 15.0
PROBE := $(BUILD_DIR)/g80hs-probe
APP := $(BUILD_DIR)/Odyssey\ Dual\ Mode.app
APP_EXECUTABLE := $(APP)/Contents/MacOS/OdysseyDualMode
APP_CONTENTS := $(BUILD_DIR)/Odyssey Dual Mode.app/Contents
SWIFT_FLAGS := -target arm64-apple-macosx$(MACOS_DEPLOYMENT_TARGET) -warnings-as-errors -module-cache-path $(BUILD_DIR)/module-cache
COMMON_SOURCES := Sources/Monitor.swift Sources/DisplaySettings.swift

.PHONY: all app
all: $(PROBE) app
app: $(APP_EXECUTABLE)

$(PROBE): $(COMMON_SOURCES) Sources/Probe/main.swift Makefile
	mkdir -p $(BUILD_DIR)/module-cache
	$(SWIFTC) $(SWIFT_FLAGS) -o $@ $(filter %.swift,$^)

$(APP_EXECUTABLE): $(COMMON_SOURCES) Sources/MenuBar/App.swift Sources/MenuBar/Info.plist Makefile
	mkdir -p $(BUILD_DIR)/module-cache "$(APP_CONTENTS)/MacOS"
	cp Sources/MenuBar/Info.plist "$(APP_CONTENTS)/Info.plist"
	$(SWIFTC) $(SWIFT_FLAGS) -o "$@" $(filter %.swift,$^)
	codesign --force --sign - "$(APP_CONTENTS)/.."
