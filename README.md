# 98_BambuLab.pm

FHEM-Modul für **Bambu Lab 3D-Drucker** – verbindet sich direkt über die lokale MQTT-Schnittstelle des Druckers (TLS, Port 8883), ohne Home Assistant, ohne Proxy-Server und ohne dauerhafte Cloud-Verbindung.

> Entwickelt für: **Bambu Lab P1S / P1P** (andere Modelle mit modellspezifischen Einschränkungen)  
> Funktional angelehnt an die Home-Assistant-Integration [ha-bambulab](https://github.com/greghesp/ha-bambulab)  
> **Status:** Version 1.0.2. Getestet mit einer Offline-Testsuite (MQTT-Protokoll, Status-Deltas, Befehle, Cloud-Login, Kamera gegen nachgebaute Server). Der Praxistest am echten Drucker läuft noch, Rückmeldungen per Issue sind willkommen.

---

## Inhalt

- [Funktionsweise](#funktionsweise)
- [Voraussetzungen](#voraussetzungen)
- [Installation](#installation)
- [Einrichtung](#einrichtung)
- [Attribute](#attribute)
- [Set-Befehle](#set-befehle)
- [Get-Befehle](#get-befehle)
- [Internals](#internals)
- [Readings](#readings)
- [Beispiel-Konfiguration](#beispiel-konfiguration)
- [Webapp](#webapp)
- [Hintergrund: Protokoll](#hintergrund-protokoll)

---

## Funktionsweise

Das Modul baut eine eigene, nicht-blockierende MQTT-3.1.1-Verbindung über TLS zum Drucker im Heimnetz auf (FHEM-`DevIo`). Der Drucker schickt seinen Status als JSON, das Modul schreibt daraus Readings und sendet Befehle auf demselben Weg zurück.

Der Ablauf:

```
TLS-Connect :8883 → MQTT CONNECT (bblp + Access Code) → SUBSCRIBE device/<SN>/report → pushall → Readings schreiben
```

Die P1-Serie schickt nach dem ersten vollständigen Status nur noch **Änderungen** (Deltas). Das Modul führt sie zu einem Gesamtstatus zusammen, sodass alle Readings immer vollständig sind. Bricht die Verbindung ab (z. B. Drucker aus), verbindet sich das Modul selbstständig neu. Ein Watchdog fordert Daten an, wenn der Drucker länger nichts sendet.

Die **Bambu-Cloud** wird nur optional benutzt, um den Access Code abzuholen (auch mit E-Mail-Code oder 2FA). Lehnt der Drucker den gespeicherten Code ab, holt das Modul einmal automatisch einen neuen.

---

## Voraussetzungen

- FHEM ab Version 6.x
- Perl-Module:
  - `IO::Socket::SSL` (meist vorhanden, sonst: `apt install libio-socket-ssl-perl`)
  - `JSON` oder `JSON::PP` (`JSON::PP` ist Standard-Perl)
- `DevIo`, `HttpUtils`, `Blocking` (FHEM-intern, immer vorhanden)
- Bambu Lab Drucker im lokalen Netzwerk
- Am Drucker: **LAN-Modus** aktiv. Für **Steuerbefehle** ist bei neuerer Firmware zusätzlich der **Entwicklermodus** nötig (Bambu beschränkt Fremdsteuerung ab X1C 01.08.05.00, P1 01.08.02.00, A1 01.05.00.00). Ohne ihn liefert das Modul nur Status-Readings.

---

## Installation

1. `98_BambuLab.pm` in das FHEM-Modulverzeichnis kopieren:

```bash
cp FHEM/98_BambuLab.pm /opt/fhem/FHEM/
```

2. FHEM neu starten oder das Modul laden:

```
reload 98_BambuLab
```

3. *(Optional)* Webapp installieren:

```bash
cp -r www/bambulab /opt/fhem/www/
```

---

## Einrichtung

### 1. Device anlegen

IP-Adresse und Seriennummer des Druckers angeben. Beide stehen am Drucker unter *Einstellungen → WLAN* bzw. *Netzwerk* (die Seriennummer ist die 15-stellige SN, nicht der Name `3DP-…`):

```
define Werkstatt_P1S BambuLab 192.168.178.50 01P00A123456789
```

Das Modell wird an der Seriennummer erkannt (`01P` = P1S, `01S` = P1P, `00M` = X1C, `039` = A1 …) und kann per Attribut `model` überschrieben werden.

### 2. Access Code setzen

Der Access Code wird **verschlüsselt** im internen FHEM-Schlüsselspeicher abgelegt und erscheint **nicht** in der Konfigurationsdatei:

```
set Werkstatt_P1S accessCode 12345678
```

Alternativ kann der Code beim `define` als drittes Argument angegeben werden – er wird dann sofort in den Schlüsselspeicher verschoben und aus der Definition entfernt.

FHEM baut daraufhin die Verbindung auf. Das Reading `connection` zeigt `connected`, sobald Daten fließen.

### 3. *(Optional)* Access Code aus der Cloud holen

```
set Werkstatt_P1S cloudLogin name@example.com MeinPasswort
```

Verlangt Bambu einen E-Mail- oder 2FA-Code, steht das im Reading `cloudStatus`. Dann:

```
set Werkstatt_P1S cloudCode 123456
```

Gespeichert wird nur das Token, **nicht** das Passwort. Bei Accounts ohne Passwort (Google/Apple) einfach nur die E-Mail angeben, dann kommt direkt ein Code per Mail.

---

## Attribute

| Attribut | Standard | Beschreibung |
|---|---|---|
| `model` | auto | Modell, überschreibt die Erkennung aus der Seriennummer (`P1P`, `P1S`, `A1`, `A1MINI`, `X1`, `X1C`, `X1E`, `H2D`, `H2S`, `P2S`) |
| `amsReadings` | `1` | `0` = keine AMS-Readings anlegen |
| `hmsReadings` | `1` | `0` = keine HMS-Fehler-Readings anlegen |
| `pushallInterval` | `0` | Vollständigen Status zyklisch anfordern (Sekunden, min. 60). Bei der P1-Serie sparsam einsetzen |
| `snapshotPath` | `<modpath>/www/snapshots` | Verzeichnis für Kamerabilder |
| `snapshotInterval` | `0` | Während eines Drucks alle n Sekunden ein Kamerabild speichern (min. 10) |
| `snapshotOnFinish` | `0` | `1` = Kamerabild, wenn ein Druck fertig ist oder fehlschlägt |
| `cloudRegion` | `global` | `china` für Accounts auf bambulab.cn |
| `disable` | `0` | `1` = Verbindung trennen und deaktivieren |
| `stateFormat` | – | Freie Formatierung des STATE-Wertes (FHEM-Standard) |
| `event-on-change-reading` | – | Readings werden ohnehin nur bei Änderung aktualisiert |
| `event-min-interval` | – | Empfohlen für Temperaturen und Lüfter, um DbLog zu entlasten |

---

## Set-Befehle

| Befehl | Beschreibung |
|---|---|
| `set <name> pause` / `resume` / `stop` | Laufenden Druck pausieren, fortsetzen, abbrechen |
| `set <name> light on\|off` | Kammerlicht |
| `set <name> speed silent\|standard\|sport\|ludicrous` | Geschwindigkeitsprofil |
| `set <name> bedTemp <°C>` | Solltemperatur Druckbett (G-Code `M140`) |
| `set <name> nozzleTemp <°C>` | Solltemperatur Düse (G-Code `M104`) |
| `set <name> fanPart\|fanAux\|fanChamber <0–100>` | Lüfter in Prozent (G-Code `M106`) |
| `set <name> home` | Achsen referenzieren (wird während eines Drucks abgelehnt) |
| `set <name> gcode <G-Code>` | Beliebigen G-Code senden, mehrere Zeilen mit `\n` trennen |
| `set <name> amsLoad <A1…D4\|ext>` | Filament aus AMS-Slot bzw. externer Spule laden |
| `set <name> amsUnload` | Aktuelles Filament entladen |
| `set <name> amsRetry` / `amsDone` | AMS-Vorgang wiederholen bzw. bestätigen |
| `set <name> snapshot` | Aktuelles Kamerabild speichern (P1/A1-Serie) |
| `set <name> refresh` | Vollständigen Status anfordern (`pushall`) |
| `set <name> reconnect` | Verbindung neu aufbauen |
| `set <name> accessCode <Code>` | Access Code verschlüsselt speichern und neu verbinden |
| `set <name> cloudLogin <E-Mail> [<Passwort>]` | Bei der Bambu-Cloud anmelden, um den Access Code zu holen |
| `set <name> cloudCode <Code>` | E-Mail- oder 2FA-Code für den Cloud-Login |
| `set <name> cloudFetchAccessCode` | Access Code mit gespeichertem Token erneut holen |
| `set <name> cloudLogout` | Gespeichertes Cloud-Token löschen |

> Steuerbefehle brauchen am Drucker den LAN-Modus und bei neuerer Firmware den Entwicklermodus. Die Antwort des Druckers steht im Reading `lastCommandResult`.

---

## Get-Befehle

| Befehl | Beschreibung |
|---|---|
| `get <name> status` | Kompletter zusammengeführter Druckerstatus als JSON (zur Fehlersuche) |
| `get <name> accessCodeStored` | `yes`/`no` – ob ein Access Code gespeichert ist |

---

## Internals

| Internal | Beschreibung |
|---|---|
| `HOST` | IP-Adresse bzw. Hostname des Druckers |
| `SERIAL` | Seriennummer |
| `MODEL` | Erkanntes oder per Attribut gesetztes Modell |
| `CLIENTID` | MQTT-Client-ID der aktuellen Verbindung |
| `DeviceName` | `<HOST>:8883` |
| `VERSION` | Modulversion |

---

## Readings

### Druckauftrag

| Reading | Einheit | Beschreibung |
|---|---|---|
| `state` | – | Druckstatus, beim Drucken mit Fortschritt, z. B. `running 64%` |
| `connection` | – | `connected` / `disconnected` |
| `printState` | – | `idle`, `prepare`, `running`, `pause`, `finish`, `failed` |
| `progress` | % | Fortschritt |
| `remainingTime` | min | Restzeit |
| `remainingTimeHHMM` | h:mm | Restzeit formatiert |
| `endTime` | HH:MM | Voraussichtliches Ende |
| `layer` / `totalLayers` | – | Aktuelle Schicht / Schichten gesamt |
| `stage` / `stageId` | – | Aktuelle Phase im Klartext, z. B. `auto_bed_leveling`, `paused_filament_runout` |
| `printName` | – | Name des Auftrags |
| `gcodeFile` | – | Pfad der G-Code-Datei |
| `printType` | – | `local`, `cloud`, `idle` … |
| `startTime` | – | Startzeitpunkt des Auftrags |

### Temperaturen, Lüfter, Geschwindigkeit

| Reading | Einheit | Beschreibung |
|---|---|---|
| `nozzleTemp` / `nozzleTarget` | °C | Düse Ist / Soll |
| `bedTemp` / `bedTarget` | °C | Druckbett Ist / Soll |
| `chamberTemp` | °C | Kammer (nur Modelle mit Kammersensor, nicht P1/A1) |
| `fanPart` / `fanAux` / `fanChamber` / `fanHeatbreak` | % | Lüfter |
| `speedProfile` / `speedPercent` | – / % | Geschwindigkeitsprofil |
| `light` / `workLight` | – | `on`, `off`, `flashing` |

### AMS

| Reading | Beschreibung |
|---|---|
| `amsUnits` | Vorhandene AMS-Einheiten, z. B. `A` oder `A,B` |
| `amsA_humidity` / `amsA_humidityRaw` / `amsA_temp` | Feuchte-Stufe, Feuchte in % (neuere Firmware), Temperatur |
| `amsA_slot1_type` … `amsA_slot4_type` | Material (`PLA`, `PETG` …) oder `empty` |
| `amsA_slotN_color` | Farbe als `#RRGGBB` |
| `amsA_slotN_remain` | Restmenge in % (`unknown` ohne RFID) |
| `amsA_slotN_name` | Marke/Sorte, z. B. `PLA Basic` |
| `amsA_slotN_tempMin` / `_tempMax` / `_k` | Düsentemperaturbereich, Pressure Advance |
| `activeSlot` | Geladener Slot, z. B. `A2`, `ext` oder `none` |
| `ext_type` / `ext_color` | Externe Spule |
| `amsA_firmware` | Firmware der AMS-Einheit |

### Fehler, Kamera, System

| Reading | Beschreibung |
|---|---|
| `printError` | Druckfehler-Code, z. B. `0300_400C`, sonst `none` |
| `hmsCount` / `hmsCodes` / `hmsUrl` | HMS-Meldungen (`0300_8000_0002_0001`) mit Link ins Bambu-Wiki |
| `snapshotFile` / `snapshotTime` / `snapshotSize` / `snapshotState` | Letztes Kamerabild |
| `firmware` / `firmwareUpdate` / `firmwareNew` | Firmware und verfügbares Update |
| `wifiSignal` | WLAN-Signal in dBm |
| `nozzleDiameter` / `nozzleType` | Düse |
| `sdCard` | `yes` / `no` |
| `lastCommandResult` | Antwort des Druckers auf den letzten Befehl |
| `lastError` | Letzter Verbindungsfehler |
| `cloudStatus` / `cloudDevices` / `cloudDeviceName` | Status des Cloud-Logins, Geräte im Account |

---

## Beispiel-Konfiguration

```perl
# Device anlegen (IP und Seriennummer des Druckers)
define Werkstatt_P1S BambuLab 192.168.178.50 01P00A123456789

# Access Code einmalig setzen – erscheint NICHT in fhem.cfg:
# set Werkstatt_P1S accessCode 12345678

attr Werkstatt_P1S alias Bambu Lab P1S
attr Werkstatt_P1S icon it_printer
attr Werkstatt_P1S snapshotOnFinish 1
attr Werkstatt_P1S snapshotInterval 300
attr Werkstatt_P1S event-min-interval nozzleTemp:60,bedTemp:60,fanPart:60,fanAux:60,fanChamber:60,wifiSignal:300
attr Werkstatt_P1S DbLogExclude .*
attr Werkstatt_P1S DbLogInclude printState,progress,nozzleTemp,bedTemp,layer

# Kammerlicht als eigener Schalter (z. B. für HomeKit/Alexa)
define Werkstatt_P1S_Licht readingsProxy Werkstatt_P1S:light
attr Werkstatt_P1S_Licht setList on off
attr Werkstatt_P1S_Licht setFn { return "light $CMD";; }
attr Werkstatt_P1S_Licht valueFn { return ($VALUE eq 'on') ? 'on' : 'off';; }
attr Werkstatt_P1S_Licht genericDeviceType light

# Pushover-Meldung mit Kamerabild, wenn ein Druck fertig ist
define Meldung_P1S_Druckende notify Werkstatt_P1S:printState:.finish {\
  InternalTimer(gettimeofday() + 30, sub {\
    my $file = ReadingsVal('Werkstatt_P1S', 'snapshotFile', '');;\
    fhem("set pushmsg msg title=\"3D-Drucker\" Der Druck ist fertig. attachment=\"$file\"");;\
  }, undef);;\
}
```

> **Hinweis:** `snapshotOnFinish` erzeugt das Bild erst beim Druckende, daher wartet die Meldung 30 Sekunden.

---

## Webapp

Unter `www/bambulab/index.html` liegt eine vollständige Single-File-Webapp mit:

- **Fortschrittsring** mit Restzeit, voraussichtlichem Ende, Schicht und aktueller Phase
- **Steuerung**: Pause/Fortsetzen und Stopp (jeweils mit Rückfrage), Kammerlicht, Geschwindigkeitsprofil
- **Kamera**: letztes Kamerabild, neues Bild auf Knopfdruck, automatische Aktualisierung
- **Temperaturen** mit Plus/Minus und Voreinstellungen (Heizung aus, PLA, PETG)
- **Lüfter** als Regler
- **AMS**: farbige Spulen mit Material, Sorte, Restmenge und aktivem Slot, Laden/Entladen per Tipp
- **Meldungen**: HMS-Fehlercodes mit Link ins Bambu-Wiki
- **Verlaufs-Charts** (Tab): Temperaturen und Fortschritt über 6 h / 24 h / 7 Tage aus DbLog

<img src="screenshots/webapp-live.png" width="48%" alt="Webapp Screenshot Live"> <img src="screenshots/webapp-verlauf.png" width="48%" alt="Webapp Screenshot Verlauf">

### Webapp installieren

```bash
cp -r www/bambulab /opt/fhem/www/
```

Aufruf im Browser:

```
http://<fhem-ip>:8083/fhem/bambulab/index.html
```

Beim ersten Aufruf über das Einstellungs-Icon (⚙) konfigurieren:
- **FHEM URL**: z.B. `/fhem` (selber Host) oder `http://192.168.178.x:8083/fhem`
- **FHEM Device-Name**: `Werkstatt_P1S` (oder eigener Name)
- **DbLog Device-Name**: `DBLOG` (für den Verlaufs-Tab)

Die Einstellungen werden im Browser-`localStorage` gespeichert.

---

## Hintergrund: Protokoll

Das Protokoll stammt aus der Analyse der Home-Assistant-Integration [ha-bambulab](https://github.com/greghesp/ha-bambulab) (`pybambu`).

### MQTT-Verbindung (LAN)

```
Host:      <Drucker-IP>:8883, TLS 1.2 (selbstsigniertes Zertifikat)
Benutzer:  bblp
Passwort:  <Access Code>
Status:    SUBSCRIBE device/<Seriennummer>/report
Befehle:   PUBLISH   device/<Seriennummer>/request

Nach dem Verbinden:
  {"info":    {"command": "get_version"}}
  {"pushing": {"command": "pushall"}}
```

Statusmeldungen kommen als `{"print": {"command": "push_status", ...}}`. `msg = 0` ist ein vollständiger Status, alles andere ein Delta. Arrays (AMS, Slots, Lichter) werden anhand ihrer `id` bzw. `node` zusammengeführt.

### Befehle (Auswahl)

```
Pause:       {"print":  {"command": "pause"}}
Licht:       {"system": {"command": "ledctrl", "led_node": "chamber_light", "led_mode": "on", ...}}
Tempo:       {"print":  {"command": "print_speed", "param": "2"}}
G-Code:      {"print":  {"command": "gcode_line", "param": "M140 S60\n"}}
AMS laden:   {"print":  {"command": "ams_change_filament", "ams_id": 0, "slot_id": 2, "target": 2, ...}}
```

### Kamera (P1/A1-Serie)

```
TLS-Verbindung zu <Drucker-IP>:6000
Auth-Paket (80 Byte): uint32 LE 0x40, 0x3000, 0, 0 | "bblp" (32 Byte) | Access Code (32 Byte)
Danach Frames: 16 Byte Header (uint32 LE Länge) + JPEG (FF D8 … FF D9)
```

Das Modul holt genau ein Bild in einem eigenen Prozess (`BlockingCall`), damit FHEM nicht blockiert.

### Cloud-Login (nur für den Access Code)

```
POST https://api.bambulab.com/v1/user-service/user/login
  → accessToken | loginType "verifyCode" (E-Mail-Code) | loginType "tfa" (2FA)
GET  https://api.bambulab.com/v1/iot-service/api/user/bind
  Header "Authorization: Bearer <token>"
  → devices[]: dev_id (Seriennummer), dev_access_code, ...
```

---

## Lizenz

GPL v2 – siehe [LICENSE](LICENSE)

## Autor

Markus Eckert · [github.com/eckonator](https://github.com/eckonator)

---

## Verwandte Module / Links

- [FHEM-Plenticore](https://github.com/eckonator/FHEM-Plenticore) – FHEM-Modul für den Kostal Plenticore Wechselrichter
- [ha-bambulab](https://github.com/greghesp/ha-bambulab) – Home-Assistant-Integration (Grundlage der Protokoll-Analyse)
- [Bambu Lab Wiki](https://wiki.bambulab.com/) – HMS-Fehlercodes und Drucker-Dokumentation
