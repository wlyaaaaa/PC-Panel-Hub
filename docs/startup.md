# Startup Task

## Local configuration

Copy `tools/turzx_side_screen/config.example.json` to the ignored
`config.json` in the same directory. Set the physical public-egress interface,
weather coordinates and serial port hint there. Without weather coordinates,
the weather adapter reports unavailable. Dry runs use `serial.port` (default
`COM7`). The installed watchdog, repair command and live diagnostic tools
follow the single present, healthy `USB\VID_0525&PID_A4A7` endpoint.
Use `-Port` at installation or on a direct launch to pin a specific COM number. For older tasks with an
obsolete fixed port, reinstall without `-Port` to enable automatic discovery.

Set only `screen.palette` in that local file to `"B"` for bright green
primary readings (`#00A650`, default), or `"A"` for dark readings. The
existing sampler picks up changes on the next refresh. The same 480×1920
layout, charts, rankings and history remain in place. No restart is needed.

The public checkout also needs the local vendor
`RJCP.SerialPortStream.dll` and either `TURZX.exe` or
`TURZX.weatherfix.metrics.exe` alongside the repository root.

Run `scripts/check-runtime.ps1` for dependency diagnostics. Manual launch is
`start-side-screen.cmd`; `scripts/repair-panel.ps1` checks the exact device,
reclaims the single serial writer and waits for a fresh host heartbeat.
For HS2 Code 43, `scripts/repair-hs2.ps1` checks the saved topology;
`-Apply` is the separate hardware recovery action and automatically elevates when required.

FPS is optional TimeAudit data. Supply `TIMEAUDIT_DSN`, or both
`TIMEAUDIT_DB_USER` and `TIMEAUDIT_DB_PASSWORD` in the local environment;
missing credentials leave that source unavailable. The panel reads this source
only and does not store the database password. Install TimeAudit's
`frame_minutes.sql` for `public.frame_rate` and `public.frame_window`. Run the collector
in the same Windows session as the game overlay for its live submission count and batch timestamp.

The recommended startup path is a Windows Scheduled Task:

- Task name: `TURZX SideScreen`
- Run level: `Highest`
- Trigger: user logon at normal task priority (5)
- Action: `wscript.exe` -> `tools\turzx_side_screen\StartSideScreenWatchdog-Hidden.vbs` -> `StartSideScreenWatchdog.ps1`
- Default serial selection follows the panel across COM number changes.
- Default installer mode: Hybrid command-204 updates at **1 Hz** with verified
  command-200 recovery baselines. After every stream start or watchdog restart,
  hard serial-session rebuilds run at frames **60, 120, and 180**; the long-term
  rebuild remains every 900 frames. `-HybridRefresh:$false` is the explicit
  **3-second compatibility fallback**, not an automatic stability downgrade.

This is not a `SYSTEM` account task. It runs as the current interactive user with `Highest` run level, which is usually safer for COM ports, user-profile Python installs, RTSS/Afterburner, and other desktop telemetry tools.

Task Scheduler launches a GUI-subsystem `wscript.exe` parent adapter. The adapter
starts PowerShell with window style 0 and waits for the long-running watchdog, so
the task remains running without creating a visible console at interactive logon.

The watchdog starts the render stack and coordinates both auxiliary displays across
Windows power transitions. HS2 uses a preserve-current-mode safety policy: every
new startup and resume epoch keeps the controller mode that firmware and Windows
successfully enumerated. A healthy Windows secondary controller (`17104897`) is
verified in place. An existing native controller (`17104896`) is kept lit for a configurable
30-second stabilization window and then receives exactly one promotion request to
Windows secondary-display mode. If neither controller is present, no mode request
is sent. This prevents repeated Windows/GPU display-topology rebuilds.

Before ordinary L-Connect activation, the watchdog proves that the previously bound
dedicated hub owns exactly one normal `A068` or `AD23` controller endpoint. A
missing endpoint or an exact `A108:EAEF` boot-ROM identity on hub port two enters
a read-only wait state: no mode command, service restart, hub reset, device
removal, or PnP scan runs. The cheap endpoint check continues at the normal retry
cadence, so a repaired or replaced module automatically resumes preserved-mode
L-Connect activation without restarting the watchdog.

