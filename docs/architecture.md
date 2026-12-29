# Architecture

PC Panel Hub is intentionally split into small local processes:

1. `turzx_weather_shim.py`
   - Provides short weather text for the dashboard.
   - Keeps weather API behavior isolated from screen rendering.
   - Loads coordinates and display metadata from `TURZX_WEATHER_CONFIG` or
     machine-injected environment variables; the source has no built-in location.

2. `metrics_agent.py`
   - Serves `GET /snapshot` on the loopback endpoint configured by `metrics.listenHost`
     and `metrics.listenPort`; `metrics.url` must agree with that endpoint.
   - Samples hardware, network, disk, weather, FPS, and foreground app in the
     background. Each source has one worker and no pending sample queue. The
     coordinator assembles a complete response once per second when sampling
     advances, and HTTP readers take the latest encoded generation from memory.
     The first response has the normal unavailable fields until a sample arrives.
   - Failed reads or results older than three seconds fall back to the existing
     unavailable fields for that source. Sources with their own freshness rules,
     such as GPU, weather and TimeAudit, continue to apply those rules. A stall of
     the whole sampler retains the last generation and marks it stale.
   - Reads throughput from the configured physical public-egress interface only.
     Tunnel and virtualization adapters are excluded instead of being added to the
     physical counters; a missing or ambiguous interface fails closed.
   - Reports CPU load from PDH `\Processor Information(_Total)\% Processor Utility`
     when available. If that counter is unavailable, it falls back to Win32
     `GetSystemTimes` busy time and then `psutil`.
   - Adds `trust` scoring to every snapshot.
   - FPS `waiting_frames` means no fresh matching foreground frame. On normal
     desktop without a foreground game, the idle cards replace the waiting text;
     when a foreground game is confirmed (`is_foreground_game`), waiting for new
     frames or encountering a frame-source error keeps the FPS slot and shows
     the waiting/error reason instead of switching to the AI idle card. The
     trust log and live summary keep reporting the missing foreground frame. GPU
     activity alone does not identify a game or prove the collector failed.
     Read errors, unavailable GPU telemetry and stale samples remain distinct.
     The FPS worker reuses one read connection. On a query failure it allows
     up to one second for the driver to finish cancellation and close, then
     reconnects on the next refresh. The latest row and optional 60-second
     peak history share one three-second query budget. The history read uses
     the first query's clock and latest timestamp as bounds. It runs only
     when the source can supply an active history. Publication rechecks focus
     and the live mapping independently. The database rate comes from TimeAudit's
     `public.frame_rate`. The card keeps the hardware row's foreground,
     background wallpaper or unknown attribution.
   - The large game number reads the existing `TimeAuditGameDisplayedFPS`
     mapping at publication. Its first 16 bytes hold PID, acquisition tick and
     full-precision FPS. The next 28 bytes hold the Unix endpoint, ten-second
     average, 1% low and write sequence. Use an unchanged even sequence.
     TimeAudit counts submitted frames (including generated frames) over the
     same measured interval it archives. A confirmed zero remains zero.
     A missing reading or focus change clears the game number. Both the
     mapping and database fallback require the foreground PID and a sample
     no more than one second old. Only use the fallback if the mapping cannot
     be opened. The collector computes the game average from total frames
     divided by total elapsed time for at least two consecutive whole batches
     ending in the last ten seconds. Repainting never adds another sample.
     Other averages use `public.frame_window`. Frame time is unavailable at zero FPS.
   - Publishes the live projection and writes data trust diagnostics to
     `out\data-trust.jsonl` on a separate worker that picks up the latest generation.

