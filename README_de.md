# MDM Delphi — Multi-Verbindungs-Download-Manager (Rust → Delphi-Portierung)
Portiere den Download-Engine-Kern von Mister Download Manager (Rust, GPL-3.0) nach Delphi 10.3 Rio / VCL / Win32, mit einer nutzbaren Desktop-Oberfläche.

Auf diesem Rechner verifiziert: dcc32 33.0 (Delphi 10.3) kompiliert erfolgreich; 136 Unit-Tests + 4 echte HTTP-End-to-End-Tests bestehen alle (Multi-Verbindung, Single-Verbindungs-Fallback, Pause/Fortsetzen, Dateiänderungserkennung, inkl. SHA-256-Prüfung).

1. Schnellstart
powershell
# Kompilieren + Unit-Tests ausführen
powershell -ExecutionPolicy Bypass -File build.ps1

# Kompilieren + Unit-Tests + End-to-End-Tests (benötigt Node.js)
powershell -ExecutionPolicy Bypass -File build.ps1 -E2E

# Nur Tests ausführen
powershell -ExecutionPolicy Bypass -File build.ps1 -Tests
Artefakte:

Datei	Beschreibung
bin\MDM.exe	Hauptprogramm (VCL)
bin\Tests.exe	Unit-Tests (mit --ui wird auch der UI-Aufbau getestet)
bin\EngineTest.exe	Engine-End-to-End-Tests (zusammen mit tools\range-server.js)
Du kannst auch MDM.dproj direkt in RAD Studio öffnen (Release/Win32). src und ui sind bereits im Suchpfad; das Hauptformular ui\MDM.Main.dfm enthält nur grundlegende Eigenschaften—alle Steuerelemente werden im Code erstellt.

2. Entsprechung zum ursprünglichen Rust-Projekt
Rust (crates/engine/src/)	Delphi-Unit	Beschreibung
planner.rs	src\MDM.Planner.pas	Dynamischer Segmentplaner, Zeile für Zeile portiert (assign/claim/commit/release/absorb_next, 4-KB-Ausrichtung, Preemption-Grace)
download.rs (Hauptteil)	src\MDM.Download.pas	Probing, parallele Verbindungen, offsetbasiertes Schreiben, Fortschritt, Wiederholungen, Abschluss
download.rs (Options usw.)	src\MDM.Types.pas	Optionen, Zustände, Snapshots, Fehlertypen
state.rs	src\MDM.State.pas	<Datei>.mdm.json-Fortsetzungszustand, Format identisch mit der Rust-Version (Version 1)
naming.rs	src\MDM.Naming.pas	Content-Disposition, RFC 5987, ungültige Zeichen, Nummerierung bei Namenskonflikten
net.rs / reqwest	src\MDM.Http.pas	HTTP(S) über WinHTTP: Range, If-Range, Redirects, Systemproxy, TLS
—	src\MDM.Url.pas	Leichtgewichtiger URL-Parser
—	src\MDM.Format.pas	Formatierung von Größe/Geschwindigkeit/Restzeit/Statustext
crates/app (Liste, Einstellungen)	src\MDM.Settings.pas + ui\*	Persistenz von Downloadliste und Einstellungen, Hauptfenster, Dialoge
Die von Rust state.rs und von diesem Port geschriebenen .mdm.json-Dateien können sich gegenseitig lesen, was den Abgleich erleichtert.

3. Funktionsweise der Engine
text
Probing: GET + Range: bytes=0-0
  ├─ 206 → Range unterstützt, Content-Range liefert Gesamtgröße
  └─ 200 → Range nicht unterstützt (Content-Length verwenden; falls nicht vorhanden, Single-Verbindungs-Streaming)

Segmentierung: Planner verwaltet eine Segmenttabelle, die [0, size) abdeckt
  ├─ Neue Verbindung: nimmt ein freies Segment; falls keins vorhanden, wird das größte Segment halbiert
  ├─ Verbindung auf benachbartem Segment hat noch keine Bytes empfangen → direkt übernehmen (IDM-Ansatz)
  └─ Verbindung ruft Claim vor dem Schreiben auf die Platte auf, Commit nach dem Schreiben (Teilungspunkt wird von der beanspruchten Position berechnet, schneidet nie in gerade geschriebene Bytes)

