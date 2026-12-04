SWIFTC ?= swiftc
BUILD_DIR ?= .build
MACOS_DEPLOYMENT_TARGET ?= 15.0
PROBE := $(BUILD_DIR)/g80hs-probe
APP := $(BUILD_DIR)/Odyssey\ Dual\ Mode.app
APP_EXECUTABLE := $(APP)/Contents/MacOS/OdysseyDualMode
APP_CONTENTS := $(BUILD_DIR)/Odyssey Dual Mode.app/Contents
APP_ICON := $(BUILD_DIR)/AppIcon.icns
SWIFT_FLAGS := -target arm64-apple-macosx$(MACOS_DEPLOYMENT_TARGET) -warnings-as-errors -module-cache-path $(BUILD_DIR)/module-cache
COMMON_SOURCES := Sources/Monitor.swift Sources/DisplaySettings.swift

.PHONY: all app
all: $(PROBE) app
app: $(APP_EXECUTABLE)

$(PROBE): $(COMMON_SOURCES) Sources/Probe/main.swift Makefile
	mkdir -p $(BUILD_DIR)/module-cache
	$(SWIFTC) $(SWIFT_FLAGS) -o $@ $(filter %.swift,$^)

$(APP_ICON): Sources/MenuBar/AppIcon.png Makefile
	mkdir -p "$(BUILD_DIR)/AppIcon.iconset"
	@set -e; for size in 16 32 128 256 512; do \
		doubled=$$((size * 2)); \
		sips -z $$size $$size "$<" --out "$(BUILD_DIR)/AppIcon.iconset/icon_$${size}x$${size}.png" > /dev/null; \
		sips -z $$doubled $$doubled "$<" --out "$(BUILD_DIR)/AppIcon.iconset/icon_$${size}x$${size}@2x.png" > /dev/null; \
	done
	iconutil -c icns -o "$@" "$(BUILD_DIR)/AppIcon.iconset"

$(APP_EXECUTABLE): $(COMMON_SOURCES) Sources/MenuBar/App.swift Sources/MenuBar/Info.plist $(APP_ICON) Makefile
	mkdir -p $(BUILD_DIR)/module-cache "$(APP_CONTENTS)/MacOS" "$(APP_CONTENTS)/Resources"
	cp Sources/MenuBar/Info.plist "$(APP_CONTENTS)/Info.plist"
	cp "$(APP_ICON)" "$(APP_CONTENTS)/Resources/AppIcon.icns"
	$(SWIFTC) $(SWIFT_FLAGS) -o "$@" $(filter %.swift,$^)
	codesign --force --sign - "$(APP_CONTENTS)/.."