3. `top_processes_helper.py`
   - Takes one Windows performance counter sample every three seconds for
     process CPU time, working set and GPU engine activity. The initial sample
     establishes the baseline. Collection stays off the one-second display loop.
   - Aggregates processes by application name. CPU is the share of total CPU
     capacity. For GPU, activity on each physical engine is combined across
     those processes and the busiest engine determines the app's percentage.
   - Writes the top three applications by `(CPU% + GPU%) / 2` to
     `out\top-processes.json`. Memory is displayed separately and does not
     affect ranking. Missing counters are not treated as measured zeroes.
   - Before ranking, the same helper passes the complete process sample to
     the metrics agent's AI summary. It recognizes named desktop agents,
     local inference servers and speech workers. A Python process counts
     when it runs the speech module (`-m zh_asr`) or is a `multiprocessing.spawn`
     worker whose parent is a confirmed speech host. No arguments are published.
     When no valid usage sample is available, the card displays "待更新" /
     "暂无占用数据" instead of asserting idle.
     The summary uses total CPU share and, when available, the sum of
     dedicated GPU memory counters for matching PIDs. It never substitutes
     system RAM or the whole card's memory. The optional counter shares
     the existing query and the summary travels in the same expiring file.
     The busy label indicates local activity (at least 1% CPU or 3% on
     a GPU engine). It does not measure remote job progress.

4. `TURZX.SideScreen.Stream.exe`
   - Polls metrics in the background with a wall-clock deadline covering headers and
     the complete body. Rendering takes the latest snapshot immediately, showing cached
     values on a failed poll or an unavailable state before the first snapshot.
   - Renders 480x1920 bitmaps with `System.Drawing`.
   - Only non-game `idle` and `waiting_frames` use the middle strip for AI and
     latency; a confirmed foreground game waiting for frames keeps the FPS strip
     with a waiting/source status hint. The next active sample draws the
     original FPS strip immediately, including confirmed zeroes and applications
     without a game flag. No independent age check, polling, debounce or
     transition runs here.
     Connection, stale, disabled and error messages retain their own display.
     The green chart uses the last 60 seconds of published ping readings,
     with gaps for missed and stale samples. A failed reply leaves a dash.
     Reported loss takes precedence over the stability label, which needs
     zero loss and mean adjacent-reply jitter of at most 5 ms.
   - The double dials show load and temperature with 60-second histories.
     Each physical disk has its own activity history. Frame time shows the
     per-second peak of the matching recorded samples, with the highest
     observation over the same minute. Missing measurements leave gaps.
   - The status row prioritizes stale or unavailable data. After five
     continuous seconds it can highlight CPU/GPU temperature (90/85 °C),
     disk activity (95%), RAM or VRAM (90%), or CPU/GPU load (95%).
     Load reports duration and does not by itself indicate a fault.
   - Keeps verified command `200` as the conservative 3-second mode.
   - Provides an explicit hybrid candidate for the required 1Hz clock: vendor-shaped
     priming/brightness/two-frame command-200 startup baseline, followed by bounded
     command-204 deltas between recovery boundaries. Because command 204 has no device
     ACK, the default hybrid configuration rebuilds the serial session every 900 frames
     (about 15 minutes at normal 1Hz cadence), repeats priming/brightness, sends one
     complete command-200 recovery baseline, then restarts the command-204 sequence.
     This halves the periodic recovery pause while retaining a freshly opened session
     and a verified full redraw; failures still exit and let the watchdog rebuild the process.
   - Runs at `AboveNormal` process/thread priority while the serial sender thread uses
     `Highest`; neither the process nor the sender uses realtime scheduling.
   - Writes the diagnostic PNG on a low-priority, single-flight background worker after
     the frame send. Slow PNG encoding or file replacement can be dropped, but cannot
     block the live panel stream.
   - Publishes the latest heartbeat atomically and sends timing logs through a separate
     bounded queue. A blocked launcher log pipe does not stop heartbeats or frames.

5. `StartSideScreenStack.ps1`
   - Starts/stops the full stack.
   - Used by both manual launch and the Windows startup task.
   - Treats a real HTTP response as metrics health. A stale process-table entry
     cannot suppress replacement; startup waits for the configured metrics port to release.

6. `StartSideScreenWatchdog.ps1`
   - Resolves the single healthy TURZX endpoint on startup, resume and loss
     of stream health. A changed USB instance or COM assignment starts a new
     session with a full image. While the endpoint is missing or ambiguous,
     only the panel restart waits. See [startup and recovery](startup.md).
   - Checks collector progress independently of the renderer. The private
     loopback `/health` reports the collector PID, snapshot sequence, and
     monotonic age of the latest publication. The recovery worker verifies
     process ownership and checks again before replacing a missing or stalled collector.
     Read failures reported by the renderer are diagnostic only.