Verbindungen: ein Thread + eine WinHTTP-Sitzung pro Verbindung
  ├─ Range: bytes=from-to, mit If-Range (starker ETag oder Last-Modified)
  ├─ Schreiben während des Empfangens: WriteFile an den entsprechenden Offset von .mdm.part (kein abschließendes Zusammenführen)
  ├─ Überlappungsprüfung beim Fortsetzen: die 64 Bytes vor dem Unterbrechungspunkt erneut senden und mit der Platte vergleichen; Abweichung bedeutet Datei geändert
  └─ Fehler werden mit exponentiellem Backoff wiederholt; Fortschritt setzt das Wiederholungsbudget zurück

Zustand: alle 2 Sekunden FlushFileBuffers → atomares Schreiben von <Datei>.mdm.json
Abschluss: Größe prüfen → Zustandsdatei löschen → .mdm.part in endgültige Datei umbenennen
Thread-Modell: 1 Supervisor-Thread + N Verbindungs-Threads. Nach außen wird nur Snapshot (gesperrte Kopie) exponiert; der UI-Thread pollt mit einem 300-ms-Timer—keine Cross-Thread-Callbacks, kein Risiko von UI-Handle-Leaks.

Warum WinHTTP
Im System integriert, nutzt SChannel, keine Notwendigkeit, OpenSSL-DLLs mitzuliefern;

Native Unterstützung für Range/Fortsetzen, HTTP/1.1 Keep-Alive, Systemproxy (IE-Einstellungen), TLS 1.2/1.3;

Synchrone API entspricht natürlich dem Modell „eine Anfrage pro Verbindung".

Zustand und Pause
Beim Pausieren gilt die Reihenfolge „zuerst FlushFileBuffers → dann Zustand schreiben → schließlich Datei schließen", damit die Zustandsdatei niemals noch nicht auf die Platte geschriebene Bytes aufzeichnet. Beim Fortsetzen wird zuerst der Zustand gelesen, dann der Server geprobt (mit If-Range): Eine 200-Antwort bedeutet, die Datei hat sich geändert, und es wird gemeldet „Die Datei auf dem Server hat sich geändert; Fortsetzen nicht möglich."

4. Oberfläche
Symbolleiste: Neuer Download, Start, Pause, Löschen, Ordner öffnen, Optionen

Liste mit 8 Spalten: Datei, Größe, Heruntergeladen, Fortschritt, Geschwindigkeit, Verbleibend, Status, URL

