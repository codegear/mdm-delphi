unit MDM.Lang;
{ 界面语言：中文 / English / Deutsch。
  所有面向用户的文字都集中在这张表里，键是 TStrKey，运行时用 L(键) 取当前语言。

  加一门语言只要：在 TLang 里加一项、在 LANGUAGE_CODES/LANGUAGE_NAMES 里加一项、
  并在 S 表的每一行末尾加一列（编译器会检查列数是否齐全）。 }

interface

uses
  Winapi.Windows, System.SysUtils, System.Classes;

type
  TLang = (lgZh, lgEn, lgDe);

  TStrKey = (
    // 通用
    sOk, sCancel, sClose, sCopy, sBrowse, sUnknown,
    // 主窗口
    sAppTitle, sReady, sTbNew, sTbStart, sTbPause, sTbRemove, sTbDetails,
    sTbOpenFolder, sTbOptions,
    // 菜单
    sMenuFile, sMenuNew, sMenuExit, sMenuDownload, sMenuStart, sMenuPause,
    sMenuRemove, sMenuOpenFile, sMenuOpenFolder, sMenuCopyUrl, sMenuDetails, sMenuOptions,
    sMenuHelp, sMenuAbout,
    // 列
    sColFile, sColSize, sColDownloaded, sColProgress, sColSpeed, sColEta,
    sColStatus, sColUrl,
    // 状态
    sStQueued, sStProbing, sStDownloading, sStPaused, sStStopped, sStCompleted,
    sStFailed, sStFailedReason, sStConnectingSecs,
    // 连接阶段
    sCpIdle, sCpConnecting, sCpReceiving, sCpRetrying, sCpDone, sCpFailed,
    // 状态栏与提示
    sTaskCount, sTotalSpeed, sTotalProgress, sMsgDone, sMsgFailed,
    sMsgSelectFirst, sMsgAlreadyDone, sMsgNotDownloading, sMsgDeferStart,
    sMsgNoDir, sMsgFileNotReady, sMsgDirMissing, sMsgDelete, sMsgActiveExit,
    sMsgNoLog, sMsgCopied, sAboutText,
    // 新建下载
    sAddTitle, sAddUrls, sAddSaveTo, sAddFileName, sAddFileNameHint, sAddConns,
    sAddStartNow, sAddHint, sAddButton, sAddNeedUrl, sAddBadUrls, sAddNeedDir,
    sPickDir,
    // 选项
    sOptTitle, sOptDir, sOptConns, sOptActive, sOptRetries, sOptAgent,
    sOptAutoStart, sOptOpenFolder, sOptConfirmDelete, sOptLanguage, sOptPickDir,
    sOptNeedDir, sLangAuto,
    // 详情
    sDetTitle, sDetSegCaption, sDetColBlock, sDetColRange, sDetColSize,
    sDetColWritten, sDetColPercent, sDetColConn, sDetLog, sDetInfo,
    sDetRangesYes, sDetRangesNo,
    // 时间
    sEtaSecs, sEtaMinSecs, sEtaHourMin, sEtaDayHour,
    // 引擎错误
    sErrAddressUnknown, sErrServerBusy, sErrServerRefused, sErrCannotParseRange,
    sErrFileChanged, sErrResumeFailed, sErrSizeChanged, sErrCreatePart,
    sErrSeekPart, sErrPreallocPart, sErrPartNotOpen, sErrSeekWrite, sErrWrite,
    sErrWriteZero, sErrSeekRead, sErrRead, sErrReadShort, sErrRenamePart,
    sErrSizeMismatch, sErrNoConnectionLeft, sErrBadAddress, sErrAskedWrongRange,
    sErrServerIgnoredRange, sErrReadFailed, sErrShortBody, sErrPaused,
    sErrBadSavedSegments, sErrSavedSizeMismatch,
    // 日志
    sLogProbe, sLogSaveTo, sLogWorkers, sLogWorkerDone, sLogAllDataIn,
    sLogStopRequest, sLogError, sLogRetry, sLogFinished, sLogJoinTimeout,
    sLogResumeFound, sLogWorkerTimedOut,
    // 补充
    sMsgRetrying, sMsgMagnetOff, sErrMagnetOff, sErrResumeBadRange, sErrSizeChangedShort, sErrFileChangedShort,
    sErrOverlapCheck, sErrWinHttp, sErrSaveState, sSegEmpty, sSegHeader,
    sSegRowConn, sSegRow
  );