## Narrow telemetry interface

The metrics service also serves `GET /public-telemetry` as
`turzx.public-telemetry.v1`. Its narrow projection is published with the snapshot
from the existing network probe and DPC samplers. The response is limited to network probe
quality and Windows DPC time; it excludes probe targets, interface names,
foreground applications, processes, accounts and raw errors. The existing
`/snapshot` contract remains intact.

`latency_ms` is the latest probe round trip. `packet_loss_percent` covers at
most 15 recent attempts; attempt/success counts and window timestamps describe
the actual sample. `jitter_ms` averages adjacent successful round trips from
at most 15 successes and is null with fewer than two successes. A timeout or
missing tool is a failed probe, not proof of the underlying cause. Network data
keeps its 2-second asynchronous TTL and can report connecting, stale or
unavailable without rewriting the old observation time. DPC usage is the
Windows `% DPC Time` counter, not scheduling latency; unreadable values and
their timestamps are null.

## Data Freshness

- Main metrics sampling target: `1000ms`. Sources that are too expensive or inherently
  slower (notably top-process ranking and some TimeAudit data) keep their own `3s` cadence.
- Hybrid rendering is forced to `1000ms`; typical command-204 host writes are tens of
  milliseconds. The `900ms` threshold bounds work before a write starts. Each in-flight
  header or body write has `2250ms` to cover the configured `2000ms` driver timeout and
  return its result. This is the installed **1 Hz**
  default. The verified command-200-only path remains an explicit **3-second compatibility fallback**,
  leaving serial idle headroom after the measured ~2.3s send.
- After every process/watchdog start, frames **60, 120, and 180** rebuild the serial
  session and send one verified full baseline. These bounded warmup corrections target
  a physical panel that missed a new host session without degrading steady cadence;
  the long-term hard baseline remains every 900 frames.
- A full-frame send has a `10000ms` bound. The first timeout or send failure exits the
  worker so the watchdog can reopen the process and COM port instead of leaving a hung
  sender alive for minutes.
- Stream heartbeats include transport mode, per-frame transport, whether a send was attempted,
  its duration, the configured recovery interval, and the latest full-frame number. The
  watchdog checks that frame progress continues and that baselines arrive on schedule.
  Slow sends and periods are diagnostic while frame progress continues.
  Each writer also keeps the latest and maximum successful send duration
  separately for command 200 and command 204, before asynchronous heartbeat
  coalescing. The initial double baseline counts as one timed full send.
  A failed write retains its frame timing and does not replace either success.
- The header clock is rendered from local Beijing time in the C# renderer, not from the metrics snapshot cache.
- A successful host write is not a device ACK. Physical 1Hz/freeze acceptance remains a
  visual hardware check until the vendor exposes a trustworthy panel-status response; the
  900-frame redraw limits time between host attempts, not proven physical outage duration.
- Metrics fetches use a dedicated worker with a wall-clock deadline for the
  complete HTTP response, including a stalled body, and cap the buffered payload at 4 MiB.
  Cancellation is requested out of band while the stream continues to render.
- Top process ranking refresh: `3s`.
- Weather refresh: cached and much slower.
- LibreHardwareMonitor refresh is scheduled with the existing one-second cache.
  When a refresh is late, keep recording reuse in data trust, but show the CPU/GPU
  old-value warning only after three seconds without a successful sensor read.
  An independent CPU/GPU probe warning still shows. At the existing 20-second
  limit the sensor data is dropped and a sustained outage shows a collection warning.
- Data trust log write: throttled to avoid high-frequency disk writes.

## Public Repository Boundary

The public repo should include source code, docs, and scripts only.

Do not commit:

- Original TURZX vendor binaries.
- Local logs and generated previews.
- Device configs copied from a specific machine.
- Weather/API credentials.
- Weather locations or machine-local JSON configuration.
- Large binary assets from the original package.
