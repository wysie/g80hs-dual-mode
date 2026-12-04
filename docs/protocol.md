# Samsung Odyssey G80HS Dual Mode protocol

The G80HS changes its own advertised display profile when Dual Mode is switched. The host sends a Samsung vendor-specific VCP command over standard DDC/CI, then the monitor and graphics stack renegotiate the link. A port needs to handle both the DDC command and the display reconnection.

## Verified hardware behavior

The test used a Samsung Odyssey G80HS (`S32HG806ES` family) on an Apple Silicon M4 Max Mac Studio over DisplayPort. The switch commands worked in the monitor’s default `SEC` profile. No firmware was flashed and no service-menu or profile-activation commands were sent. Samsung rates the display for up to 165 Hz in 6K and 330 Hz in 3K. [Samsung model support](https://www.samsung.com/sg/support/model/LS32HG806ESXXS/) · [Samsung datasheet](https://images.samsung.com/is/content/samsung/assets/de/display/pdf/Datenblatt_Gaming_Monitor_LS32HG806ESXEN.pdf)

| Observed state | EDID product ID | EDID size | Advertised maximum | Active macOS signal |
| --- | --- | ---: | ---: | --- |
| Original 6K | `0x7C5C` | 384 bytes | 165 Hz | 6144×3456 at 120 Hz |
| 3K after software switch | `0x7C5A` | 512 bytes | 330 Hz | 3072×1728 at 330 Hz |
| 3K during 6K recovery | `0x7C5A` | 512 bytes | 330 Hz | 3072×1728 at 120 Hz |
| 24.5-inch 3K | `0x7C5A` | 512 bytes | 330 Hz | 3072×1728 at 60 Hz |
| 24.5-inch 3K at the app default | `0x7C5A` | 512 bytes | 330 Hz | 3072×1728 at 330 Hz |
| Restored 6K | `0x7C5C` | 384 bytes | 165 Hz | 6144×3456 at 120 Hz |

Both EDIDs used manufacturer `SAM` (`0x4C2D` in EDID byte order), announced the name `Odyssey G80HS`, and retained the same numeric serial. The original and restored 6K EDID fingerprints matched. A direct EDID read at I²C address `0x50` confirmed the 3K product ID during recovery and the 6K product ID after restoration.

## VCP registers

| Register | Operation | Interpretation |
| --- | --- | --- |
| `0xFC` | Read | Feature-support bitmask. Samsung’s toolkit tests `flags & 0x0002` for Dual Mode. The tested G80HS returned `0x0002` in both profiles. |
| `0xF0` | Read | Combined status. Samsung’s toolkit extracts `(value >> 2) & 0x03` for Dual Mode and `value & 0x03` for AI Upscaling. |
| `0xF0` | Write `0x0200` | Request 6K native. Verified on the G80HS after the 120 Hz preparation step. |
| `0xF0` | Write `0x0201` | Request 3K high refresh. Verified on the G80HS at 330 Hz. |
| `0xF0` | Write `0x0202` | Request 24.5-inch 3K. Verified by selector `2` and 3K input timing on the G80HS. |

`GET 0xF0` returned `0x0000` in native 6K, `0x0004` in full-screen 3K, and `0x0008` in 24.5-inch 3K. The two 3K layouts share a product ID and can use the same input timing. Use the selector to distinguish them. The monitor returned `0x000C` while settling and has also reported `0x0000` while still advertising the 3K EDID at 120 Hz. Verify the selector, post-switch EDID and active signal together.

The monitor returned `0x00FF` in the maximum field of its `0xF0` GET reply. The setter is a 16-bit command word with operation `0x02` in the high byte and a mode selector in the low byte. Preserve both bytes. The default `SEC` capabilities string omitted `0xF0` and `0xFC`, even though both answered direct queries on this unit. [Community Samsung DDC/CI protocol reference](https://github.com/deddroid/odyssey-ctl/blob/main/docs/PROTOCOL.md)

## Raw DDC/CI frames

Use the 7-bit DDC/CI I²C address `0x37`. The hexadecimal payloads below include the DDC/CI source byte (`0x51`) and exclude the I²C address byte. The checksum byte is the XOR of `0x6E` and all preceding payload bytes.

| Request | Payload |
| --- | --- |
| GET support flags (`0xFC`) | `51 82 01 FC 40` |
| GET status (`0xF0`) | `51 82 01 F0 4C` |
| SET 6K (`0xF0 = 0x0200`) | `51 84 03 F0 02 00 4A` |
| SET 3K (`0xF0 = 0x0201`) | `51 84 03 F0 02 01 4B` |
| SET 24.5-inch 3K (`0xF0 = 0x0202`) | `51 84 03 F0 02 02 48` |

A GET reply is `6E 88 02 result code type max_hi max_lo current_hi current_lo checksum`. Validate the opcode, echoed feature code, frame length, and checksum. A valid result byte of `0x01` indicates an unsupported feature. The checksum is the XOR of `0x50` and all preceding reply bytes. For example, `6E 88 02 00 FC 00 00 0F 00 02 45` reports a current value of `0x0002`. A successful SET has no DDC/CI reply frame. [DDC/CI framing reference](https://github.com/deddroid/odyssey-ctl/blob/main/docs/PROTOCOL.md#1-transport)

On Apple Silicon, `IOAVServiceWriteI2C` accepts `0x37` as the chip address and `0x51` as the data address. The Swift code supplies the rest of the request starting at `0x82` or `0x84`. The probe waits approximately 60 ms before reading the reply, validates the length-declared frame, and ignores trailing buffer bytes. Windows `Dxva2` handles this framing when given a VCP code and value. [Apple Silicon transport reference](https://github.com/waydabber/m1ddc/blob/main/sources/i2c.m) · [Windows `SetVCPFeature`](https://learn.microsoft.com/en-us/windows/win32/api/lowlevelmonitorconfigurationapi/nf-lowlevelmonitorconfigurationapi-setvcpfeature)

## Switching sequence

1. Find a single target with the known G80HS EDID identity. Record the current product ID, active signal, and a way to recognize the same display after its product ID changes.
2. Read `0xFC` and look for bit 1. Confirm that `0xF0` answers, then submit the requested SET once.
3. Allow the link to reconnect. Re-enumerate the display and verify the expected EDID product ID, mode selector and active timing. Reacquire display and DDC handles after a disconnect. Switching between the two 3K layouts can leave the active timing unchanged.
4. For returning to 6K on the tested Mac from high-refresh 3K, first select **3072×1728 at 120 Hz** in macOS, wait for that timing to settle, reacquire DDC access, then send `0xF0=0x0200`. The Mac controller waits up to 120 seconds for macOS to enumerate the new profile after a switch command. On one TS5 Plus trial, macOS took more than 75 seconds to enumerate 6K after leaving the 24.5-inch layout at 330 Hz.

If the wait expires after sending the command, the menu bar app treats the switch as pending and spends up to 30 more seconds checking the monitor’s mode and signal. It leaves the input timing alone during this follow-up.

Multiple attempts to return to 6K while macOS was at 330 Hz left the physical monitor advertising its 3K EDID. A display sleep/wake cycle also left the 3K EDID in place. The successful attempt lowered the 3K refresh rate to 120 Hz and sent the 6K command again. This establishes the sequence that worked on the tested setup. The exact cause of the earlier failures and the need for the same preparation on Windows remain open.

## Monitor-side input timing

In a later menu-bar test, the monitor showed “No input” in both directions until it was power-cycled. The macOS display-driver log recorded a successful mode set before either manual recovery. On the return to 6K, it logged the same 6144×3456 timing before and after the power cycle. The updated controller checks the monitor’s own DDC/CI timing report before it reports a successful switch.

The GET Timing Report request uses opcode `0x07` and payload `51 81 07 B9`. The G80HS replied with `6E 06 4E 03 AB 72 2E D6 54` while displaying the native 6K profile at a nominal 120 Hz. This is the older timing message with a literal length byte of `0x06`. Its status byte `0x03` has the out-of-range and unstable bits clear. The two frequency fields represent 438900 Hz horizontal sync and 119.9 Hz vertical sync. This query is separate from the unsupported VCP reads of `0xAC` and `0xAE`. [VESA DDC/CI v1.1, §4.7](https://manuals.plus/m/a0df82d979045b2d6656a50b7ecd2aca14ef580da7444937b16e3dfcd2e8a572.pdf#page=22)

| macOS profile at nominal 120 Hz | Monitor horizontal / vertical sync | `GET 0xF0` | Observation |
| --- | --- | --- | --- |
| 6K before switching | 438.9 kHz / 119.9 Hz | `0x0000` | Verified baseline |
| 3K just after switching | 438.9 kHz / 119.9 Hz | `0x000C` | Previous 6K timing still reported |
| 3K after timing recovery | 219.4 kHz / 119.9 Hz | `0x0004` | Fresh 3K timing |
| 6K just after switching back | 219.4 kHz / 119.9 Hz | `0x000C` | Previous 3K timing still reported |
| 6K after timing recovery | 438.9 kHz / 119.9 Hz | `0x0000` | Original timing restored |

The monitor can return the previous scan frequencies with its sync-status bits clear. Refresh rate alone cannot distinguish those states because 6K and 3K can both run at 120 Hz. When timing reports are available, the controller checks that the post-switch timing differs from the previous profile and that `0xF0` identifies the requested mode. If the monitor keeps reporting the old signal, it tries a different listed refresh rate at the same pixel dimensions and scaling. Once the monitor reports fresh sync, it tries to reapply the original rate. The changes are scoped to the macOS display session.

On the tested DisplayPort path, the controller successfully completed an unattended 6K → 3K → 6K test without cycling monitor power. The 3K result was 60 Hz (59.9 Hz reported by the monitor, `0xF0=0x0004`) and the restored 6K result was 120 Hz (119.9 Hz reported, `0xF0=0x0000`). The alternate timing took roughly 30 seconds to regain sync in each direction. A separate macOS display rescan left the stale 3K timing in place during testing.

## Comparing a physical switch

Capture the current profile with `g80hs-probe`, note the time, then switch using the monitor’s physical control. Record when the picture returns and capture the new profile. Read macOS’s unified log for the same interval to compare DisplayPort hot-plug, link-training and modeset events with an app-initiated switch. Take the DDC/CI snapshots before touching the control and after the on-screen menu closes so the diagnostic traffic does not affect the test.

The comparison can show whether the physical control produces a different host-visible disconnect, EDID change, or signal timing. It cannot reveal which internal firmware routine ran. Record the connection path and the actual macOS refresh rate for each trial, since the hardware profile and the host’s selected signal timing change separately.

In one physical 6K → 3K trial, the monitor briefly disappeared from the macOS framebuffer registry and reappeared with the 3K profile about 2.5 seconds later. The DisplayPort driver recorded link training. macOS picked a nominal 240 Hz timing initially, then applied its saved 3K timing at 60 Hz. In two readbacks after that change, the monitor still reported the original 6K timing (438.9 kHz horizontal and 119.9 Hz vertical) with `0xF0=0x000C`. The operator reported that the picture returned after about one minute. The physical control can therefore reproduce the same stale-timing state that was observed after software switching.

macOS identified the test connection as DisplayPort tunneled over Thunderbolt through a CalDigit TS5 Plus dock. The direct USB-C-to-DisplayPort path remains untested. Comparing the same physical switch on the direct connection would help isolate the docked path from behavior shared by the Mac and monitor. [Apple external-display troubleshooting](https://support.apple.com/en-us/102501)

### Windows comparison

With the G80HS connected through the same CalDigit TS5 Plus, the operator used the monitor’s joystick on a Windows host and reported that the picture returned in **under five seconds**. The Mac Studio trial with the joystick took about one minute. The Windows timing was observed visually. Its active refresh rate and link diagnostics were unrecorded.

On the Mac, the 3K profile appeared within about 2.5 seconds of disconnection while the display still reported the old 6K timing. The contrast between hosts points to the way the Mac’s display path renegotiates the signal through this hookup. The exact cause remains open.

### Related macOS findings

Apple lists an issue in macOS 27.2 where connecting an external display can restore its settings incorrectly. A G80HS owner also reported a Display Stream Compression error in Apple’s display driver at a particular HiDPI setting over HDMI, reproduced on a Mac Studio and an M3 Max MacBook Pro. These reports cover settings restoration and an HDMI crash. The cause of the docked DisplayPort delay remains unresolved. [Apple release notes](https://developer.apple.com/documentation/macos-release-notes/macos-27_2-release-notes) · [G80HS owner report](https://www.reddit.com/r/HiDPI_monitors/comments/1tq3kol/daily_driving_the_samsung_g80hs/)

For a controlled follow-up, keep the Mac, dock and DisplayPort cable in place and use a fixed 120 Hz in both profiles, if macOS offers it. Use the joystick and record the time until the picture returns, every modeset in the Mac log, and the monitor’s post-switch timing. This can show whether avoiding a temporary refresh-rate change improves recovery on this connection.

## Reproducing the static analysis

The relevant package is **Samsung Display Manager for Windows 1.4.0**, bundled with B2B Agent 1.0.10 on the G80HS support page. Extract the MSI and its embedded cabinet for offline inspection. The MSI `File` table maps cabinet members to filenames. `SDM.dll` exports `GameModel::GetDualMode` and `GameModel::SetDualMode`, and `SamsungDisplayManager.exe` imports both. The actual DDC implementation is visible in `DisplayToolkit.dll`. [Samsung download listing](https://www.samsung.com/sg/support/model/LS32HG806ESXXS/)

| `DisplayToolkit.dll` RVA | Evidence |
| --- | --- |
| `0xAA90` (read at `0xAB32`) | Reads VCP `0xFC`; dispatches on feature-support bits including `0x02`. |
| `0xABB0` (read at `0xAC4F`) | Reads VCP `0xF0`; shifts the low byte right two positions and masks with `0x03`. |
| `0xACA0` (mapping at `0xAD25`–`0xAD50`) | Maps the three selectors to `0x0200`, `0x0201`, and `0x0202`, then passes register `0xF0` and the command word to the write wrapper. |
| `0x1C080` (import call at `0x1C0B2`) | Calls `dxva2.dll!SetVCPFeature` for the physical monitor handle. |

The RVAs apply to the x64 binary with SHA-256 `9190396e41c4c498b9e59154dab8dfa2748bec8085fa1733c69997bd5a51ad73`. The MSI SHA-256 is `cb2270a80dfaf933d661d230fce9bc4704a17d7f3483114b88bce18353597b3d`. With this package the DLL image base is `0x180000000`, so the setter can be inspected with the following command.

```sh
llvm-objdump -d --x86-asm-syntax=intel \
  --start-address=0x18000ACA0 --stop-address=0x18000AD81 DisplayToolkit.dll
```

The Mac app is an independent implementation of the observed protocol. Its sources and build have no Samsung software dependency. See the [Windows port guide](windows.md) for equivalent public Windows APIs.
