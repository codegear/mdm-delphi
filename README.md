# MDM Delphi — Multi-Connection Download Manager (Rust → Delphi Port)
Port the download engine core of Mister Download Manager (Rust, GPL-3.0) to Delphi 10.3 Rio / VCL / Win32, with a usable desktop interface.

Verified on this machine: dcc32 33.0 (Delphi 10.3) compiles successfully; 136 unit tests + 4 real HTTP end-to-end tests all pass (multi-connection, single-connection fallback, pause/resume, file-change detection, including SHA-256 verification).

1. Quick Start
powershell
# Build + run unit tests
powershell -ExecutionPolicy Bypass -File build.ps1

# Build + unit tests + end-to-end tests (requires Node.js)
powershell -ExecutionPolicy Bypass -File build.ps1 -E2E

# Run tests only
powershell -ExecutionPolicy Bypass -File build.ps1 -Tests
Artifacts:

File	Description
bin\MDM.exe	Main program (VCL)
bin\Tests.exe	Unit tests (with --ui, also tests UI construction)
bin\EngineTest.exe	Engine end-to-end tests (works with tools\range-server.js)
You can also open MDM.dproj directly in RAD Studio (Release/Win32). src and ui are already in the search path; the main form ui\MDM.Main.dfm contains only basic properties—all controls are created in code.

2. Correspondence with the Original Rust Project
Rust (crates/engine/src/)	Delphi Unit	Description
planner.rs	src\MDM.Planner.pas	Dynamic segment planner, ported line by line (assign/claim/commit/release/absorb_next, 4 KB alignment, preemption grace)
download.rs (main)	src\MDM.Download.pas	Probing, concurrent connections, offset-based disk writes, progress, retries, completion finalization
download.rs (Options etc.)	src\MDM.Types.pas	Options, states, snapshots, error types
state.rs	src\MDM.State.pas	<file>.mdm.json resume state, format identical to the Rust version (version 1)
naming.rs	src\MDM.Naming.pas	Content-Disposition, RFC 5987, illegal characters, duplicate-name numbering
net.rs / reqwest	src\MDM.Http.pas	HTTP(S) via WinHTTP: Range, If-Range, redirects, system proxy, TLS
—	src\MDM.Url.pas	Lightweight URL parsing
—	src\MDM.Format.pas	Size/speed/ETA/status text formatting
crates/app (list, settings)	src\MDM.Settings.pas + ui\*	Download list and settings persistence, main window, dialogs
The 
.mdm.json
 files written by the Rust 
state.rs
 and by this port can read each other, making cross-checking easy.

3. How the Engine Works
text
Probe: GET + Range: bytes=0-0
  ├─ 206 → Range supported, Content-Range gives total size
  └─ 200 → Range not supported (use Content-Length; if absent, single-connection streaming write)

Segmentation: Planner maintains a segment table covering [0, size)
  ├─ New connection: take an idle segment; if none, split the largest segment in half
  ├─ Connection on an adjacent segment hasn't received bytes yet → take over directly (IDM's approach)
  └─ Connection Claims before writing to disk, Commits after writing (split point calculated from claimed position, never cuts into bytes being written)

Connections: one thread + one WinHTTP session per connection
  ├─ Range: bytes=from-to, with If-Range (strong ETag, or Last-Modified)
  ├─ Write while receiving: WriteFile to the corresponding offset of .mdm.part (no final merge)
  ├─ Resume overlap verification: resend the 64 bytes before the breakpoint, compare with disk; mismatch means the file has changed
  └─ Failures retried with exponential backoff; progress resets the retry budget

State: FlushFileBuffers every 2 seconds → atomic write of <file>.mdm.json
Completion: verify size → delete state file → rename .mdm.part to final file
Thread model: 1 supervisor thread + N connection threads. Only Snapshot (locked copy) is exposed externally; the UI thread polls with a 300 ms timer—no cross-thread callbacks, no UI handle leak risk.

Why WinHTTP
Built into the system, uses SChannel, no need to distribute OpenSSL DLLs;

Native support for Range/resume, HTTP/1.1 keep-alive, system proxy (IE settings), TLS 1.2/1.3;

Synchronous API naturally matches the "one request per connection" model.

State and Pause
When pausing, the order is "first FlushFileBuffers → then write state → finally close file", ensuring the state file never records bytes not yet flushed to disk. On resume, read state first, then probe the server (with If-Range): a 200 response means the file has changed, and it reports "The file on the server has changed; cannot resume."

4. Interface
Toolbar: New Download, Start, Pause, Delete, Open Folder, Options

List with 8 columns: File, Size, Downloaded, Progress, Speed, Remaining, Status, URL