For high-load resilience, the watchdog and stream run at `AboveNormal` priority and
the serial write worker runs at `Highest`, without using realtime process priority.
Full-frame writes default to a 10-second wait. Hybrid delta work before serial I/O
has a 900 ms default budget. Once a header or body write starts, it can finish within
the 2,000 ms driver timeout plus 250 ms for the result to return. A native endpoint
error or a write still blocked at its deadline goes through the existing exact-port
watchdog recovery. The launcher reuses a verified build on ordinary restarts when
the compiler, references, options, source content, and executable still match.

Command-204 payload generation uses a direct linear BGRA scan instead of the
vendor helper's obfuscated per-pixel dispatcher. The byte layout, including the
single-pixel and end-of-frame cases, remains compatible with the local vendor
helper; `TestDiffPayload.ps1` compares the effective payload bytes offline.
Send diagnostics include phase UTC boundaries, snapshot-read UTC, and the native
thread ID sampled by the send worker. CPU and wall-clock endpoints are sampled
sequentially, not atomically. Bounded-call diagnostics retain thread-start and
Join boundaries; a successful DIFF whose total send time exceeds 900 ms also
logs conversion time and the bounded-call time separately. Total send time
includes conversion. Heartbeat `fetch_ms` measures the last background poll.
Stack-stop diagnostics record the worker PID and elapsed time around policy
loading, process discovery and exit checks to locate a total stop timeout.
The stop path avoids runtime compilation and retains completion checks through the built-in .NET process API.

Hybrid startup primes with `0x2C`, sets brightness to zero and sends the first
command-200 frame before restoring the configured brightness and repeating that frame.
This prevents relighting stale panel memory even if the previous shutdown did not run.
Periodic single-frame resynchronization keeps the display lit.
Frames 60, 120, and 180 repeat a single complete command-200 baseline on a rebuilt
session to recover a panel that missed the restarted host session. After that warmup,
every 900-frame boundary (about 15 minutes) performs the same bounded recovery. The
normal clock remains 1 Hz; each hard recovery causes one roughly 2.5-second pause
instead of making every clock tick three seconds long.
The watchdog verifies that this recovery cadence remains enabled and is actually reached.
This is still a host-side recovery strategy rather than device acknowledgement.
The installed default remains Hybrid 1 Hz. The verified command-200-only path is an
explicit 3-second compatibility fallback and is never selected automatically.

| Windows state | LIAN LI HS2 curved OLED | TURZX case panel |
| --- | --- | --- |
| Active | Windows 副屏用联力 USB 显示驱动的 100% 亮度，原生模式用 L-Connect 的 100%。健康的 `17104897` 原位验证，`17104896` 稳定 30 秒后尝试提升。已绑定显示接口 Code 10 符合条件时先尝试一次回原生，复发或未恢复时留给 AI 判断。 | stream running at maximum brightness by default (`255/255`), including after wake and full resynchronization |
| Suspend | Windows manages secondary display output. In native mode, the watchdog turns off the clock and screen. | the owned stream releases COM and command `123` sets brightness to `0` |
| Shutdown/restart, including Windows Update restart | Windows manages secondary display output. In native mode, the shutdown script turns off the clock and screen. | System shutdown script primes the serial panel, sets brightness to `0`, overwrites the last image with a black command-200 frame and sets brightness to `0` again |
| Boot, when Windows takes control | managed at normal watchdog startup | System startup script sets brightness to `0` to hide the previous frame |

核对启动和唤醒亮度时，机箱屏看当次守护日志的 `activeBrightness=255`、写屏参数 `--baseline-brightness 255` 和首次全帧发送结果。登录和唤醒都由同一个守护启动写屏。水冷屏在 Windows 副屏模式下看当前 AD23 显示设备的「扩展显示设置 → 亮度（Backlight）」及该设备 `Device Parameters\lianli_display_driver` 下持久保存的 `BACKLIGHT_VALUE`，上限为 100。L-Connect 的 `GetScreenBrightness` 只返回配置值，副屏模式不接受 `SetScreenBrightness`，不要为调亮度切换显示模式。以上是设置和驱动层面的检查，不能代替整机重启、睡眠唤醒实测。