const
  LANGUAGE_CODES: array[TLang] of string = ('zh', 'en', 'de');
  LANGUAGE_NAMES: array[TLang] of string = ('中文', 'English', 'Deutsch');

  { 键行 × 语言列。每行三类文字：中文、英文、德文。 }
  S: array[TStrKey] of array[TLang] of string = (
    { sOk }                       ('确定', 'OK', 'OK'),
    { sCancel }                   ('取消', 'Cancel', 'Abbrechen'),
    { sClose }                    ('关闭', 'Close', 'Schließen'),
    { sCopy }                     ('复制', 'Copy', 'Kopieren'),
    { sBrowse }                   ('浏览…', 'Browse…', 'Durchsuchen…'),
    { sUnknown }                  ('未知', 'Unknown', 'Unbekannt'),

    { sAppTitle }                 ('MDM 下载管理器', 'MDM Download Manager', 'MDM Download-Manager'),
    { sReady }                    ('就绪', 'Ready', 'Bereit'),
    { sTbNew }                    ('＋ 新建下载', '+ New download', '+ Neuer Download'),
    { sTbStart }                  ('开始', 'Start', 'Start'),
    { sTbPause }                  ('暂停', 'Pause', 'Pause'),
    { sTbRemove }                 ('删除', 'Remove', 'Entfernen'),
    { sTbDetails }                ('详情', 'Details', 'Details'),
    { sTbOpenFolder }             ('打开文件夹', 'Open folder', 'Ordner öffnen'),
    { sTbOptions }                ('选项', 'Options', 'Optionen'),

    { sMenuFile }                 ('文件(&F)', '&File', '&Datei'),
    { sMenuNew }                  ('新建下载…', 'New download…', 'Neuer Download…'),
    { sMenuExit }                 ('退出', 'Exit', 'Beenden'),
    { sMenuDownload }             ('下载(&D)', '&Download', '&Download'),
    { sMenuStart }                ('开始 / 继续', 'Start / resume', 'Start / Fortsetzen'),
    { sMenuPause }                ('暂停', 'Pause', 'Pause'),
    { sMenuRemove }               ('删除', 'Remove', 'Entfernen'),
    { sMenuOpenFile }             ('打开文件', 'Open file', 'Datei öffnen'),
    { sMenuOpenFolder }           ('打开所在文件夹', 'Open containing folder', 'Zielordner öffnen'),
    { sMenuCopyUrl }              ('复制下载链接地址', 'Copy download address', 'Download-Adresse kopieren'),
    { sMenuDetails }              ('详情 / 日志…', 'Details / log…', 'Details / Protokoll…'),
    { sMenuOptions }              ('选项…', 'Options…', 'Optionen…'),
    { sMenuHelp }                 ('帮助(&H)', '&Help', '&Hilfe'),
    { sMenuAbout }                ('关于', 'About', 'Über'),

    { sColFile }                  ('文件', 'File', 'Datei'),
    { sColSize }                  ('大小', 'Size', 'Größe'),
    { sColDownloaded }            ('已下载', 'Downloaded', 'Geladen'),
    { sColProgress }              ('进度', 'Progress', 'Fortschritt'),
    { sColSpeed }                 ('速度', 'Speed', 'Tempo'),
    { sColEta }                   ('剩余', 'Left', 'Übrig'),
    { sColStatus }                ('状态', 'Status', 'Status'),
    { sColUrl }                   ('地址', 'Address', 'Adresse'),

    { sStQueued }                 ('排队中', 'Queued', 'In Warteschlange'),
    { sStProbing }                ('正在连接…', 'Connecting…', 'Verbinden…'),
    { sStDownloading }            ('正在下载', 'Downloading', 'Wird geladen'),
    { sStPaused }                 ('已暂停', 'Paused', 'Angehalten'),
    { sStStopped }                ('已停止', 'Stopped', 'Gestoppt'),
    { sStCompleted }              ('已完成', 'Complete', 'Fertig'),
    { sStFailed }                 ('失败', 'Failed', 'Fehlgeschlagen'),
    { sStFailedReason }           ('失败：%s', 'Failed: %s', 'Fehlgeschlagen: %s'),
    { sStConnectingSecs }         ('正在连接…(%d 秒)', 'Connecting… (%d s)', 'Verbinden… (%d s)'),

    { sCpIdle }                   ('空闲', 'Idle', 'Leerlauf'),
    { sCpConnecting }             ('连接中', 'Connecting', 'Verbinden'),
    { sCpReceiving }              ('接收数据', 'Receiving', 'Empfangen'),
    { sCpRetrying }               ('重试中', 'Retrying', 'Neuer Versuch'),
    { sCpDone }                   ('完成', 'Done', 'Fertig'),
    { sCpFailed }                 ('失败', 'Failed', 'Fehlgeschlagen'),

    { sTaskCount }                ('共 %d 个任务，%d 个进行中', '%d task(s), %d active', '%d Aufgabe(n), %d aktiv'),
    { sTotalSpeed }               ('总速度 %s', 'Total speed %s', 'Gesamttempo %s'),
    { sTotalProgress }            ('总进度 %s', 'Total progress %s', 'Gesamtfortschritt %s'),
    { sMsgDone }                  ('下载完成：%s', 'Download complete: %s', 'Download fertig: %s'),
    { sMsgFailed }                ('下载失败：%s（%s）', 'Download failed: %s (%s)', 'Download fehlgeschlagen: %s (%s)'),
    { sMsgSelectFirst }           ('请先在列表里选中一个任务', 'Select a task in the list first', 'Bitte zuerst eine Aufgabe in der Liste wählen'),
    { sMsgAlreadyDone }           ('这个任务已经完成了', 'This task is already complete', 'Diese Aufgabe ist bereits fertig'),
    { sMsgNotDownloading }        ('这个任务当前没有在下载', 'This task is not downloading right now', 'Diese Aufgabe wird derzeit nicht geladen'),
    { sMsgDeferStart }            ('正在结束上一轮连接，稍后自动继续…', 'Finishing the previous connections, then it continues automatically…', 'Vorherige Verbindungen werden beendet, danach geht es automatisch weiter…'),
    { sMsgNoDir }                 ('无法创建下载目录：%s', 'Cannot create the download folder: %s', 'Download-Ordner kann nicht erstellt werden: %s'),
    { sMsgFileNotReady }          ('文件还没有下载完成，或已被移动。', 'The file is not complete yet, or it has been moved.', 'Die Datei ist noch nicht fertig oder wurde verschoben.'),
    { sMsgDirMissing }            ('目录不存在：%s', 'Folder not found: %s', 'Ordner nicht vorhanden: %s'),
    { sMsgDelete }                ('删除任务「%s」？'#13#10'未完成的临时文件也会删除，已完成的文件保留。',
                                   'Remove task "%s"?'#13#10'Its unfinished temporary file is deleted; completed files are kept.',
                                   'Aufgabe „%s“ entfernen?'#13#10'Die unfertige temporäre Datei wird gelöscht, fertige Dateien bleiben erhalten.'),
    { sMsgActiveExit }            ('还有 %d 个任务正在下载。'#13#10'退出后会保存进度，下次启动可以继续。确定退出吗？',
                                   '%d task(s) are still downloading.'#13#10'Progress is saved and can be resumed next time. Quit anyway?',
                                   '%d Aufgabe(n) werden noch geladen.'#13#10'Der Fortschritt wird gespeichert und lässt sich später fortsetzen. Trotzdem beenden?'),
    { sMsgNoLog }                 ('这个任务还没有开始过，没有可看的日志。'#13#10'点「开始」后会记录探测结果、每条连接的状态和失败原因。',
                                   'This task has not started yet, so there is no log.'#13#10'After starting, the probe result, every connection and any error are recorded.',
                                   'Diese Aufgabe wurde noch nicht gestartet, es gibt kein Protokoll.'#13#10'Nach dem Start werden Abfrage, jede Verbindung und Fehler aufgezeichnet.'),
    { sMsgCopied }                ('已复制下载链接地址', 'Download address copied', 'Download-Adresse kopiert'),
    { sAboutText }                ('MDM Delphi 版'#13#10#13#10 +
                                   '用 Delphi 10.3 (VCL/Win32) 重写的多连接下载管理器。'#13#10 +
                                   '引擎移植自 Mister Download Manager 的 Rust 实现：动态分段规划、每连接一个 HTTP 请求、'#13#10 +
                                   '断点续传、按偏移直接写入 .part 文件（没有最后的合并步骤）。'#13#10#13#10 +
                                   'HTTP 由 WinHTTP 提供（系统 TLS，无第三方 DLL）。',
                                   'MDM for Delphi'#13#10#13#10 +
                                   'A multi-connection download manager rewritten in Delphi 10.3 (VCL/Win32).'#13#10 +
                                   'The engine is ported from the Rust implementation of Mister Download Manager:'#13#10 +
                                   'dynamic segment planning, one HTTP request per connection, resumable downloads'#13#10 +
                                   'and positional writes straight into the .part file (no final merge step).'#13#10#13#10 +
                                   'HTTP comes from WinHTTP (system TLS, no third-party DLLs).',
                                   'MDM für Delphi'#13#10#13#10 +
                                   'Ein Multi-Verbindungs-Download-Manager, neu geschrieben in Delphi 10.3 (VCL/Win32).'#13#10 +
                                   'Die Engine ist aus der Rust-Implementierung von Mister Download Manager portiert:'#13#10 +
                                   'dynamische Segmentplanung, eine HTTP-Anfrage pro Verbindung, fortsetzbare Downloads'#13#10 +
                                   'und Schreiben direkt an die Zielposition in der .part-Datei (kein abschließendes Zusammenfügen).'#13#10#13#10 +
                                   'HTTP übernimmt WinHTTP (System-TLS, keine zusätzlichen DLLs).'),

    { sAddTitle }                 ('新建下载', 'New download', 'Neuer Download'),
    { sAddUrls }                  ('下载地址（一行一个：http / https，或 magnet:、.torrent 文件路径）：', 'Addresses (one per line: http / https, magnet:, or a .torrent file path):', 'Adressen (eine pro Zeile: http / https, magnet: oder Pfad zur .torrent-Datei):'),
    { sAddSaveTo }                ('保存到：', 'Save to:', 'Speichern unter:'),
    { sAddFileName }              ('文件名：', 'File name:', 'Dateiname:'),
    { sAddFileNameHint }          ('留空：按服务器 / 地址命名', 'Leave empty: name from the server / address', 'Leer lassen: Name vom Server / aus der Adresse'),
    { sAddConns }                 ('连接数：', 'Connections:', 'Verbindungen:'),
    { sAddStartNow }              ('立即开始下载', 'Start downloading now', 'Sofort herunterladen'),
    { sAddHint }                  ('提示：支持断点续传的地址可以暂停后继续；同一地址重复添加会另存为「(2)」。',
                                   'Tip: resumable addresses can be paused and continued; adding the same address again saves it as "(2)".',
                                   'Hinweis: fortsetzbare Adressen lassen sich anhalten und fortsetzen; dieselbe Adresse wird als „(2)“ gespeichert.'),
    { sAddButton }                ('下载', 'Download', 'Herunterladen'),
    { sAddNeedUrl }               ('请至少填写一个 http 或 https 地址。', 'Please enter at least one http or https address.', 'Bitte mindestens eine http- oder https-Adresse eingeben.'),
    { sAddBadUrls }               ('这些条目无效（坏的 magnet、找不到的 .torrent、非法地址），已忽略：', 'These entries are not usable (bad magnet, missing .torrent, invalid address) and were skipped:', 'Diese Einträge sind unbrauchbar (fehlerhafter magnet, fehlende .torrent, ungültige Adresse) und wurden übersprungen:'),
    { sAddNeedDir }               ('请选择保存目录。', 'Please choose a folder.', 'Bitte einen Ordner wählen.'),
    { sPickDir }                  ('选择保存目录', 'Choose a folder', 'Ordner wählen'),

    { sOptTitle }                 ('选项', 'Options', 'Optionen'),
    { sOptDir }                   ('默认目录：', 'Default folder:', 'Standardordner:'),
    { sOptConns }                 ('默认连接数：', 'Default connections:', 'Standard-Verbindungen:'),
    { sOptActive }                ('同时下载数：', 'Simultaneous downloads:', 'Gleichzeitige Downloads:'),
    { sOptRetries }               ('失败重试次数：', 'Retries:', 'Wiederholungen:'),
    { sOptAgent }                 ('User-Agent：', 'User-Agent:', 'User-Agent:'),
    { sOptAutoStart }             ('添加后立即开始下载', 'Start immediately after adding', 'Nach dem Hinzufügen sofort starten'),
    { sOptOpenFolder }            ('下载完成后打开所在文件夹', 'Open the folder when finished', 'Ordner nach Abschluss öffnen'),
    { sOptConfirmDelete }         ('删除任务前询问（同时删除未完成的临时文件）', 'Ask before removing a task (deletes its unfinished temp file)', 'Vor dem Entfernen fragen (löscht unfertige temporäre Datei)'),
    { sOptLanguage }              ('界面语言：', 'Language:', 'Sprache:'),
    { sOptPickDir }               ('选择默认保存目录', 'Choose the default folder', 'Standardordner wählen'),
    { sOptNeedDir }               ('默认目录不能为空。', 'The default folder cannot be empty.', 'Der Standardordner darf nicht leer sein.'),
    { sLangAuto }                 ('跟随系统', 'System language', 'Systemsprache'),

    { sDetTitle }                 ('下载详情', 'Download details', 'Download-Details'),
    { sDetSegCaption }            ('分块进度（每块一条连接；浅色为整块，深色为已写入）',
                                   'Blocks (one connection each; light = whole block, dark = written)',
                                   'Blöcke (je eine Verbindung; hell = ganzer Block, dunkel = geschrieben)'),
    { sDetColBlock }              ('块', 'Block', 'Block'),
    { sDetColRange }              ('区间', 'Range', 'Bereich'),
    { sDetColSize }               ('大小', 'Size', 'Größe'),
    { sDetColWritten }            ('已写', 'Written', 'Geschrieben'),
    { sDetColPercent }            ('进度', 'Progress', 'Fortschritt'),
    { sDetColConn }               ('连接', 'Conn', 'Verb.'),
    { sDetLog }                   ('引擎日志', 'Engine log', 'Engine-Protokoll'),
    { sDetInfo }                  ('%s / %s  (%s)      %s      %s      %d 段 · %d 连接',
                                   '%s / %s  (%s)      %s      %s      %d block(s) · %d connection(s)',
                                   '%s / %s  (%s)      %s      %s      %d Blöcke · %d Verbindungen'),
    { sDetRangesYes }             ('支持多连接', 'Multi-connection', 'Mehrere Verbindungen'),
    { sDetRangesNo }              ('不支持（单连接）', 'Not supported (single connection)', 'Nicht unterstützt (eine Verbindung)'),

    { sEtaSecs }                  ('%d 秒', '%d s', '%d Sek.'),
    { sEtaMinSecs }               ('%d 分 %d 秒', '%d min %d s', '%d Min. %d Sek.'),
    { sEtaHourMin }               ('%d 小时 %d 分', '%d h %d min', '%d Std. %d Min.'),
    { sEtaDayHour }               ('%d 天 %d 小时', '%d d %d h', '%d Tage %d Std.'),

    { sErrAddressUnknown }        ('地址无效：%s', 'Invalid address: %s', 'Ungültige Adresse: %s'),
    { sErrServerBusy }            ('服务器暂时不可用（HTTP %d）', 'Server temporarily unavailable (HTTP %d)', 'Server vorübergehend nicht verfügbar (HTTP %d)'),
    { sErrServerRefused }         ('服务器拒绝请求（HTTP %d）', 'Server refused the request (HTTP %d)', 'Server hat die Anfrage abgelehnt (HTTP %d)'),
    { sErrCannotParseRange }      ('无法解析 Content-Range：%s', 'Cannot parse Content-Range: %s', 'Content-Range nicht lesbar: %s'),
    { sErrFileChanged }           ('服务器上的文件已改变，无法续传（请重新下载）', 'The file changed on the server; it cannot be resumed (download it again)', 'Die Datei hat sich auf dem Server geändert; Fortsetzen nicht möglich (neu herunterladen)'),
    { sErrResumeFailed }          ('续传失败：HTTP %d', 'Resume failed: HTTP %d', 'Fortsetzen fehlgeschlagen: HTTP %d'),
    { sErrSizeChanged }           ('服务器上的文件大小变了（%d → %d 字节）', 'The file size on the server changed (%d → %d bytes)', 'Die Dateigröße auf dem Server hat sich geändert (%d → %d Bytes)'),
    { sErrCreatePart }            ('无法创建临时文件 %s（错误 %d）', 'Cannot create the temporary file %s (error %d)', 'Temporäre Datei %s kann nicht erstellt werden (Fehler %d)'),
    { sErrSeekPart }              ('无法定位临时文件（错误 %d）', 'Cannot seek in the temporary file (error %d)', 'Positionieren in der temporären Datei fehlgeschlagen (Fehler %d)'),
    { sErrPreallocPart }          ('无法预分配临时文件（错误 %d）', 'Cannot preallocate the temporary file (error %d)', 'Temporäre Datei kann nicht vorab zugewiesen werden (Fehler %d)'),
    { sErrPartNotOpen }           ('临时文件未打开', 'The temporary file is not open', 'Die temporäre Datei ist nicht geöffnet'),
    { sErrSeekWrite }             ('定位写位置失败（%d）', 'Cannot seek to the write position (%d)', 'Schreibposition nicht erreichbar (%d)'),
    { sErrWrite }                 ('写入失败（%d）', 'Write failed (%d)', 'Schreiben fehlgeschlagen (%d)'),
    { sErrWriteZero }             ('写入 0 字节', 'Wrote 0 bytes', '0 Bytes geschrieben'),
    { sErrSeekRead }              ('定位读位置失败', 'Cannot seek to the read position', 'Leseposition nicht erreichbar'),
    { sErrRead }                  ('读取失败（%d）', 'Read failed (%d)', 'Lesen fehlgeschlagen (%d)'),
    { sErrReadShort }             ('读取临时文件不足', 'Reading the temporary file returned too little data', 'Aus der temporären Datei kamen zu wenige Daten'),
    { sErrRenamePart }            ('无法重命名临时文件（错误 %d）', 'Cannot rename the temporary file (error %d)', 'Temporäre Datei kann nicht umbenannt werden (Fehler %d)'),
    { sErrSizeMismatch }          ('下载大小不符（%d / %d 字节）', 'Size mismatch (%d / %d bytes)', 'Größe stimmt nicht (%d / %d Bytes)'),
    { sErrNoConnectionLeft }      ('下载未能完成：没有可用的连接了', 'The download could not finish: no connection left', 'Download nicht abgeschlossen: keine Verbindung mehr verfügbar'),
    { sErrBadAddress }            ('地址无效：%s', 'Invalid address: %s', 'Ungültige Adresse: %s'),
    { sErrAskedWrongRange }       ('请求从 %d 开始，服务器给了 %d', 'Asked from %d, the server sent %d', 'Ab %d angefragt, der Server lieferte %d'),
    { sErrServerIgnoredRange }    ('服务器忽略了 Range（已不支持分段）', 'The server ignored Range (multi-connection unavailable)', 'Der Server ignoriert Range (keine Mehrfachverbindung mehr)'),
    { sErrReadFailed }            ('读取数据失败或超时', 'Reading data failed or timed out', 'Lesen fehlgeschlagen oder Zeitüberschreitung'),
    { sErrShortBody }             ('连接提前结束', 'The connection ended early', 'Die Verbindung endete zu früh'),
    { sErrPaused }                ('已暂停', 'Paused', 'Angehalten'),
    { sErrBadSavedSegments }      ('续传状态的分段表无效', 'The saved segment table is invalid', 'Die gespeicherte Segmenttabelle ist ungültig'),
    { sErrSavedSizeMismatch }     ('续传状态的文件大小与分段表不一致', 'The saved size does not match the segment table', 'Die gespeicherte Größe passt nicht zur Segmenttabelle'),

    { sLogProbe }                 ('探测完成：HTTP %d，大小 %s，分段=%s', 'Probe done: HTTP %d, size %s, ranges=%s', 'Abfrage fertig: HTTP %d, Größe %s, Bereiche=%s'),
    { sLogSaveTo }                ('保存到 %s', 'Saving to %s', 'Speichern unter %s'),
    { sLogWorkers }               ('启动 %d 条连接，文件大小 %s，分段=%s', 'Started %d connection(s), file size %s, ranges=%s', '%d Verbindung(en) gestartet, Dateigröße %s, Bereiche=%s'),
    { sLogWorkerDone }            ('连接 %d：没有剩余任务，结束（累计 %s）', 'Connection %d: nothing left to do, finishing (%s total)', 'Verbindung %d: nichts mehr zu tun, Ende (%s insgesamt)'),
    { sLogAllDataIn }             ('全部数据已到齐', 'All data received', 'Alle Daten sind da'),
    { sLogStopRequest }           ('收到停止请求', 'Stop requested', 'Stopp angefordert'),
    { sLogError }                 ('错误：%s', 'Error: %s', 'Fehler: %s'),
    { sLogRetry }                 ('连接 %d：%s；第 %d 次重试', 'Connection %d: %s; retry %d', 'Verbindung %d: %s; Wiederholung %d'),
    { sLogFinished }              ('下载完成：%s', 'Download complete: %s', 'Download fertig: %s'),
    { sLogJoinTimeout }           ('还有 %d 条连接没退出，先继续收尾', '%d connection(s) still running, finishing anyway', '%d Verbindung(en) laufen noch, Abschluss erfolgt trotzdem'),
    { sLogResumeFound }           ('发现未完成的下载，已下载 %s，继续。', 'Found an unfinished download, %s already done, continuing.', 'Unfertiger Download gefunden, %s bereits geladen, wird fortgesetzt.'),
    { sLogWorkerTimedOut }        ('连接 %d 未在期限内退出，先继续收尾', 'Connection %d did not stop in time, finishing anyway', 'Verbindung %d wurde nicht rechtzeitig beendet, Abschluss erfolgt trotzdem'),

    { sMsgRetrying }              ('；稍后重试', '; retrying shortly', '; neuer Versuch folgt'),
    { sMsgMagnetOff }             ('magnet 下载暂时不可用：当前网络环境下 DHT 找不到 peer。请改用 .torrent 文件，或直接贴 http/https 链接。', 'magnet downloads are temporarily disabled: DHT cannot find peers on this network. Please use a .torrent file or a plain http/https link.', 'magnet-Downloads sind vorübergehend deaktiviert: DHT findet in diesem Netz keine Peers. Bitte eine .torrent-Datei oder einen normalen http/https-Link verwenden.'),
    { sErrMagnetOff }             ('magnet 下载已被关闭（网络环境不支持 DHT），请改用 .torrent 文件', 'magnet downloads are disabled (DHT is not usable on this network); use a .torrent file instead', 'magnet-Downloads sind deaktiviert (DHT in diesem Netz nicht nutzbar); bitte eine .torrent-Datei verwenden'),
    { sErrResumeBadRange }        ('续传时无法解析 Content-Range', 'Cannot parse Content-Range while resuming', 'Content-Range beim Fortsetzen nicht lesbar'),
    { sErrSizeChangedShort }      ('服务器上的文件大小变了', 'The file size on the server changed', 'Die Dateigröße auf dem Server hat sich geändert'),
    { sErrFileChangedShort }      ('服务器上的文件已改变', 'The file changed on the server', 'Die Datei hat sich auf dem Server geändert'),
    { sErrOverlapCheck }          ('续传校验失败：文件在服务器上已改变', 'Resume check failed: the file changed on the server', 'Fortsetzungsprüfung fehlgeschlagen: Die Datei hat sich auf dem Server geändert'),
    { sErrWinHttp }               ('%s 失败（WinHTTP 错误 %d）', '%s failed (WinHTTP error %d)', '%s fehlgeschlagen (WinHTTP-Fehler %d)'),
    { sErrSaveState }             ('写入续传状态失败（%s）：%s: %s', 'Cannot write the resume state (%s): %s: %s', 'Fortsetzungsstatus kann nicht geschrieben werden (%s): %s: %s'),
    { sSegEmpty }                 ('  （还没有分段）', '  (no segments yet)', '  (noch keine Segmente)'),
    { sSegHeader }                ('  共 %d 段，文件 %s', '  %d segment(s), file %s', '  %d Segment(e), Datei %s'),
    { sSegRowConn }               ('  #%-2d %s – %s   已写 %s (%s)   连接 %d', '  #%-2d %s – %s   written %s (%s)   connection %d', '  #%-2d %s – %s   geschrieben %s (%s)   Verbindung %d'),
    { sSegRow }                   ('  #%-2d %s – %s   已写 %s (%s)', '  #%-2d %s – %s   written %s (%s)', '  #%-2d %s – %s   geschrieben %s (%s)')
  );

var
  Current: TLang = lgZh;

{ 当前语言的一条文字 }
function L(K: TStrKey): string;
{ 按 'zh' / 'en' / 'de' 切换；未知代码不动，返回 False }
function SetLanguageByCode(const ACode: string): Boolean;
function LanguageCode: string;
function LanguageIndex(const ACode: string; out AIndex: Integer): Boolean;
function SystemLanguage: TLang;

implementation

function L(K: TStrKey): string;
begin
  Result := S[K][Current];
end;

function LanguageIndex(const ACode: string; out AIndex: Integer): Boolean;
var
  I: TLang;
begin
  for I := Low(TLang) to High(TLang) do
    if SameText(ACode, LANGUAGE_CODES[I]) then
    begin
      AIndex := Ord(I);
      Exit(True);
    end;
  AIndex := -1;
  Result := False;
end;

function SetLanguageByCode(const ACode: string): Boolean;
var
  I: Integer;
begin
  Result := LanguageIndex(ACode, I);
  if Result then
    Current := TLang(I);
end;

function LanguageCode: string;
begin
  Result := LANGUAGE_CODES[Current];
end;

{ 跟随系统：看 Windows 的界面语言，只会落在中/英/德三种之一 }
function SystemLanguage: TLang;
var
  Id: Integer;
begin
  Id := GetUserDefaultUILanguage;
  case Id and $3FF of
    $04:  Result := lgZh;   // 中文
    $07:  Result := lgDe;   // 德语
  else
    Result := lgEn;
  end;
end;

end.
