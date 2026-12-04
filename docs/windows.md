# Building a Windows port

Samsung’s Windows Display Manager 1.4.0 already calls the public Win32 `SetVCPFeature` function for Dual Mode. A standalone application can send the same DDC/CI command through `Dxva2.dll` and handle the display reconnect through the Windows display configuration APIs. The protocol has been verified on a G80HS connected to macOS. The steps below describe the Windows implementation and its remaining hardware checks. [Protocol and hardware findings](protocol.md) · [Microsoft low-level monitor configuration](https://learn.microsoft.com/en-us/windows/win32/monitor/using-the-low-level-monitor-configuration-functions)

## Select and open the physical monitor

1. Use `GetDisplayConfigBufferSizes` and `QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS)` to enumerate active display paths. Retry buffer allocation if the topology changes during enumeration. [Microsoft `QueryDisplayConfig`](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-querydisplayconfig)
2. Call `DisplayConfigGetDeviceInfo` for each target with `DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME`. Match the Samsung G80HS EDID manufacturer and product (`SAM` with `0x7C5C` or `0x7C5A`), using the EDID fields only when `edidIdsValid` is set. `monitorDevicePath` can be used with SetupAPI to match the device. When two identical displays are present, use the selected adapter and connector and, where available, the EDID serial to disambiguate. [Microsoft target identity structure](https://learn.microsoft.com/en-us/windows/win32/api/wingdi/ns-wingdi-displayconfig_target_device_name)
3. Use `DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME` to get the matching source’s GDI name. Match it to `MONITORINFOEXW.szDevice` on an `HMONITOR` from `EnumDisplayMonitors`. Use `GetNumberOfPhysicalMonitorsFromHMONITOR` and `GetPhysicalMonitorsFromHMONITOR` to open the physical display. If a cloned or tiled setup produces an ambiguous mapping, ask the user to identify a unique target before sending a SET. Release physical handles with `DestroyPhysicalMonitors` and obtain new handles after the switch. [Microsoft source identity structure](https://learn.microsoft.com/en-us/windows/win32/api/wingdi/ns-wingdi-displayconfig_source_device_name) · [Microsoft physical monitor enumeration](https://learn.microsoft.com/en-us/windows/win32/api/physicalmonitorenumerationapi/nf-physicalmonitorenumerationapi-getphysicalmonitorsfromhmonitor)

## Send the mode request

Use the Windows SDK’s `lowlevelmonitorconfigurationapi.h` and link `Dxva2.lib`. Run DDC calls off the UI thread and serialize access per monitor. A read of `0xFC` with bit 1 set is the capability check. The code below takes an already identified physical monitor handle. A `TRUE` return from `SetVCPFeature` reports the result of sending the request and the caller still needs to verify the active display. [Microsoft `GetVCPFeatureAndVCPFeatureReply`](https://learn.microsoft.com/en-us/windows/win32/api/lowlevelmonitorconfigurationapi/nf-lowlevelmonitorconfigurationapi-getvcpfeatureandvcpfeaturereply) · [Microsoft `SetVCPFeature`](https://learn.microsoft.com/en-us/windows/win32/api/lowlevelmonitorconfigurationapi/nf-lowlevelmonitorconfigurationapi-setvcpfeature)

```cpp
#include <windows.h>
#include <lowlevelmonitorconfigurationapi.h>

#pragma comment(lib, "Dxva2.lib")

enum class DualMode : DWORD {
    Native6K = 0x0200u,
    FullScreen3K = 0x0201u,
    Compact3K = 0x0202u,
};

// The caller owns g80hs and has verified this handle belongs to the selected G80HS.
bool RequestDualMode(HANDLE g80hs, DualMode target) {
    DWORD support = 0;
    if (!GetVCPFeatureAndVCPFeatureReply(g80hs, 0xFC, nullptr, &support, nullptr) ||
        (support & 0x0002u) == 0) {
        return false;
    }

    DWORD status = 0;
    if (!GetVCPFeatureAndVCPFeatureReply(g80hs, 0xF0, nullptr, &status, nullptr)) {
        return false;
    }

    return SetVCPFeature(g80hs, 0xF0, static_cast<DWORD>(target)) != FALSE;
}
```

Keep the full 16-bit command in the `DWORD` API argument. The `0xFF` maximum observed in the GET reply does not bound the setter’s packed command word. The default capability list can omit both vendor-specific registers. Use the direct GET results after matching the monitor identity.

## Verify the new signal

After sending the command, release old DDC handles and re-enumerate the active paths. Expect the same display to appear with product ID `0x7C5C` for 6K or `0x7C5A` for either 3K layout. To identify the layout, check `(status >> 2) & 0x03` from VCP `0xF0`. Selector `0` is 6K, `1` is full-screen 3K, and `2` is 24.5-inch 3K. Use the path’s target signal timing to confirm active dimensions and refresh rate. The graphics driver may select a rate below the advertised maximum. Use a bounded wait with display-change notifications or periodic topology checks because the selector and EDID can disagree during a transition. [Microsoft `QueryDisplayConfig`](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-querydisplayconfig) · [Microsoft target signal structure](https://learn.microsoft.com/en-us/windows/win32/api/wingdi/ns-wingdi-displayconfig_video_signal_info)

For a monitor-side check, Win32 `GetTimingReport` issues the same DDC/CI timing request that worked on the G80HS over DisplayPort from macOS. The original macOS menu app could see the new EDID while the monitor showed “No input,” so checking the timing report gives Windows ports an independent signal to log. [Monitor-side input timing](protocol.md#monitor-side-input-timing) · [Microsoft `GetTimingReport`](https://learn.microsoft.com/en-us/windows/win32/api/lowlevelmonitorconfigurationapi/nf-lowlevelmonitorconfigurationapi-gettimingreport)

If the 6K return stalls at a high refresh rate, reproduce the sequence that worked on the Mac. Enumerate modes for the original 3K source with `EnumDisplaySettingsExW`, select a listed 120 Hz mode with the same pixel dimensions, and validate it with `ChangeDisplaySettingsExW` using `CDS_TEST`. Apply the temporary mode without `CDS_UPDATEREGISTRY`, reacquire the correct monitor handle, and send `0xF0=0x0200`. If the request fails and the monitor remains in 3K, restore the previous Windows timing if it is still available. This is a recovery path to test on Windows hardware. [Microsoft `EnumDisplaySettingsExW`](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-enumdisplaysettingsexw) · [Microsoft `ChangeDisplaySettingsExW`](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-changedisplaysettingsexw)

## Test a Windows implementation

A physical joystick switch returned the picture in under five seconds on a Windows host with the G80HS connected through a CalDigit TS5 Plus. A port should measure its own command path and verify the active signal. [Windows comparison](protocol.md#windows-comparison)

Record the Windows version, GPU and driver, connection type, EDID product ID, active signal, and raw `0xFC` and `0xF0` replies. Test 6K → full-screen 3K → 24.5-inch 3K → 6K on a single directly connected G80HS. Record whether 6K restoration requires the 120 Hz preparation step and the time it takes for the display to reappear. Keep device serials and EDID fingerprints out of public test reports.