The ordinary-window preservation policies run independently of secondary-mode activation and overlay-process readiness once the display identities are unambiguous. Ordinary windows follow the active physical desktop, falling back to the virtual desktop when the physical display disconnects. The guard corrects stranded windows and saved restore positions without waiting for streaming to stop. Empty snapshots are safe no-ops. Native Bubbles, Emerald Veil backgrounds, physical blackout layers, instrument overlays, Wallpaper Engine and the shell are not ordinary windows and must not be moved or minimized by either VDD return or the HS2 guard. The policies preserve ordinary apps without changing display topology. The existing watchdog loads the shared policy at startup; a deployed policy revision uses one controlled restart through the existing startup entry, not an extra guard or periodic script reloader.

On resume, HS2 keeps whichever valid controller mode is already present. Only a
native controller enters the stabilization window before one Windows-secondary
promotion; an existing verified secondary controller remains secondary.
The bound display interface's Code 10 is the exception. With the dedicated USB peers
healthy and exactly one Windows-secondary controller reported by L-Connect, the watchdog
requests native mode once and waits up to three minutes for the Windows display and
overlay to recover. A failed or repeated Code 10 or a confirmed Boot ROM identity
submits factual evidence for AI review through the local owner-action receipt. It does
not create a cold-power-cycle reminder. A verified native controller or a verified
Windows display with a fresh overlay reports recovery for the same issue; a legacy
reminder still requires the Windows display and overlay to recover.
At login the serial panel starts alongside HS2 recovery once the power receiver and
window guard are ready. Hybrid mode keeps the previous image dark until the sender
has rendered the first frame and primes the panel at the configured brightness.
Full-frame compatibility mode still restores brightness before starting the stream.
The startup build cache checks source and executable contents and uses file paths,
sizes and modification times for the installed .NET compiler and libraries.

The HS2 policy never changes the physical primary display or the Sunshine MTT1337
virtual display mode, resolution, refresh rate, HDR, scaling, or capture target.

