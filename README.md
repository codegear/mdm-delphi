# MDM Delphi —— 多连接下载管理器（Rust → Delphi 移植）

把 [Mister Download Manager](https://github.com/anefzaoui/misterdownloadmanager)（Rust，GPL-3.0）
的**下载引擎核心**移植到 **Delphi 10.3 Rio / VCL / Win32**，配一个可用的桌面界面。

已在本机验证：`dcc32` 33.0（Delphi 10.3）编译通过，136 项单元测试 + 4 项真实 HTTP
端到端测试全部通过（多连接、单连接回退、暂停续传、文件变更检测，含 SHA-256 校验）。

---

## 1. 快速开始

```powershell
# 编译 + 运行单元测试
powershell -ExecutionPolicy Bypass -File build.ps1

# 编译 + 单元测试 + 端到端测试（需要 Node.js）
powershell -ExecutionPolicy Bypass -File build.ps1 -E2E

# 只跑测试
powershell -ExecutionPolicy Bypass -File build.ps1 -Tests
```

产物：

| 文件 | 说明 |
|---|---|
| `bin\MDM.exe` | 主程序（VCL） |
| `bin\Tests.exe` | 单元测试（`--ui` 时连界面构造一起测） |
| `bin\EngineTest.exe` | 引擎端到端测试（配合 `tools\range-server.js`） |

也可以直接用 RAD Studio 打开 `MDM.dproj`（Release/Win32）。工程里 `src` 和 `ui`
已在搜索路径中；主窗体 `ui\MDM.Main.dfm` 只放基本属性，控件全部由代码创建。

---

## 2. 与 Rust 原项目的对应关系

| Rust（`crates/engine/src/`） | Delphi 单元 | 说明 |
|---|---|---|
| `planner.rs` | `src\MDM.Planner.pas` | 动态分段规划器，逐条移植（assign/claim/commit/release/absorb_next、4 KB 对齐、抢占宽限） |
| `download.rs`（主干） | `src\MDM.Download.pas` | 探测、并发连接、按偏移写盘、进度、重试、完成收尾 |
| `download.rs`（Options 等） | `src\MDM.Types.pas` | 选项、状态、快照、错误类型 |
| `state.rs` | `src\MDM.State.pas` | `<文件>.mdm.json` 续传状态，**格式与 Rust 版一致**（version 1） |
| `naming.rs` | `src\MDM.Naming.pas` | `Content-Disposition`、RFC 5987、非法字符、重名编号 |
| `net.rs` / reqwest | `src\MDM.Http.pas` | 用 WinHTTP 实现 HTTP(S)：Range、If-Range、重定向、系统代理、TLS |
| — | `src\MDM.Url.pas` | 轻量 URL 解析 |
| — | `src\MDM.Format.pas` | 大小/速度/剩余时间/状态文字 |
| `crates/app`（列表、设置） | `src\MDM.Settings.pas` + `ui\*` | 下载列表与设置的持久化、主窗口、对话框 |

Rust 版 `state.rs` 写出的 `.mdm.json` 和本移植写出的可以互相读取，方便两边对照排查。

---

## 3. 引擎是怎么工作的

```
探测：GET + Range: bytes=0-0
  ├─ 206 → 支持分段，Content-Range 给出总大小
  └─ 200 → 不支持分段（按 Content-Length；没有就单连接流式写入）

分段：Planner 维护一张铺满 [0, size) 的分段表
  ├─ 新连接：拿一个空闲分段；没有就把最大的分段对半切开
  ├─ 相邻分段上的连接还没收到字节 → 直接接管（IDM 的做法）
  └─ 连接写盘前先 Claim，写完 Commit（切分点从认领位置算，不会切到正在写的字节）

连接：每条连接一个线程 + 一个 WinHTTP 会话
  ├─ Range: bytes=from-to，带 If-Range（强 ETag，或 Last-Modified）
  ├─ 边收边写：WriteFile 到 .mdm.part 的对应偏移（没有最后的合并）
  ├─ 续传重叠校验：重发断点前 64 字节，与磁盘比对，不同即判定文件已变
  └─ 失败按指数退避重试；有进展就重置重试预算

状态：每 2 秒 FlushFileBuffers → 原子写 <文件>.mdm.json
完成：校验大小 → 删状态文件 → .mdm.part 重命名为最终文件
```

线程模型：**1 个监督线程 + N 个连接线程**。对外只暴露 `Snapshot`（加锁拷贝），
界面线程用 300 ms 定时器轮询，不需要跨线程回调，也没有 UI 句柄泄漏风险。

### 为什么用 WinHTTP

- 系统自带、走 SChannel，**不需要随程序分发 OpenSSL DLL**；
- 原生支持 Range/断点、HTTP/1.1 长连接、系统代理（IE 设置）、TLS 1.2/1.3；
- 同步 API 与「一条连接一个请求」的模型天然对应。

### 状态与暂停

暂停时按「先 `FlushFileBuffers` → 再写状态 → 最后关文件」的顺序收尾，保证状态文件
不会记录还没落盘的字节。恢复时先读状态、再探测服务器（带 `If-Range`）：服务器回 200
说明文件已变，直接报「服务器上的文件已改变，无法续传」。

---

## 4. 界面

- 工具栏：新建下载、开始、暂停、删除、打开文件夹、选项
- 列表 8 列：文件、大小、已下载、进度、速度、剩余、状态、地址
  - **进度列是进度条**（进行中蓝色、完成绿色），用 TListView 的 CustomDraw 画；
    **不能开 TListView.OwnerDraw**：VCL 在 OwnerDraw 下的默认绘制只画第一列 Caption，
    其余列全是空白（Vcl.ComCtrls 的 TCustomListView.DrawItem 就两行：FillRect + TextOut(Caption)）
- 底部：选中任务的进度条 + 状态栏（任务数、总速度、总进度）
- 队列：同时下载任务数可设（默认 3），其余排队
- 双击：完成→打开文件；失败→打开「详情 / 日志」看原因；暂停→继续
- 状态列：失败时直接写出原因（如「失败：服务器拒绝请求（HTTP 404）」）；
  连接阶段显示已等待秒数（「正在连接…(12 秒)」），卡住一眼可见
- **详情 / 日志**（菜单「下载 → 详情 / 日志…」，或双击失败的任务）：地址、最终地址、
  每条连接的状态、引擎最近 200 条日志（探测结果、重试原因、保存路径），可一键复制
- **BitTorrent / magnet**（新增）：`.torrent` 可直接用；**magnet 目前关闭**（网络/DHT 不可靠，见下）
- **界面语言：中文 / English / Deutsch**，在「选项」里切换（默认跟随系统），切换后立即生效、无需重启
- 列表和设置存在 `%APPDATA%\MDM-Delphi\`（`downloads.json`、`settings.json`）
- 退出时正在下载的任务会自动保存进度，下次启动显示为「已暂停」，点「开始」继续

---

## 5. 与原版相比**没有**做的部分

这是一个可运行的移植起点，不是完整复刻。Rust 版还有：

- FTP/FTPS、BitTorrent/magnet、视频（yt-dlp/ffmpeg）、图库、去网盘（debrid）；
- 浏览器扩展 + native messaging、单实例 IPC、远程控制、MCP、CLI/无界面模式；
- 站点专用解析（Google Drive、MediaFire…）、Cloudflare 挑战处理、浏览器伪装连接；
- 速度限制（令牌桶）、每主机学习连接上限、慢连接主动重连、代理 PAC、DNS over HTTPS；
- 分类、计划任务、主题、86 种语言、崩溃报告、自绘整套 UI（egui）。

有兴趣继续补的话，最自然的顺序是：**限速器 → 每主机连接上限 → FTP → 分类/队列规则**。

---

## 6. 已知限制

- 暂停/停止是「异步」的：点暂停后连接线程可能还要几百毫秒才真正退出（最多 10 秒，
  期间 `TDownload.IsBusy` 为真）。这期间点「开始」不会丢——引擎会记住这次请求，
  等收尾结束自动继续，状态栏会提示「正在结束上一轮连接，稍后自动继续…」。
- 暂停/停止要等当前 `WinHttpReadData` 返回（默认接收超时 30 秒）。正常传输时是即时的；
  只有服务器长时间一个字节都不发时，暂停最多等一个超时。想更快可以调小
  `TDownloadOptions.ReceiveTimeoutMs`。
- 没有做单实例、托盘图标、拖放 URL、开机自启。
- 断点续传依赖服务器支持 Range；不支持的服务器会退回单连接，且不能续传（与 Rust 版一致）。
- 进度列是纯文本（十个方块 + 百分比），不做自绘；高 DPI 下列宽可能需要手动调一次。

---

## 7. 代码地图

| 想改什么 | 看这里 |
|---|---|
| 分段策略（拆多细、何时抢占） | `src\MDM.Planner.pas` 的 `Assign` / `Claim` / `Commit` |
| 探测、重试、完成收尾 | `src\MDM.Download.pas` 的 `Prepare` / `WorkerRun` / `ReceiveSegment` / `FinishDownload` |
| 请求头、超时、代理、TLS | `src\MDM.Http.pas` |
| 文件名规则 | `src\MDM.Naming.pas` |
| 续传文件格式 | `src\MDM.State.pas` |
| 列表/设置存储 | `src\MDM.Settings.pas` |
| 界面 | `ui\MDM.Main.pas`（主窗体）、`ui\MDM.AddDialog.pas`、`ui\MDM.OptionsDialog.pas`、`ui\MDM.DetailsDialog.pas` |
| 界面文案（中文/英/德） | `src\MDM.Lang.pas`：所有文字都在 `S` 表里，一行三门语言 |
| 分块图 | `ui\MDM.SegmentBar.pas` |

测试：

- `tests\Tests.dpr`：规划器（含 3000 步随机不变量检查，照搬 Rust 版用例）、命名、
  续传状态、URL、格式化，`--ui` 时再验证三个窗体能构造、列表能刷新。
- `tests\EngineTest.dpr` + `tools\range-server.js`：本地 Range 服务器（可模拟不支持分段、
  限速、If-Range 不匹配），四种场景 + SHA-256 校验。

---

## 8. 许可

原项目 Mister Download Manager 是 **GPL-3.0**。本移植属于其衍生作品，同样以
**GPL-3.0** 发布（见 `LICENSE`）。原项目版权归 Ahmed Nefzaoui 及贡献者所有。

---

## BitTorrent / magnet 支持范围

用 Delphi 原生实现（`src\MDM.Bencode.pas`、`MDM.Torrent.pas`、`MDM.Tracker.pas`、`MDM.BT.pas`、`MDM.Dht.pas`），
不依赖任何第三方 BT 库或外部程序。

> **当前状态：magnet 已关闭。**
> 开关在 `src\MDM.Types.pas`：`MDM_MAGNET_ENABLED = False`。
> 原因是这条网络里 DHT（纯 UDP）能找到的节点太少，实际可用性不稳定；
> `.torrent` 文件下载**不受影响**（走 tracker / 直连 peer，全部是 TCP）。
> 想恢复 magnet：把常量改成 `True` 重新编译即可，其它代码不用动；
> 端到端测试相应加 `-WithMagnet` 参数。

**支持**

| 能力 | 说明 |
|---|---|
| `.torrent` | 单文件、多文件；多文件按偏移拆回各文件 |
| `magnet:` | `xt=urn:btih:` 支持 40 位十六进制和 32 位 Base32 |
| 元数据 | magnet 通过 `ut_metadata` 扩展（BEP-9/10）从 peer 拉取 info 字典，拿到后校验 SHA-1 |
| DHT | KRPC（BEP-5）：find_node / get_peers。**没带 tracker 的 magnet 也能找到 peer**；默认用公共 bootstrap 节点 |
| 断点续传 | 完成块记在 <info_hash>.mdm.bt.json（每块一个字符的位图），重新开始只补剩下的块 |
| tracker | HTTP / HTTPS 的 `announce`，compact 与字典两种 peers 格式 |
| 传输 | TCP 对等连接、不加密、多 peer 并行；每个 peer 流水线请求，收齐整块后 SHA-1 校验再落盘 |
| 校验 | 每块按种子里 20 字节的 SHA-1 校验，坏块丢弃重下 |

**不支持**（明确边界，避免误期待）

- PEX（节点交换）：DHT 已经够用，PEX 没做；
- UDP tracker（`udp://`）、uTP、协议加密（MSE/PE）；
- 做种（只下载不上传）、限速、endgame；
- announce_peer：不会告诉 DHT「我有这个种子」。

**断点续传**

暂停、退出程序、甚至断网重来都行：已完成的块记录在目标目录的 <info_hash>.mdm.bt.json 里，
下次开始会读回位图，只补剩下的块，最终仍按每块的 SHA-1 校验。

**添加方式**

「新建下载」里一行一个，可以混着写：

```
https://example.com/a.zip
magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=xx&tr=http%3A%2F%2Ftracker%2Fannounce
D:\downloads\some.torrent
```

BT 任务的「地址」列显示 magnet 或种子路径；「详情」里的分块图按「块」显示（每块一条连接的颜色），多文件种子会按偏移拆到各个文件。