The Progress column is a progress bar (blue when in progress, green when complete), drawn via TListView CustomDraw; do not enable TListView.OwnerDraw: under OwnerDraw, VCL's default drawing only renders the first column's Caption, leaving all other columns blank (Vcl.ComCtrls' TCustomListView.DrawItem is just two lines: FillRect + TextOut(Caption))

Bottom: progress bar for the selected task + status bar (task count, total speed, total progress)

Queue: concurrent download count is configurable (default 3); the rest queue

Double-click: complete → open file; failed → open "Details / Log" to see the reason; paused → resume

Status column: on failure, the reason is written directly (e.g., "Failed: server rejected request (HTTP 404)"); during connection, shows elapsed seconds ("Connecting… (12 s)")—stalls are visible at a glance

Details / Log (menu "Download → Details / Log…", or double-click a failed task): URL, final URL, per-connection status, last 200 engine log entries (probe results, retry reasons, save path), one-click copy

BitTorrent / magnet (new): .torrent files work directly; magnet is currently disabled (network/DHT unreliable, see below)

UI languages: Chinese / English / German, switchable in "Options" (default follows system); takes effect immediately without restart

List and settings stored in %APPDATA%\MDM-Delphi\ (downloads.json, settings.json)

On exit, in-progress tasks automatically save progress; next launch shows them as "Paused"—click "Start" to continue

5. What Is Not Done Compared to the Original
This is a runnable port starting point, not a complete replica. The Rust version also has:

FTP/FTPS, BitTorrent/magnet, video (yt-dlp/ffmpeg), galleries, debrid;

Browser extension + native messaging, single-instance IPC, remote control, MCP, CLI/headless mode;

Site-specific parsers (Google Drive, MediaFire…), Cloudflare challenge handling, browser-impersonating connections;

Speed limiting (token bucket), per-host learned connection limits, proactive reconnect of slow connections, proxy PAC, DNS over HTTPS;

Categories, scheduled tasks, themes, 86 languages, crash reporting, fully custom-drawn UI (egui).

If you're interested in continuing, the most natural order is: rate limiter → per-host connection limit → FTP → categories/queue rules.

6. Known Limitations
Pause/stop is "asynchronous": after clicking Pause, connection threads may take a few hundred milliseconds to actually exit (up to 10 seconds, during which TDownload.IsBusy is true). Clicking "Start" during this window is not lost—the engine remembers the request and automatically continues when cleanup finishes; the status bar shows "Ending previous connection round, will continue automatically shortly…".

Pause/stop waits for the current WinHttpReadData to return (default receive timeout 30 seconds). During normal transfer it's immediate; only when the server sends no bytes for a long time can pause wait up to one timeout. To make it faster, reduce TDownloadOptions.ReceiveTimeoutMs.

No single-instance, tray icon, URL drag-and-drop, or auto-start on boot.

Resume depends on server Range support; servers that don't support it fall back to a single connection and cannot resume (same as the Rust version).

The Progress column is plain text (ten blocks + percentage), no custom drawing; column widths may need a one-time manual adjustment under high DPI.

7. Code Map
What you want to change	Where to look
Segmentation strategy (how finely to split, when to preempt)	Assign / Claim / Commit in src\MDM.Planner.pas
Probing, retries, completion finalization	Prepare / WorkerRun / ReceiveSegment / FinishDownload in src\MDM.Download.pas
Request headers, timeouts, proxy, TLS	src\MDM.Http.pas
Filename rules	src\MDM.Naming.pas
Resume file format	src\MDM.State.pas
List/settings storage	src\MDM.Settings.pas
UI	ui\MDM.Main.pas (main form), ui\MDM.AddDialog.pas, ui\MDM.OptionsDialog.pas, ui\MDM.DetailsDialog.pas
UI text (Chinese/English/German)	src\MDM.Lang.pas: all text is in the S table, one line per language
Segment map	ui\MDM.SegmentBar.pas
Tests:

tests\Tests.dpr: planner (including a 3000-step random invariant check, ported from the Rust test cases), naming, resume state, URL, formatting; with --ui, additionally verifies the three forms can be constructed and the list can refresh.

tests\EngineTest.dpr + tools\range-server.js: local Range server (can simulate no Range support, rate limiting, If-Range mismatch), four scenarios + SHA-256 verification.

8. License
The original project Mister Download Manager is GPL-3.0. This port is a derivative work and is likewise released under GPL-3.0 (see LICENSE). Original project copyright belongs to Ahmed Nefzaoui and contributors.

BitTorrent / magnet Support Scope
Implemented natively in Delphi (src\MDM.Bencode.pas, MDM.Torrent.pas, MDM.Tracker.pas, MDM.BT.pas, MDM.Dht.pas), with no third-party BT libraries or external programs.

Current status: magnet is disabled.
The switch is in src\MDM.Types.pas: MDM_MAGNET_ENABLED = False.
The reason is that on this network, DHT (pure UDP) finds too few nodes, making practical usability unstable;
.torrent file downloads are unaffected (via tracker / direct peer, all TCP).
To restore magnet: change the constant to True and recompile; no other code changes needed;
add the -WithMagnet parameter to the end-to-end tests accordingly.

Supported

Capability	Description
.torrent	Single-file, multi-file; multi-file split back to individual files by offset
magnet:	xt=urn:btih: supports 40-hex and 32-character Base32
Metadata	magnet fetches the info dictionary from peers via the ut_metadata extension (BEP-9/10), then verifies SHA-1
DHT	KRPC (BEP-5): find_node / get_peers. Magnet without a tracker can still find peers; uses public bootstrap nodes by default
Resume	Completed pieces recorded in <info_hash>.mdm.bt.json (one character per piece bitmap); restart only fetches missing pieces
tracker	HTTP / HTTPS announce, compact and dictionary peers formats
Transfer	TCP peer connections, unencrypted, multiple peers in parallel; pipelined requests per peer, SHA-1 verification after each full piece before writing to disk
Verification	Each piece verified against the 20-byte SHA-1 in the torrent; bad pieces discarded and re-downloaded
Not supported (explicit boundaries to avoid false expectations)

PEX (peer exchange): DHT is sufficient; PEX not implemented;

UDP tracker (udp://), uTP, protocol encryption (MSE/PE);

Seeding (download only, no upload), rate limiting, endgame;

announce_peer: does not tell DHT "I have this torrent".

Resume

Pause, exit the program, or even reconnect after network loss—all work: completed pieces are recorded in <info_hash>.mdm.bt.json in the target directory; next start reads back the bitmap and only fetches missing pieces, still verifying each piece's SHA-1 at the end.

How to Add

In "New Download", one per line, can be mixed:

text
https://example.com/a.zip