For the OLED Curved model, [LIAN LI requires](https://lian-li.com/product/hs2-oled-curved/)
the AIO USB lead to connect directly to a motherboard USB 2.0 9-pin header, or
to LIAN LI's supported EDGE HUB. The bundled 1-to-2
USB hub lead is for non-LCD devices and is not a supported OLED path. If the
motherboard USB supply is insufficient, use the supplied SATA auxiliary-power
lead shown in the [AIO manual](https://drive.google.com/file/d/100nRyDLIbXY8mkVBAG5gv92xSe4A7tpN/view?usp=sharing).
Power the PC off and unplug it before moving an
internal USB header; the magnetic OLED cap is the only hot-swappable part.

HS2 power-off uses the local L-Connect service on `127.0.0.1:11021`. It confirms
that the existing USB binding is healthy and that L-Connect reports a single
controller in the matching mode. The off path keeps that mode and skips devices
that are unavailable, ambiguous, or unhealthy. Only native mode supports the
offline clock and screen commands. In Windows secondary display mode L-Connect
rejects both commands. The script leaves the display to Windows and records
that physical power-off cannot be verified.

After an unclean restart, the watchdog keeps `desired active`, `native active`,
and `secondary verified` as separate states. Native Active uses L-Connect read-back
only and never requires an AD23 device. The later secondary phase requires both
the L-Connect mode read-back and two consecutive healthy AD23 Windows-display
samples with the same saved hub/display/LED binding. If that promotion fails, the
watchdog keeps the requested secondary mode, stops any stale overlay, and
waits for Windows to restore the display topology. It does
not retry the Secondary transition on a timer, restart a USB hub, remove a device,
or run a PnP scan. The sole service-level exception is one L-Connect restart after
the 120-second startup grace when the previously bound 8091 hub has a physically
healthy native A068 endpoint or AD23 endpoint but the controller API is empty;
that recovery waits for the controller read-back and never clears the one-attempt
Secondary marker. A new normal startup or resume creates a new epoch and gets one
fresh promotion attempt. Once both
layers are verified, any overlay process that survived the display outage is
recycled once so it binds to the newly enumerated display geometry before
notifications resume.

Correcting an unsupported inline-hub installation changes the Windows instance
id of the same 8091 hub. When the old bound hub disappears, the watchdog may
provisionally follow exactly one complete replacement topology only: one healthy
8091 hub, one controller endpoint on internal port two, and one healthy 8051 LED
endpoint on internal port three. Multiple or partial candidates fail closed. A
new binding is not persisted until secondary mode returns with the AD23 composite
and MI_00 display interface healthy on two consecutive samples.

The existing watchdog owns suspend and resume. Its hidden window handles Windows
[`PBT_APMSUSPEND`](https://learn.microsoft.com/en-us/windows/win32/power/pbt-apmsuspend)
and runs both prepared panel actions in parallel within a 1.65-second budget.
The TURZX action stops only the owned stack and stream, then validates the
endpoint and opens COM exclusively to write brightness `0`. The latest result
is recorded in `tools/turzx_side_screen/out/side-screen-sleep.latest.log`. After
the resume notifications are merged, the same watchdog restores the displays
and normal 1 Hz streaming. Installation disables the legacy Resume task.

Local Computer Group Policy runs the startup and shutdown commands as Local
System, independent of the signed-in watchdog. The shutdown action uses
`--brightness 0 --blank` on one exclusive connection. Brightness alone leaves
the old image in panel memory. Boot and suspend skip the full black frame.
The boot action probes the serial endpoint without holding the watchdog mutex.
Immediately before writing, it claims the mutex only if new and checks for a
running stream. A watchdog that started during discovery keeps control. During
a Local System write the logon watchdog retries access for up to 12 seconds
without going through the launcher's 30-second crash delay.
A hard freeze can prevent Windows from running the shutdown action. The next
boot can hide the stale frame once Windows and the serial driver start.

Metrics startup is health-based rather than process-name-based. If an old Python
process is still visible while its HTTP endpoint is already dead, the launcher
waits for the configured `metrics.listenPort` to release and starts a replacement. The watchdog allows
150 seconds by default for the first stream heartbeat. Recent startup progress
can extend that wait up to 300 seconds.

Repeated child exits or heartbeat stalls now open a bounded 30-second circuit:
the watchdog proves that the previous `TURZX.SideScreen.Stream` process released
COM, cools down, and then starts one new stack instead of exiting successfully
and leaving the panel frozen. The scheduled task retains a long restart budget
for an actual worker fault. Sleep and shutdown still execute the HS2 power policy
if opening the TURZX port or writing brightness fails. Normal startup will not
create a second COM writer until the old
one is gone. A failed restart attempt is returned to the long-lived watchdog as a
contained receipt; it cannot unwind the owner loop and strand the task in Ready.

The existing hidden task launcher also waits for the watchdog itself. If the
watchdog exits with a nonzero code (including a native process crash), that same
launcher waits 30 seconds and starts its replacement. Normal exit stops the
launcher, and ending the task stops recovery. This does not create another task
or another concurrent watchdog. Do not rely on `RestartOnFailure` alone: a local
no-hardware test observed nonzero action results being recorded as completed
without the configured task restart. The launcher's replacement still goes
through the watchdog's existing old-stream stop and exclusive-port checks.

If Windows Application events identify `RTSSHooks64.dll` as the watchdog crash
module, exclude `powershell.exe` from RTSS hooking using its per-application
profile (`[Hooking]`, `EnableHooking=0`). Preserve game and wallpaper profiles.
After RTSS has reloaded the profile, restart the existing task through
`scripts\start.ps1` and verify its recovery behavior. Read the per-application
detection setting back through RTSS; DLL residency alone does not prove whether
application hooking is enabled. A profile change does not remove a DLL already
injected into an existing process. Machine-specific RTSS profile installation
and recovery belong to PCConfig.

For a frozen panel or an unexpectedly stopped task, run the bounded repair entry:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\scripts\repair-panel.ps1
```

It verifies the unique healthy panel, requests a restart from the running
watchdog when available, and waits for one writer and a fresh 1 Hz Hybrid
heartbeat on that port. Passing `-Port` requires that exact port.

If a stopped collector still owns its TCP listener, check whether the original
loopback endpoint accepts an exclusive bind. Never force reuse. If it stays
occupied, verify a free, unreserved local port and update `metrics.listenPort`
and `metrics.url` together in the machine's `config.json`. Keep the loopback
host, update dependent readers and use the repair entry above so the writer
loads the same endpoint. Check for an advancing `/health` sequence, fresh
readings and `snapshot_status: fresh` on the new writer. Keep the working
configuration across restarts and verify the port again on a replacement PC.

During a disconnect, the watchdog keeps its existing display and metrics
checks running without repeatedly restarting the panel stack. On return it
rechecks the current COM assignment, discards the previous session's fault
and retry delay, and restores brightness and the full dashboard before delta
updates. A quick reconnect on the same COM number can also be recognized
from the device arrival time after a serial fault. Suspend, boot and shutdown
resolve the device again before writing. The machine policy's legacy `-Port`
argument is a hint unless the installer also supplied `-PinPort`.

After repeated writer failures the normal watchdog poll (one second in
the hybrid launcher, two by script default) continues during the 30-second
cooldown. A cleared pause marker,
a repair request or a newly verified arrival allows an early retry. An
unchanged endpoint still observes the deadline. A missing or ambiguous
endpoint stays in the existing wait path. The serial restart rate limit and
stop checks still apply. A collector worker blocked by maintenance or
skipped during a pause gets another health check on the next eligible
poll. Actual collector operations retain their normal cooldown.

If Windows reports a driver error after moving USB sockets, compare the
driver with the working instance of the panel. A conflicting driver can
claim the same USB identity without exposing a usable serial port. Fix the
driver binding before attempting a manual repair. The watchdog never writes
to another serial device or resets a hub to work around a missing endpoint.

Install:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\install-startup-admin.ps1
```

The installer checks the runtime, registers the logon task, and installs the
two machine scripts under
`%SystemRoot%\System32\GroupPolicy\Machine\Scripts\TURZX.PanelPower`. Re-run
the installer after changing the pinned port or upgrading the power
scripts. The directory contains `Boot.log` and `Shutdown.log` for the latest
invocations. In Shutdown.log, `blank=200 finalBrightness=0` confirms that the
host completed both the black frame and the final brightness write. Check the
physical panels during a Windows sleep/wake cycle and a restart to verify the
hardware and the actual Windows triggers.

Uninstall:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\uninstall-startup-admin.ps1
```

Uninstall removes the two TURZX Group Policy entries and the logon and legacy
resume tasks. Other local policy scripts are preserved.

Check current state:

```powershell
Get-ScheduledTask | Where-Object { $_.TaskName -in @('TURZX SideScreen','TURZX WeatherFix','TURZX_88inch_AdminStart') } |
  Select-Object TaskName,State,@{Name='RunLevel';Expression={$_.Principal.RunLevel}}
```

The installer no longer creates Desktop (`TURZX SideScreen Start`) or Start Menu (`TURZX SideScreen`) shortcuts by default (retired on 2026-12-29; pass `-CreateShortcuts` or run `scripts\create-desktop-shortcut.ps1` only if you explicitly want manual shortcuts).

The installer disables these old stock startup tasks if present:

- `TURZX WeatherFix`
- `TURZX_88inch_AdminStart`

It does not delete them, so rollback is still possible.

Create shortcuts again manually:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\create-desktop-shortcut.ps1
```

## Native serial failure evidence

Each differential session keeps four original exceptions from its exact serial I/O thread in memory. On a subsequent `Device Error`, the main thread saves their types, HRESULTs, original stacks and native call sites in `serial-native-failure.json` under the preview directory. A still-alive thread is retained with its actual state: the library can mark its I/O loop stopped before the thread returns. These are related observations, not a proven root cause; normal close errors and computation stalls are outside this recording.

An optional local `out/serial-evidence-owner.json` binds `item_id`, `repo_root` and `owner_entry` to an existing owner item. After a failed stream exits, `PublishSerialFailureEvidence.ps1` archives and formally reviews only new exception/code/call-site combinations, preserving the item's other verification fields. PID, session and time changes alone do not publish again. The binding, recordings and logs remain local. Removing the binding stops owner-item publication; reverting the source change and allowing the next natural start removes recording. No additional task or polling process is installed.