Die Fortschrittsspalte ist ein Fortschrittsbalken (blau während des Downloads, grün bei Abschluss), gezeichnet über TListView CustomDraw; TListView.OwnerDraw darf nicht aktiviert werden: Unter OwnerDraw zeichnet VCL standardmäßig nur die Caption der ersten Spalte, alle anderen Spalten bleiben leer (Vcl.ComCtrls' TCustomListView.DrawItem besteht aus nur zwei Zeilen: FillRect + TextOut(Caption))

Unten: Fortschrittsbalken für die ausgewählte Aufgabe + Statusleiste (Aufgabenanzahl, Gesamtgeschwindigkeit, Gesamtfortschritt)

Warteschlange: Anzahl gleichzeitiger Downloads einstellbar (Standard 3); der Rest wartet

Doppelklick: abgeschlossen → Datei öffnen; fehlgeschlagen → „Details / Protokoll" öffnen, um den Grund zu sehen; pausiert → fortsetzen

Statusspalte: Bei Fehler wird der Grund direkt angezeigt (z. B. „Fehlgeschlagen: Server hat Anfrage abgelehnt (HTTP 404)"); in der Verbindungsphase werden die gewarteten Sekunden angezeigt („Verbinde… (12 s)")—Hänger sind sofort sichtbar

Details / Protokoll (Menü „Download → Details / Protokoll…", oder Doppelklick auf eine fehlgeschlagene Aufgabe): URL, endgültige URL, Status jeder Verbindung, die letzten 200 Engine-Protokolleinträge (Probe-Ergebnisse, Wiederholungsgründe, Speicherpfad), Ein-Klick-Kopieren

BitTorrent / magnet (neu): .torrent funktioniert direkt; magnet ist derzeit deaktiviert (Netzwerk/DHT unzuverlässig, siehe unten)

UI-Sprachen: Chinesisch / Englisch / Deutsch, umschaltbar in „Optionen" (Standard folgt dem System); wirkt sofort ohne Neustart

Liste und Einstellungen werden in %APPDATA%\MDM-Delphi\ gespeichert (downloads.json, settings.json)

Beim Beenden speichern laufende Aufgaben automatisch den Fortschritt; beim nächsten Start werden sie als „Pausiert" angezeigt—zum Fortsetzen „Start" klicken

5. Was im Vergleich zum Original nicht umgesetzt wurde
Dies ist ein lauffähiger Portierungsausgangspunkt, keine vollständige Nachbildung. Die Rust-Version hat außerdem:

FTP/FTPS, BitTorrent/magnet, Video (yt-dlp/ffmpeg), Galerien, Debrid;

Browsererweiterung + Native Messaging, Single-Instance-IPC, Fernsteuerung, MCP, CLI/Headless-Modus;

Seitenspezifische Parser (Google Drive, MediaFire…), Cloudflare-Challenge-Behandlung, browser-imitierende Verbindungen;

Geschwindigkeitsbegrenzung (Token-Bucket), pro Host gelernte Verbindungslimits, proaktives Wiederverbinden langsamer Verbindungen, Proxy-PAC, DNS over HTTPS;

Kategorien, geplante Aufgaben, Themes, 86 Sprachen, Absturzberichte, vollständig selbstgezeichnete UI (egui).

Wenn du weiterarbeiten möchtest, ist die natürlichste Reihenfolge: Rate Limiter → Verbindungslimit pro Host → FTP → Kategorien/Warteschlangenregeln.

6. Bekannte Einschränkungen
Pause/Stopp ist „asynchron": Nach Klick auf Pause können Verbindungs-Threads noch einige hundert Millisekunden zum tatsächlichen Beenden brauchen (bis zu 10 Sekunden, während denen TDownload.IsBusy true ist). Ein Klick auf „Start" in diesem Fenster geht nicht verloren—die Engine merkt sich die Anfrage und setzt automatisch fort, wenn die Bereinigung abgeschlossen ist; die Statusleiste zeigt „Beende vorherige Verbindungsrunde, wird gleich automatisch fortgesetzt…".

Pause/Stopp wartet auf die Rückkehr des aktuellen WinHttpReadData (Standard-Empfangs-Timeout 30 Sekunden). Bei normaler Übertragung ist es sofort; nur wenn der Server lange kein Byte sendet, kann Pause bis zu ein Timeout warten. Für mehr Geschwindigkeit TDownloadOptions.ReceiveTimeoutMs verringern.

Kein Single-Instance, Tray-Icon, URL-Drag-and-Drop oder Autostart.

Fortsetzen hängt von Range-Unterstützung des Servers ab; Server ohne Unterstützung fallen auf eine Single-Verbindung zurück und können nicht fortgesetzt werden (wie in der Rust-Version).

Die Fortschrittsspalte ist reiner Text (zehn Blöcke + Prozent), keine Selbstzeichnung; unter hohem DPI müssen Spaltenbreiten möglicherweise einmalig manuell angepasst werden.

7. Code-Karte
Was du ändern willst	Wo du nachschauen solltest
Segmentierungsstrategie (wie fein aufteilen, wann preempten)	Assign / Claim / Commit in src\MDM.Planner.pas
Probing, Wiederholungen, Abschluss	Prepare / WorkerRun / ReceiveSegment / FinishDownload in src\MDM.Download.pas
Request-Header, Timeouts, Proxy, TLS	src\MDM.Http.pas
Dateinamenregeln	src\MDM.Naming.pas
Fortsetzungsdateiformat	src\MDM.State.pas
Listen-/Einstellungsspeicherung	src\MDM.Settings.pas
UI	ui\MDM.Main.pas (Hauptformular), ui\MDM.AddDialog.pas, ui\MDM.OptionsDialog.pas, ui\MDM.DetailsDialog.pas
UI-Texte (Chinesisch/Englisch/Deutsch)	src\MDM.Lang.pas: Alle Texte stehen in der S-Tabelle, eine Zeile pro Sprache
Segmentkarte	ui\MDM.SegmentBar.pas
Tests:

tests\Tests.dpr: Planner (inkl. 3000-Schritt-Zufalls-Invariantenprüfung, aus den Rust-Testfällen übernommen), Benennung, Fortsetzungszustand, URL, Formatierung; mit --ui wird zusätzlich verifiziert, dass die drei Formulare konstruiert und die Liste aktualisiert werden können.

tests\EngineTest.dpr + tools\range-server.js: lokaler Range-Server (kann fehlende Range-Unterstützung, Ratenbegrenzung, If-Range-Mismatch simulieren), vier Szenarien + SHA-256-Prüfung.

8. Lizenz
Das ursprüngliche Projekt Mister Download Manager ist GPL-3.0. Dieser Port ist ein abgeleitetes Werk und wird ebenfalls unter GPL-3.0 veröffentlicht (siehe LICENSE). Das Urheberrecht am Originalprojekt liegt bei Ahmed Nefzaoui und Mitwirkenden.

BitTorrent / magnet-Unterstützungsbereich
Nativ in Delphi implementiert (src\MDM.Bencode.pas, MDM.Torrent.pas, MDM.Tracker.pas, MDM.BT.pas, MDM.Dht.pas), ohne jegliche Drittanbieter-BT-Bibliotheken oder externe Programme.

Aktueller Status: magnet ist deaktiviert.
Der Schalter befindet sich in src\MDM.Types.pas: MDM_MAGNET_ENABLED = False.
Der Grund ist, dass DHT (reines UDP) in diesem Netzwerk zu wenige Knoten findet, was die praktische Nutzbarkeit instabil macht;
.torrent-Dateidownloads sind nicht betroffen (über Tracker / direkte Peers, alles TCP).
Um magnet wiederherzustellen: Konstante auf True setzen und neu kompilieren; keine weiteren Codeänderungen nötig;
die End-to-End-Tests entsprechend um den Parameter -WithMagnet ergänzen.

Unterstützt

Fähigkeit	Beschreibung
.torrent	Einzeldatei, Multidatei; Multidatei wird nach Offset auf einzelne Dateien aufgeteilt
magnet:	xt=urn:btih: unterstützt 40-Hex und 32-Zeichen-Base32
Metadaten	magnet holt das Info-Dictionary über die ut_metadata-Erweiterung (BEP-9/10) von Peers und prüft dann SHA-1
DHT	KRPC (BEP-5): find_node / get_peers. Magnet ohne Tracker kann ebenfalls Peers finden; verwendet standardmäßig öffentliche Bootstrap-Knoten
Fortsetzen	Abgeschlossene Stücke werden in <info_hash>.mdm.bt.json aufgezeichnet (ein Zeichen pro Stück als Bitmap); Neustart lädt nur fehlende Stücke
Tracker	HTTP / HTTPS announce, Compact- und Dictionary-Peer-Formate
Übertragung	TCP-Peer-Verbindungen, unverschlüsselt, mehrere Peers parallel; pipelined Anfragen pro Peer, SHA-1-Prüfung nach jedem vollständigen Stück vor dem Schreiben auf die Platte
Prüfung	Jedes Stück wird gegen den 20-Byte-SHA-1 im Torrent geprüft; fehlerhafte Stücke werden verworfen und erneut heruntergeladen
Nicht unterstützt (explizite Grenzen, um falsche Erwartungen zu vermeiden)

PEX (Peer Exchange): DHT reicht aus; PEX nicht implementiert;

UDP-Tracker (udp://), uTP, Protokollverschlüsselung (MSE/PE);

Seeding (nur Download, kein Upload), Ratenbegrenzung, Endgame;

announce_peer: teilt DHT nicht mit „Ich habe diesen Torrent".

Fortsetzen

Pause, Programm beenden oder sogar nach Netzwerkverlust neu verbinden—alles funktioniert: Abgeschlossene Stücke werden in <info_hash>.mdm.bt.json im Zielverzeichnis aufgezeichnet; beim nächsten Start wird die Bitmap zurückgelesen und nur fehlende Stücke geladen, wobei am Ende weiterhin jedes Stück per SHA-1 geprüft wird.

Hinzufügen

In „Neuer Download" eine pro Zeile, gemischt möglich:

text
https://example.com/a.zip