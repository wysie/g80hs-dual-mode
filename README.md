# Odyssey G80HS Dual Mode

Switch the Samsung Odyssey G80HS between native 6K, full-screen 3K, and 24.5-inch 3K from the macOS menu bar. The app and CLI use DDC/CI over the existing display connection.

![Odyssey Dual Mode menu showing the three display modes and the 60 Hz and 120 Hz options for 6K](docs/images/odyssey-menu.png)

## Install

Download the app ZIP from the [latest release](https://github.com/wysie/g80hs-dual-mode/releases/latest), unzip it, and drag **Odyssey Dual Mode** into **Applications**. The release build targets Apple Silicon on macOS 15 or later. Hardware testing used an M4 Max Mac Studio running macOS 27.2.1.

The release is ad hoc signed and has no Apple notarization, so Gatekeeper may block the first launch. After trying to open the app, go to **System Settings → Privacy & Security → Open Anyway** if you trust the download. [Apple’s Gatekeeper instructions](https://support.apple.com/en-us/102445)

If you downloaded the ZIP directly from this repository’s release page and prefer Terminal, this command removes the download quarantine flag from the app in **Applications**. Open the app again afterward.

```sh
xattr -d com.apple.quarantine "/Applications/Odyssey Dual Mode.app"
```

The menu shows the active profile and refresh rate. The picture can go blank while the monitor and Mac reconnect. If the monitor keeps reporting the old signal, the controller tries an alternate refresh rate at the same resolution and then restores the preferred rate if it can verify sync. Recovery took about 50 seconds per switch on the tested DisplayPort connection.

Choose **Launch at Login** in the menu to open Odyssey Dual Mode automatically when you sign in to macOS. If macOS asks for approval, choose **Open Login Items Settings…** in the menu and approve the app. Choose **Launch at Login** again to turn it off.

With two G80HS monitors, choose one under **Monitor** before switching. The list follows the macOS display arrangement from left to right, marks the main display, and shows each display’s numeric EDID serial. The app remembers your selection and saves refresh-rate preferences separately for each display. Selecting a monitor only changes which one the commands target. If your selection is unavailable, use **Monitor** to choose a connected display. With multiple G80HS monitors connected, each selectable unit needs a unique, nonzero EDID serial.

After sending a switch command, the app gives macOS up to two minutes to detect the new display profile. If macOS takes longer, the menu shows a reconnecting status and the app checks for the new signal for another 30 seconds.

## Refresh rates and scaling

The defaults are **120 Hz** for 6K and **330 Hz** for both 3K layouts. The 24.5-inch layout centers the 3K picture in a smaller area of the panel. Set each rate independently under **Refresh Rates**. The menu uses the rates macOS offers at the last observed scaling for each layout.

- **6K at 165 Hz depends on scaling.** On the tested Mac, **2560 × 1440 HiDPI** offered 60 Hz and 120 Hz. macOS also listed 165 Hz at **3840 × 2160 at 1×**, an example of a different scaling choice. Available rates depend on the Mac and display connection.
- **Both 3K menus start with 330 Hz.** Each menu shows that default until the app observes the layout in use. It then lists the rates macOS exposed at that layout’s scaling.

Selecting a rate saves it for later switches. Use the profile’s switch command to apply it to the current display. If macOS does not offer the requested rate or the monitor loses sync, the app reports the working rate it kept or restored.

The switcher remembers the last macOS **Looks like** resolution for each layout on each G80HS. Set the resolution in **System Settings → Displays**. The switcher saves it when you switch profiles and restores it when you return. On the first visit to a layout, it uses the scaling macOS selects. If the preferred refresh rate is unavailable at the saved resolution, it can use a supported rate at that resolution and report the difference.

## Build from source

Build with the macOS developer tools on an Apple Silicon Mac.

```sh
make
open '.build/Odyssey Dual Mode.app'
```

## Command-line tool

```sh
.build/g80hs-probe
.build/g80hs-probe --capabilities
.build/g80hs-probe --list
.build/g80hs-probe --set 3k
.build/g80hs-probe --set 3k-24
.build/g80hs-probe --set 6k
.build/g80hs-probe --set 3k --refresh-rate 240
```

With multiple G80HS monitors, run `--list` and put `--monitor SERIAL` before the operation to target one by its listed numeric serial.

Run the CLI from the Mac’s desktop session with the monitor awake. The CLI shares the menu bar app’s saved resolutions and uses the same default refresh rates. `--refresh-rate` overrides the rate for one invocation. Its JSON records the requested and actual rates, logical and rendered dimensions, and any display settings warning. Invoking it without `--set` captures the current EDID profile, macOS timing, and read-only DDC/CI readings. Keep captures local or redact device identifiers and EDID fingerprints before sharing.

## Hardware verification

On an M4 Max Mac Studio with a CalDigit TS5 Plus, the shared app and CLI controller verified a **24.5-inch 3K signal at 330 Hz**. The monitor reported the smaller layout separately from full-screen 3K. A previous full-screen 3K round trip verified recovery at **3K at 60 Hz** and **6K at 120 Hz** without a power cycle. Diagnostic commands also reached full-screen 3K at 330 Hz on this setup.

## Technical documentation

- [Protocol and hardware findings](docs/protocol.md) covers the VCP registers, raw DDC/CI frames, EDID changes, recovery sequence, and how to reproduce the Samsung binary analysis.
- [Windows port guide](docs/windows.md) covers physical monitor discovery, the public Win32 APIs, a C++ command example, and how to verify a switch after display re-enumeration.
