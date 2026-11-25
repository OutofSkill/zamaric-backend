# zamaric-database

Datenbank-Repo von Zamaric: das Schema von Supabase als SQL-Migrationen und das alte Python-Backend (Legacy), das früher die Inhalte an die App ausgeliefert hat.

Verwandte Repos:

- `zamaric`: Flutter-App für Bläserensembles, liest aus Supabase
- `zamaric-toolchain`: Upload-Tool und Entwicklerseite auf dem Pi, mit gemeinsamem Python-Code

---

## Inhalt

1. [TODO](#todo)
2. [Aufbau](#aufbau)
3. [Supabase](#supabase)
4. [Storage-Worker (Cloudflare R2)](#storage-worker-cloudflare-r2)
5. [Altes Backend (Legacy)](#altes-backend-legacy)

---

## TODO

### Backend

- Accounts und Analytics in Supabase umsetzen
- Skript für DB Backup machen (evtl. für Song DB oder auch User)

### Tests

- Backend mit pytest: parse_atrributes in noten_watcher.py/playback_watcher.py + Buchstaben-TXT-Parsing (rote Tests beweisen erst die Audit-Bugs B1-B3, dann fixen bis grün)
- Entwicklerseite, SQL (gegen lokales Postgres/PGlite mit allen Migrationen): `integrity_report()` je `check_name` ein Fall, der anschlägt, und einer, der nicht anschlägt (u. a. Buchstabe genau am Ende ist ok, wartender Song ohne Playback meldet nichts); `send_ntfy` schreibt eine Zeile in `notification`

---

## Aufbau

| Teil | Ordner | Stand |
|---|---|---|
| Supabase | `supabase/` | Neues Backend: Datenbank, Dateien, Accounts |
| Storage-Worker | `storage-worker/` | Cloudflare Worker vor den R2-Buckets. Liefert der App die Dateien aus |
| Altes Backend | `legacy/` | FastAPI, Watcher und SQLite auf dem Pi. Abgeschaltet, die App nutzt es nicht mehr |

```
supabase/migrations/      Schema von Supabase als SQL
storage-worker/           Cloudflare Worker für die Dateien in R2
legacy/                   altes Backend
venv/                     Python-Umgebung (nicht im Repo)
```

---

## Supabase

### Projekt

- Free-Plan, Region `eu-west-3` (Paris).
- **Buckets** `audio` und `sheet_music` in Supabase Storage: gelöscht. Seit `20261115180000_r2_dev_checks` gibt es keine Policies mehr auf `storage.objects`. Die Dateien liegen in Cloudflare R2 (siehe [Storage-Worker](#storage-worker-cloudflare-r2)):
  - `audio` (`audio/mpeg`): Playbacks und Einzähler
  - `sheet_music` (`application/pdf`): Noten
  - Dateien heißen `<uuid>.mp3` bzw. `<uuid>.pdf`.
- **Vault-Secret `ntfy_topic`:** Topic für die Benachrichtigung bei neuen und geänderten Songs. Fehlt es, schlägt jedes Anlegen und Ändern eines Songs fehl (außer wenn sich gar nichts ändert).
- **Extensions:** `moddatetime` (pflegt `updated_at`), `pg_cron` (wartende Änderungen übernehmen), `pg_net` (ntfy).
- **Admin:** Der Account des Geschäftspartners steht in `admin`. Phil arbeitet direkt im Dashboard. Die Entwicklerseite meldet sich mit einem Admin-Account an (`ADMIN_EMAIL` in ihrer `.env`). Ihr Board liegt nicht in Supabase, sondern auf dem Pi (siehe README von `zamaric-toolchain` → „Entwicklerseite“).

### Migrationen

Das Schema steht als SQL in `supabase/migrations/`. Jede Migration wird einmal im SQL-Editor des Dashboards ausgeführt, in der Reihenfolge der Dateinamen.

| Migration | Inhalt |
|---|---|
| `20261009000000_initial_schema` | Grundschema, `profiles` mit Trigger für neue Accounts, Leserechte |
| `20261009190000_add_admin` | Tabelle `admin`, `private.is_admin()`, Schreibrechte für Admins |
| `20261009223000_count_in_song_and_category_position` | Einzähler gehören zu einem Song, `category.position` |
| `20261016220000_song_approval` | Freigabe: `created_at`, `approved_at`, Cron-Job, ntfy, Admins dürfen nur noch hinzufügen |
| `20261017120000_song_unique_name_per_category` | Songname einmalig pro Kategorie |
| `20261018120000_letter_unique_position` | Buchstaben einmalig pro Stelle statt pro Name |
| `20261018130000_playback_type_normal` | `playback.type` nie leer, Standard `Normal`, einmalig pro Song |
| `20261018140000_song_release_at` | Geplanter Freigabetag `release_at` |
| `20261018150000_unique_case_insensitive` | Alle Namen einmalig ohne Rücksicht auf Groß-/Kleinschreibung |
| `20261020120000_part` | Stimmen (`part`) statt Instrumenten an den Noten, View `instrument_part` |
| `20261026120000_import_song` | `import_song()` für das Upload-Tool, Regeln für Namen und Längen an den Tabellen |
| `20261028120000_app_read_files` | Angemeldete lesen Dateien freigegebener Songs aus den Buckets, `private.file_is_approved()` |
| `20261101120000_song_publisher` | Verlag und Link zu den Verlagsnoten (`publisher_name`, `publisher_url`), `import_song()` übernimmt beide |
| `20261101130000_song_update` | Songs ändern: `release_at` als einziger Freigabe-Zeitpunkt (`approved_at` und der Cron-Job `approve_pending_songs` entfallen), wartende Änderungen als Zeilen (`replaces_id`, `release_at`), Prüfsummen (`sha256`), `update_song()`, `set_file_sha256()`, `unused_files()`, Cron-Job `apply_song_changes` |
| `20261102120000_content_version` | `content_version()`: md5-Fingerabdruck über alle Zeilen, die der Account sehen darf (`security invoker`, die Lese-Policies gelten). Die App lädt die Tabellen nur, wenn er sich ändert |
| `20261106120000_dev_site` | Entwicklerseite: `notification` mit `send_ntfy()` als einziger Quelle, `notification_feed()`, Prüf- und Übersichtsfunktionen (`integrity_report()`, `missing_files()`, `storage_usage()`, `largest_files()`, `pending_releases()`, `cron_runs()`) |
| `20261106180000_integrity_tuning` | `integrity_report()`: „Song ohne Noten“ entfällt, doppelte Noten nur noch bei mehreren doppelten Dateien in einem Song oder derselben Datei in verschiedenen Songs |
| `20261115120000_r2_storage` | Dateien in Cloudflare R2: `is_admin()` für den Storage-Worker, `unused_files(files)` prüft eine Dateiliste aus R2 statt `storage.objects` |
| `20261115180000_r2_dev_checks` | Prüfungen der Entwicklerseite mit Dateiliste aus R2 (`integrity_report(files)` mit neuen Prüfungen `file_unknown` und `file_empty`, `missing_files(files)`, `storage_usage(files)`, `largest_files(files, max_rows)`), alte Fassungen ohne Liste und `unused_files()` entfernt, alle Policies auf `storage.objects` entfernt |
| `20261117120000_release_hold_guard` | Freigabesperre abgesichert: Admins dürfen über die API keine Zeilen mit `replaces_id` oder `release_at` anlegen und Buchstaben nur mit einem Einzähler desselben Songs (`count_in_matches_playback`). `apply_song_changes` sperrt den Song, übernimmt nur fällige Zeilen und ersetzt nur sichtbare Zeilen desselben Songs, sonst `replaces_other_song` |
| `20261118120000_release_hold_content` | Keine direkten Admin-Inserts mehr: alle INSERT-Policies auf Songs und Inhalte entfernt, `import_song` läuft als Besitzer und prüft selbst auf Admin, `count_in_matches_playback` entfernt. `update_song` schiebt bei einem wartenden Song die Freigabe auf frühestens 24 Stunden nach der Änderung. `file_is_referenced(bucket_name, file_name)` für den Storage-Worker |
| `20261123120000_backend_hardening` | Pfade nur noch als `<uuid>.mp3` bzw. `<uuid>.pdf`, ungenutzte Hilfsfunktionen (`file_is_approved`, `song_is_pending`, `playback_is_pending`) entfernt, `file_is_unused`, `is_clean_name` und `release_time` nicht mehr für `authenticated` aufrufbar, keine Schreibrechte mehr für `anon`/`authenticated` auf allen Tabellen außer `profiles` und `user_instrument` (dort nur noch, was die Policies erlauben), `file_is_referenced` wirft bei unbekanntem Bucket `unknown_bucket` |
| `20261123130000_hardening_followup` | `update_song` schreibt Verlag und Link nur bei einer Änderung und meldet auch reine Verlag/Link-Änderungen und verworfene wartende Änderungen per ntfy; Freigabe-Frist und `notification.sent_at` mit `clock_timestamp()`; `is_clean_name` sperrt auch Zeilen- und Absatztrenner (U+2028/U+2029); keine Schreibrechte mehr für `anon`/`authenticated` auf `instrument_part` und den Sequenzen, auch nicht für künftige Tabellen und Sequenzen (`alter default privileges`) |
| `20261123140000_content_checks` | `integrity_report(files)` mit neuen Prüfungen `song_without_content`, `duplicate_name_normalized`, `name_not_normalized`, `whitespace_in_name`, `default_level_missing`; `content_snapshot()` für die Inhaltsprüfung der Entwicklerseite |

### Datenmodell

```mermaid
erDiagram
    category ||--o{ song : ""
    song ||--o{ playback : ""
    song ||--o{ count_in : ""
    song ||--o{ sheet_music : ""
    playback ||--o{ letter : ""
    count_in ||--o{ letter : ""
    playback ||--o{ display_playback : ""
    instrument ||--o{ display_playback : ""
    part ||--o{ sheet_music : ""
    level ||--o{ sheet_music : ""
    part ||--o{ part_instrument : ""
    instrument ||--o{ part_instrument : ""
    profiles ||--o| admin : ""
    profiles ||--o{ user_instrument : ""
    instrument ||--o{ user_instrument : ""
```

Alle IDs außer bei Accounts sind `bigint` (Identity). Jede Tabelle mit `updated_at` aktualisiert die Spalte bei jeder Änderung selbst (`moddatetime`). „Einmalig“ heißt immer: ohne Rücksicht auf Groß-/Kleinschreibung (`unique`-Index auf `lower(...)`).

#### Inhalte

**`category`**: Kategorie, z. B. „Grande Fanfare“

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | bigint | |
| `name` | text | einmalig |
| `position` | integer | Reihenfolge in der App, nicht einmalig |
| `updated_at` | timestamptz | |

**`song`**

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | bigint | |
| `name` | text | saubere Schreibweise (siehe unten), einmalig pro Kategorie |
| `category_id` | → `category` | |
| `created_at` | timestamptz | Upload-Zeitpunkt, setzt der Trigger beim Anlegen auf jetzt. Nur zur Info |
| `release_at` | timestamptz | ab wann der Song in der App sichtbar ist. Beim Anlegen rechnet der Trigger ihn aus dem mitgeschickten Wunschtag (oder `null`) aus, siehe [Freigabe](#freigabe-und-benachrichtigung) |
| `publisher_name` | text | Verlag der Noten, `null` = keine Angabe. Saubere Schreibweise |
| `publisher_url` | text | Link zu den Verlagsnoten, `null` = keine Angabe. Höchstens 2000 Zeichen, passt auf `^https://([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z][A-Za-z0-9-]*[A-Za-z0-9]([/?#][!-~]*)?$`: nur https, eine Domain (keine IP, kein Port, kein `name@` davor), danach nur sichtbare ASCII-Zeichen |
| `updated_at` | timestamptz | |

**`playback`**

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | bigint | |
| `song_id` | → `song` | |
| `type` | text | Anzeigename der Variante, Standard `Normal`, saubere Schreibweise, einmalig pro Song |
| `duration_ms` | integer | > 0 |
| `path` | text | Dateiname im Bucket `audio` (`<uuid>.mp3`), einmalig. `null` nur bei einer wartenden Änderung, die die MP3 behält |
| `instrument_mode` | text | `all`, `only` oder `except` (siehe `display_playback`) |
| `sha256`, `replaces_id`, `release_at` | | siehe [Änderungen](#änderungen) |
| `updated_at` | timestamptz | |

**`count_in`**: Einzähler. Mehrere Playbacks eines Songs können denselben benutzen.

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | bigint | |
| `song_id` | → `song` | wird mit dem Song gelöscht |
| `name` | text | z. B. `4-4`, saubere Schreibweise, einmalig pro Song |
| `path` | text | Dateiname im Bucket `audio` (`<uuid>.mp3`), einmalig |
| `duration_ms` | integer | > 0 |
| `sha256`, `replaces_id`, `release_at` | | siehe [Änderungen](#änderungen) |
| `updated_at` | timestamptz | |

**`letter`**: Probenbuchstabe eines Playbacks

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | bigint | |
| `playback_id` | → `playback` | wird mit dem Playback gelöscht |
| `name` | text | `A`–`Z`, Zahl, `D.S.`, `D.C.` oder `Coda`. Darf sich wiederholen (nach `D.S.`/`D.C.`) |
| `position_ms` | integer | ≥ 0, einmalig pro Playback |
| `count_in_id` | → `count_in` | |
| `updated_at` | timestamptz | |

**`display_playback`**: wem ein Playback angezeigt wird. Bei `instrument_mode` = `all` sehen es alle und es gibt keine Zeilen. Bei `only` sehen es nur die eingetragenen Instrumente, bei `except` alle außer ihnen.

| Spalte | Typ | Regeln |
|---|---|---|
| `playback_id` | → `playback` | wird mit dem Playback gelöscht |
| `instrument_id` | → `instrument` | |

Schlüssel: (`instrument_id`, `playback_id`).

**`sheet_music`**: Noten

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | bigint | |
| `song_id` | → `song` | |
| `part_id` | → `part` | |
| `level_id` | → `level` | |
| `path` | text | Dateiname im Bucket `sheet_music` (`<uuid>.pdf`), einmalig |
| `sha256`, `replaces_id`, `release_at` | | siehe [Änderungen](#änderungen) |
| `updated_at` | timestamptz | |

Einmalig: (`song_id`, `part_id`, `level_id`).

#### Änderungen

Eine Änderung an einem bestehenden Song steht als normale Zeile in `count_in`, `playback` oder `sheet_music`. Diese drei Tabellen haben dafür:

| Spalte | Typ | Regeln |
|---|---|---|
| `sha256` | text | Prüfsumme der Datei (64 Hex-Zeichen). Bei Dateien von vor `song_update` leer, bis Container 2 sie nachträgt |
| `replaces_id` | → dieselbe Tabelle | die Zeile, die diese wartende Zeile ersetzt. `null` = ganz neue Datei. Höchstens eine wartende Zeile pro Zeile, wird mit ihr gelöscht |
| `release_at` | timestamptz | `null` = normale Zeile. Gesetzt = wartende Änderung, sichtbar ab diesem Zeitpunkt |

- Die App sieht nur Zeilen mit `release_at is null`. Die Einmaligkeits-Regeln (Zusatz, Einzählername, Stimme + Level) gelten getrennt für sichtbare und für wartende Zeilen.
- Pro Song wartet höchstens eine Änderung. Ein neuer Upload löscht die wartende samt ihren Buchstaben und Sichtbarkeiten.
- **Übernehmen** (`private.apply_song_changes(song_id)`): Eine Zeile mit `replaces_id` wird in die alte Zeile kopiert (Datei, Prüfsumme, Länge, Schreibweise, Buchstaben, Sichtbarkeit), dann gelöscht. So bleibt die ID gleich, und Notizen, Downloads und „Zuletzt gespielt“ in der App bleiben erhalten. Eine Zeile ohne `replaces_id` bekommt `release_at = null` und ist damit sichtbar.
- Der Cron-Job `apply_song_changes` läuft stündlich und übernimmt jede Änderung, deren `release_at` erreicht ist (`private.apply_due_song_changes()`). Ein Fehler bei einem Song hält die anderen nicht auf und steht als Warnung im Postgres-Log.

#### Instrumente und Stimmen

**`instrument`**: Instrument, das man in der App wählen kann

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | bigint | |
| `name` | text | z. B. `Trompete` |
| `transposition` | text | z. B. `B`, leer, wenn es keine gibt (`DrumSet`) |
| `updated_at` | timestamptz | |

Einmalig: (`name`, `transposition`). Ein neues Instrument legt per Trigger die gleichnamige Stimme an und ordnet sie ihm zu.

**`part`**: Stimme, für die es Noten gibt, z. B. `Trompete in B` oder `DrumSet Hi-Hat`

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | bigint | |
| `name` | text | |
| `transposition` | text | |
| `for_whole_transposition` | boolean | `true`: Alle Instrumente dieser Stimmung sehen die Stimme, z. B. `in B Stimmung` |
| `updated_at` | timestamptz | |

Einmalig: (`name`, `transposition`).

**`part_instrument`**: feste Zuordnung, welches Instrument welche Stimme sieht. Schlüssel: (`part_id`, `instrument_id`), beide werden mitgelöscht.

**View `instrument_part`**: alle Zuordnungen zusammen, also `part_instrument` plus jede Stimme mit `for_whole_transposition` für alle Instrumente derselben Stimmung. Das Upload-Tool zeigt damit, wer welche Noten sieht.

**`level`**: Schwierigkeitsgrad, z. B. `Normal`, `Anfänger`, `Leicht`

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | bigint | |
| `name` | text | einmalig. `Normal` muss es geben |
| `updated_at` | timestamptz | |

#### Accounts

**`profiles`**: ein Eintrag pro Account, legt der Trigger `handle_new_user` bei der Registrierung an

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | uuid | → `auth.users`, wird mit dem Account gelöscht |
| `updated_at` | timestamptz | |

**`user_instrument`**: welche Instrumente ein Nutzer spielt. Schlüssel: (`user_id` → `profiles`, `instrument_id` → `instrument`).

**`admin`**: Accounts, die Songs hochladen dürfen. Nur `id` → `profiles`.

#### Entwicklerseite

Gehört nicht zu den Inhalten der App, `content_version()` und der Sync lesen sie nicht. Das Board der Entwicklerseite liegt nicht hier, sondern in einer SQLite-Datei auf dem Pi (siehe README von `zamaric-toolchain` → „Entwicklerseite“ → „Board (SQLite)“).

**`notification`**: jede Nachricht an ntfy, geschrieben nur von `private.send_ntfy()`

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | bigint | |
| `title`, `message` | text | wie an ntfy geschickt |
| `request_id` | bigint | ID von `net.http_post`, zeigt für ein paar Stunden auf `net._http_response` |
| `sent_at` | timestamptz | |

#### Saubere Schreibweise

`private.is_clean_name()` prüft `song.name`, `song.publisher_name`, `playback.type` und `count_in.name`: nicht leer, höchstens 100 Zeichen, kein Leerzeichen am Anfang oder Ende, keine Steuer- oder Formatzeichen (Unicode `Cc`/`Cf`) und keine Zeilen- oder Absatztrenner (U+2028/U+2029). Die Regel hängt an den Tabellen und gilt deshalb auch für Einträge im SQL-Editor.

### Rechte (RLS)

RLS ist auf jeder Tabelle an. Ohne Anmeldung (`anon`) sieht man nichts.

| Was | Angemeldete | Admins |
|---|---|---|
| `category`, `level`, `instrument`, `part`, `part_instrument` | lesen | lesen |
| `song` und alles, was dazugehört | nur freigegebene lesen, ohne wartende Änderungen | alles lesen, neue Songs nur über `import_song()`, Änderungen nur über `update_song()` |
| `profiles` | eigenes lesen und ändern | wie Angemeldete |
| `user_instrument` | eigene lesen, hinzufügen, entfernen | wie Angemeldete |
| `admin` | nichts | nichts |
| `notification` | nichts | lesen |
| Dateien in R2 (über den Storage-Worker) | jede Datei lesen | lesen, hochladen, auflisten, unbenutzte Dateien löschen |

- Ändern oder Löschen von Inhalten darf niemand direkt über die API. `anon` und `authenticated` haben auf allen Tabellen außer `profiles` und `user_instrument` nur Leserechte. Schreiben dürfen sie nur, was die Policies erlauben: das eigene Profil ändern (`profiles`), eigene Instrumente hinzufügen und entfernen (`user_instrument`). Auf der View `instrument_part` haben sie nur Leserechte, auf den Sequenzen gar keine. Neue Tabellen, die `postgres` in `public` anlegt, bekommen für `anon` und `authenticated` nur Leserechte, neue Sequenzen gar keine (`alter default privileges` in `20261123130000_hardening_followup`). Admins ändern Songs nur über `update_song()`, die selbst prüft, was erlaubt ist. Alles andere macht Phil im Dashboard oder SQL-Editor, Dateien in R2 nur über den Storage-Worker.
- **Unbenutzte Dateien** (`private.file_is_unused()`): keine Zeile zeigt auf sie (auch keine wartende), der Name hat die Form `<uuid>.mp3` / `<uuid>.pdf`, und sie ist älter als eine Stunde. Nur solche Dateien dürfen Admins löschen. So erwischt das Aufräumen nie eine Datei, die gerade erst hochgeladen wird.
- Kategorien, Level, Instrumente und Stimmen pflegt nur Phil.
- Hilfsfunktionen liegen im Schema `private` und sind nicht über die API aufrufbar: `is_admin()`, `is_clean_name()`, `song_is_approved()`, `playback_is_approved()`, `file_is_unused()`, `release_time()`, `send_ntfy()`, `apply_song_changes()`, `apply_due_song_changes()`, `file_rows()` (alle Datei-Zeilen mit Bucket, für die Prüfungen der Entwicklerseite).

### Freigabe und Benachrichtigung

1. Beim Anlegen setzt der Trigger `song_prepare_new` `created_at` auf jetzt und rechnet `release_at` mit `private.release_time()` aus: der erste Zeitpunkt um 4 Uhr (Europe/Berlin), der mindestens 24 Stunden nach dem Upload und nicht vor dem Wunschtag liegt.
2. Ab `release_at` ist der Song in der App sichtbar. Dafür läuft kein Job, die Leserechte vergleichen nur mit der aktuellen Zeit.
3. Der Trigger `song_notify_new` schickt über `pg_net` eine Nachricht an ntfy.sh: Song, Kategorie, Upload-Zeitpunkt und Freigabe. `pg_net` sendet erst nach dem Commit, scheitert das Anlegen, geht also nichts raus. `private.send_ntfy()` schreibt jede Nachricht zusätzlich mit der `request_id` von `pg_net` in `notification` (scheitert das Anlegen, verschwindet auch diese Zeile). Das Topic steht nur im Vault, ntfy.sh selbst hebt Nachrichten nur 12 Stunden auf.
4. Änderungen an einem freigegebenen Song warten genauso (gleiche Regel, eigenes `release_at` an den Zeilen) und übernimmt der Cron-Job `apply_song_changes`. Wartet der Song selbst noch, gelten Änderungen sofort, seine Freigabe rückt aber auf frühestens 24 Stunden nach der Änderung (wieder um 4 Uhr). Verlag und Link gelten immer sofort.

**Früher freigeben** (im SQL-Editor):

Vor dem Prüfen die Zeit notieren (`select now();`) und unten als `geprüft um` einsetzen. Gab es ab einer Minute vor dieser Zeit irgendeine Nachricht in `notification`, bricht der Block ab und gibt nichts frei. `sent_at` ist der Zeitpunkt, zu dem die Nachricht geschrieben wurde (`clock_timestamp()`). Die Minute Puffer fängt Änderungen ab, deren Nachricht beim Notieren schon geschrieben, aber noch nicht committet war. Dann die neuen Nachrichten ansehen und neu prüfen. So werden nie Inhalte (Noten, Playbacks, Einzähler) freigegeben, die sich nach dem Prüfen noch geändert haben. Verlag und Link gelten sofort, auch dafür kommt eine Nachricht.

```sql
-- neuer Song (Song-ID zweimal einsetzen)
do $$
begin
    perform 1 from song where id = … for update;
    if exists (select 1 from notification where sent_at > 'geprüft um'::timestamptz - interval '1 minute') then
        raise exception 'Seit dem Prüfen gibt es neue Nachrichten';
    end if;
    update song set release_at = now() where id = …;
end $$;
-- wartende Änderung an einem Song (Song-ID fünfmal einsetzen)
do $$
begin
    perform 1 from song where id = … for update;
    if exists (select 1 from notification where sent_at > 'geprüft um'::timestamptz - interval '1 minute') then
        raise exception 'Seit dem Prüfen gibt es neue Nachrichten';
    end if;
    update count_in set release_at = now() where song_id = … and release_at is not null;
    update playback set release_at = now() where song_id = … and release_at is not null;
    update sheet_music set release_at = now() where song_id = … and release_at is not null;
    perform private.apply_song_changes(…);
end $$;
```

### `import_song`

`public.import_song(payload jsonb) returns bigint` legt einen ganzen Song in einer Transaktion an. Das Upload-Tool ruft sie auf, das Manifest steht in der README von `zamaric-toolchain` unter „POST /api/upload“.

- `security definer`: läuft als Besitzer, weil Admins über RLS nichts mehr direkt einfügen dürfen. Prüft deshalb selbst, dass ein Admin aufruft (sonst `forbidden`). Ausführen darf sie nur `authenticated`.
- `payload` ist das Manifest, `path` jeweils der Dateiname im Bucket. Der Bucket ergibt sich aus der Tabelle: `playback` und `count_in` → `audio`, `sheet_music` → `sheet_music`.
- Legt Song, Einzähler, Playbacks, Buchstaben, Playback-Instrumente und Noten an und gibt die ID des Songs zurück. Bei einem Fehler wird nichts eingetragen.
- Löst `letters[].count_in` über den Namen innerhalb desselben Songs auf. Ein Buchstabe kann also nie auf den Einzähler eines anderen Songs zeigen.
- Fehler als Meldung, die genaue Ursache steht im Detail (nur fürs Log, nie für den Browser):
  - `song_exists`: Den Song gibt es in der Kategorie schon.
  - `invalid_manifest`: falsche Form, weder Playbacks noch Noten, Buchstaben nicht streng aufsteigend oder hinter der Länge, Einzähler fehlt, `instrument_ids` passen nicht zu `instrument_mode` oder sind doppelt, oder eine Regel der Tabellen ist verletzt.
  - `forbidden`: Der Aufrufer ist kein Admin.
- Speichert die Prüfsumme jeder Datei (`sha256`), die Container 2 selbst rechnet.

> Im SQL-Editor wirft sie `forbidden`, weil dort kein Admin angemeldet ist.

### `update_song`

`public.update_song(payload jsonb) returns timestamptz` legt eine Änderung an einem bestehenden Song an und gibt zurück, ab wann sie sichtbar ist. Das Manifest steht in der README von `zamaric-toolchain` unter „POST /api/update“.

- `security definer`: läuft als Besitzer, weil Admins über RLS keine Zeilen hinzufügen dürfen. Prüft deshalb selbst, dass ein Admin aufruft (sonst `forbidden`).
- Setzt Verlag und Link sofort, wenn sie sich ändern (sonst schreibt `update_song` Verlag und Link nicht, `updated_at` ändert sich durch Verlag und Link allein also nicht), löscht eine schon wartende Änderung und legt die neuen und geänderten Einträge als wartende Zeilen an. Zugeordnet wird wie bei den Einmaligkeits-Regeln: Noten über Stimme + Level, Playbacks über den Zusatz, Einzähler über den Namen. Gibt es eine sichtbare Zeile dazu, zeigt `replaces_id` auf sie.
- Ein Playback ohne `path` behält seine MP3 (nur Buchstaben, Sichtbarkeit oder Schreibweise ändern sich). Länge und Prüfsumme kommen dann aus der alten Zeile.
- Buchstaben verweisen erst auf einen Einzähler aus dieser Änderung, sonst auf einen sichtbaren.
- Wartet der Song noch auf seine erste Freigabe, übernimmt sie die Änderung sofort, schiebt die Freigabe des Songs auf den ersten 4-Uhr-Termin mindestens 24 Stunden später (ein späterer Termin bleibt) und gibt die neue Freigabe zurück. So kann nichts kurz vor der Veröffentlichung unbemerkt dazukommen.
- Schickt eine ntfy-Nachricht pro Aufruf mit der Zahl der neuen oder geänderten Noten, Playbacks und Einzähler und, falls geändert, dem neuen Verlag und Link. Ändern sich nur Verlag oder Link oder wird eine wartende Änderung ohne Ersatz verworfen, kommt eine eigene Nachricht („Verlag oder Link geändert“ bzw. „Wartende Änderung verworfen“; bei beidem zusammen „Wartende Änderung verworfen“ mit Verlag und Link im Text). Ändert sich gar nichts, kommt keine.
- Fehler: `forbidden`, `invalid_manifest` (falsche Form, Song fehlt, Playback ohne `path` ohne Vorlage, Buchstaben nicht streng aufsteigend oder hinter der Länge, Einzähler fehlt, `instrument_ids` passen nicht zu `instrument_mode` oder sind doppelt, Regel der Tabellen verletzt).

**`set_file_sha256(kind, row_id, hash)`**: trägt die Prüfsumme einer alten Datei nach (`kind` = `count_in`, `playback` oder `sheet_music`). Nur für Admins, überschreibt nie eine vorhandene.

**`unused_files(files)`**: Aus einer Dateiliste von R2 (`[{"bucket", "name", "uploaded_at"}]`, wie sie `GET /list/<bucket>` des Storage-Workers liefert) die Dateien (`bucket`, `name`), die als unbenutzt gelöscht werden dürfen (siehe [Rechte](#rechte-rls)). Für Nicht-Admins leer.

**`file_is_referenced(bucket_name, file_name)`**: `true`, wenn irgendeine Zeile (sichtbar oder wartend) auf die Datei zeigt (`audio`: `playback` und `count_in`, `sheet_music`: `sheet_music`). Der Storage-Worker fragt das vor und nach dem Speichern jeder Datei, damit niemand eine Datei erst nach der Freigabe hochladen kann. Nur für Admins (sonst `forbidden`), bei einem anderen Bucket `unknown_bucket`.

### Funktionen der Entwicklerseite

Aus `20261106120000_dev_site`, die Prüfungen auf Dateien in der Fassung aus `20261115180000_r2_dev_checks`, `integrity_report(files)` und `content_snapshot()` in der Fassung aus `20261123140000_content_checks`, aufgerufen von Container 2 der Entwicklerseite (siehe README von `zamaric-toolchain` → „Entwicklerseite“). Ausführen darf sie nur `authenticated`, jede prüft zuerst `private.is_admin()` und wirft sonst `forbidden`. Sie lesen nur und laufen als Besitzer (`security definer`, `search_path ''`). `files` ist die Dateiliste aus R2 im Format von `GET /list/<bucket>` des Storage-Workers (`[{"bucket", "name", "bytes", "uploaded_at"}]`). Gelöscht wird in R2 nie per SQL, nur über den Storage-Worker.

| Funktion | Gibt zurück |
|---|---|
| `notification_feed(max_rows = 200)` | Nachrichten, neueste zuerst, mit `status_code` aus `net._http_response` (null, solange keine Antwort da ist oder nach 6 Stunden). Höchstens 1000 |
| `integrity_report(files)` | Funde (`check_name`, `severity`, `table_name`, `row_id`, `song_id`, `song_name`, `detail`), Liste im README von `zamaric-toolchain` → „Bereiche der Website“ |
| `missing_files(files)` | Zeilen, deren Datei in R2 fehlt. Wartende Playbacks ohne eigene MP3 zählen nicht |
| `storage_usage(files)` | je Bucket Zahl und Größe der Dateien in R2 |
| `largest_files(files, max_rows = 20)` | größte Dateien in R2 mit Tabelle und Song der Zeile, die auf sie zeigt (null = unbenutzt). Höchstens 200 |
| `pending_releases()` | wartende neue Songs und Songs mit wartenden Änderungen, mit Zahl der Einzähler, Playbacks und Noten (bei neuen Songs alle, sonst nur die wartenden) |
| `cron_runs(max_rows = 50)` | letzte Läufe aller Cron-Jobs aus `cron.job_run_details`. Höchstens 500 |
| `content_snapshot()` | ein JSON aus einem Stand: Kategorien, Level, Instrumente, Stimmen, `instrument_parts` und alle Songs mit Einzählern, Playbacks (mit `instrument_ids` und Buchstaben) und Noten, jeweils mit `release_at` und `replaces_id`, ohne Pfade und Prüfsummen. Für die Inhaltsprüfung der Entwicklerseite (`20261123140000_content_checks`): Container 2 reicht das JSON über `GET /api/content` unverändert durch, ausgewertet wird im Browser (`content_checks.js`) |

---

## Storage-Worker (Cloudflare R2)

Die Dateien ziehen von Supabase Storage (Free-Plan: 1 GB) nach Cloudflare R2 (Gratis-Rahmen: 10 GB, Datenverkehr frei). Davor steht ein Cloudflare Worker in `storage-worker/`, weil R2 die Supabase-Anmeldung nicht kennt.

### Buckets

Beide liegen in der EU-Jurisdiktion, sind privat (kein `r2.dev`, keine eigene Domain) und haben kein Object Lock. Die Pfade sind dieselben wie in den Datenbank-Zeilen.

| Supabase | R2 | Binding im Worker |
|---|---|---|
| `audio` | `audio` | `AUDIO` |
| `sheet_music` | `sheet-music` (R2 erlaubt keine Unterstriche) | `SHEET_MUSIC` |

Kopiert wurde am 12.11.2026 mit `rclone copy`, geprüft mit `rclone check`: 306 Dateien in `audio`, 1306 in `sheet-music`, ohne Unterschiede.

### Endpunkte

Der Bucket-Name in der Adresse ist der von Supabase (`audio`, `sheet_music`), damit die App ihre Pfade unverändert nutzen kann.

| Anfrage | Was passiert |
|---|---|
| `GET` / `HEAD /<bucket>/<pfad>` | Liefert die Datei, mit `Range` (Teilabrufe fürs Streamen, Antwort `206`, ungültiger Bereich `416`), bei `GET` `If-None-Match`/`If-Modified-Since` (`304`) und `If-Match`/`If-Unmodified-Since` (`412`, nicht zwischenspeicherbar). `HEAD` wertet keine Bedingungen aus. Dateiantworten tragen `X-Content-Type-Options: nosniff`. Scheitert R2 ohne `Range`, kommt `502`. Erlaubt mit gültigem Supabase-Login im Header `Authorization: Bearer <token>` oder mit gültiger Signatur (`?expires=…&signature=…`) |
| `POST /sign` | Body `{"bucket": "audio", "paths": ["…"], "expiresIn": 43200}`. Nur mit gültigem Login. Gibt `{"urls": [{"path", "url", "expiresAt"}]}` zurück. Höchstens 100 Pfade mit je höchstens 512 Zeichen (ohne einzelne Surrogat-Zeichen, sonst `400`), höchstens 12 Stunden gültig. Ein Body über 64 KB wird nicht vollständig gelesen (`413`) |
| `PUT /<bucket>/<name>` | Nur für Admins. Lädt eine Datei hoch, Name `<uuid>.mp3` in `audio` bzw. `<uuid>.pdf` in `sheet_music`, sonst `400` (noch vor der Login-Prüfung). Den Content-Type setzt der Worker. Antwortet `201` mit `{"name", "bytes"}`, `409`, wenn die Datei schon existiert (nie überschreiben, auch nicht bei gleichzeitigen Uploads, weil R2 nur schreibt, wenn der Name noch frei ist) oder schon eine Zeile auf den Namen zeigt (`file_is_referenced`, so lassen sich Dateien nicht nach der Freigabe nachreichen). Die Prüfung läuft vor und nach dem Speichern: zeigt danach eine Zeile auf den Namen, löscht der Worker die Datei wieder (`409`). Speichern und Prüfung danach laufen zusammen über `waitUntil` und werden deshalb auch zu Ende geführt, wenn der Client die Verbindung trennt, sobald die Datei vollständig angekommen ist (innerhalb des Zeitlimits, das Cloudflare `waitUntil` nach einem Abbruch lässt; die Datenbank-Aufrufe brechen vorher nach 10 Sekunden ab und löschen die Datei dann). Scheitert das Löschen, versucht der Worker es ein zweites Mal. `502`, wenn die Datenbank nicht antwortet (nach dem Speichern wird die Datei dann ebenfalls gelöscht), `411` ohne `Content-Length` oder bei leerer Datei. Pflicht ist der Header `X-Content-SHA256` mit der SHA-256 der Datei (64 Hex-Zeichen, sonst `400`). R2 prüft sie beim Speichern und lehnt eine abweichende Datei ab (`502`). Höchstens 100 MB pro Datei (Grenze von Cloudflare, darüber `413`, bevor der Worker läuft) |
| `POST /delete` | Nur für Admins. Body `{"bucket": "audio", "names": ["…"]}`, höchstens 64 KB (sonst `413`), höchstens 100 Namen mit je höchstens 512 Zeichen. Löscht nur, was `unused_files(files)` mit der Upload-Zeit aus R2 als unbenutzt meldet. Gibt `{"deleted": ["…"]}` zurück |
| `GET /list/<bucket>` | Nur für Admins. Gibt `{"files": [{"bucket", "name", "bytes", "uploaded_at"}]}` mit allen Dateien des Buckets zurück, im Format, das `unused_files(files)` erwartet |
| `GET` / `HEAD /health` | Antwortet `200` mit `{"ok": true}`, ohne Login und ohne Zugriff auf R2. Die App prüft damit, ob der Worker erreichbar ist (jede Antwort unter `500` zählt als erreichbar, deshalb geht auch ein älterer Worker ohne `/health`, der `404` liefert) |
| `GET /health/storage` | Fragt R2 nach einer festen Datei, die es nicht gibt (`head` auf `health-check` in `audio`), und antwortet `200` mit `{"ok": true}`, sobald R2 geantwortet hat, sonst `502`. Ohne Login, gibt nichts über die Dateien preis. Ein erfolgreicher Test gilt 30 Sekunden, in der Zeit antwortet der Worker ohne R2 (pro Worker-Instanz). Die Entwicklerseite misst damit jede Minute, wie schnell der Speicher antwortet |

Die drei Admin-Endpunkte antworten `401` ohne gültigen Login, `403` ohne Admin-Recht und `502`, wenn Supabase (Login-Schlüssel oder Datenbank) oder R2 nicht erreichbar ist. Ein unbekannter Bucket in `/list/<bucket>` gibt schon vor der Login-Prüfung `404`. Aufrufe an Supabase brechen nach 10 Sekunden ab und zählen dann als nicht erreichbar.

- **Login-Prüfung:** Das Token wird mit dem öffentlichen ECC-Schlüssel des Supabase-Projekts geprüft (`<SUPABASE_URL>/auth/v1/.well-known/jwks.json`, Paket `jose`), dazu Aussteller und Zielgruppe `authenticated`. Tokens ohne `role: authenticated` oder mit `is_anonymous: true` lehnt er ab. Die Schlüssel gelten 10 Minuten; ein Token mit unbekannter Schlüssel-ID lädt sie neu, aber höchstens alle 30 Sekunden. Der Worker kennt kein Supabase-Geheimnis.
- **Signatur:** HMAC-SHA256 über `<bucket>/<pfad>` und Ablaufzeit, mit dem Worker-Geheimnis `SIGNING_SECRET`. Eine Ablaufzeit mehr als 12 Stunden (plus 1 Minute Toleranz) in der Zukunft wird abgelehnt, auch wenn die Signatur stimmt.
- **Rechte:** Jeder Angemeldete darf jede Datei lesen. Die Regel aus Supabase (nur freigegebene Songs, Admins alles) gilt im Worker noch nicht. Hochladen, Löschen und die Liste prüft der Worker über `rpc/is_admin` mit dem Token des Nutzers, beim Hochladen zusätzlich über `rpc/file_is_referenced`, dass noch keine Zeile auf den Namen zeigt. Signierte Adressen reichen dafür nicht.
- **Logs:** Die Worker-Logs sind aus (`observability.enabled = false`), damit keine signierten Adressen gespeichert werden.

### Einrichten

Im Ordner `storage-worker/`:

```bash
npm ci
npx wrangler login
npx wrangler secret put SIGNING_SECRET   # z. B. Ausgabe von: openssl rand -hex 32
npx wrangler deploy
```

- `SUPABASE_URL` und `SUPABASE_PUBLISHABLE_KEY` stehen als normale Variablen in `wrangler.toml`. Sie sind kein Geheimnis und stehen auch in der App.
- `SIGNING_SECRET` liegt nur bei Cloudflare, nie im Repo. Für `npx wrangler dev` gehört es in `storage-worker/.dev.vars`, die von Git ignoriert wird.
- Nach dem Deploy nennt Wrangler die Adresse `https://zamaric-storage.<subdomain>.workers.dev`.
- `npm run typecheck` prüft die Typen.

---

## Altes Backend (Legacy)

Python/FastAPI-Server in `legacy/`, der die Dateien aus einer Ordnerstruktur einliest und an die App ausliefert. Er lief auf dem Raspberry Pi direkt aus dem Repo, bis die App auf Supabase umgezogen ist. Inzwischen ist er abgeschaltet.

### Starten

Das Backend läuft in der virtuellen Umgebung `venv/`. Benötigte Pakete:

```bash
pip install fastapi uvicorn sqlalchemy schedule mutagen
```

Watcher starten (Noten- und Playback-Watcher gemeinsam):

```bash
cd legacy
python main.py
```

API starten:

```bash
cd legacy
uvicorn api:app --host 0.0.0.0 --port 8000
```

Die Watcher scannen täglich um 03:00 Uhr. Die Uhrzeit steht in `noten_watcher.py` und `playback_watcher.py`, `main.py` nimmt die aus `noten_watcher.py` für beide:

```python
aktualisierungszeit = "03:00"
```

### Ablauf

1. `main.py` startet beide Watcher.
2. Die Watcher scannen täglich um 03:00 Uhr den Ordner `stuecke/`.
3. Neue oder geänderte Dateien werden in `database.db` eingetragen, Einträge zu gelöschten Dateien werden entfernt.
4. Die API (FastAPI, `FileResponse`) liefert Metadaten und die PDF/MP3-Dateien. Die Datenbank ist SQLite über SQLAlchemy.

### Server-Betrieb (Raspberry Pi)

Auf dem Raspberry Pi laufen API und Watcher als systemd-Services. So starten sie beim Booten automatisch und nach einem Absturz neu.

> **Achtung:** Die Units unten gehen davon aus, dass dieses Repo auf dem Pi unter `/home/phil_ps/zamaric-database` liegt. `WorkingDirectory` muss auf dessen Ordner `legacy` zeigen.

#### `zamaric-api.service` — FastAPI

```ini
[Unit]
Description=Zamaric FastAPI
After=network-online.target

[Service]
Type=simple
User=phil_ps
WorkingDirectory=/home/phil_ps/zamaric-database/legacy
ExecStart=/usr/bin/uvicorn api:app --host 0.0.0.0 --port 8000
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

#### `zamaric-main.service` — Watcher

```ini
[Unit]
Description=Zamaric Watcher
After=network-online.target

[Service]
Type=simple
User=phil_ps
WorkingDirectory=/home/phil_ps/zamaric-database/legacy
ExecStart=/usr/bin/python main.py
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

#### Verwaltung

```bash
sudo systemctl enable zamaric-api.service     # Beim Boot starten
sudo systemctl start zamaric-api.service      # Jetzt starten
sudo systemctl status zamaric-api.service     # Status prüfen
sudo systemctl restart zamaric-api.service    # Neu starten
sudo journalctl -u zamaric-api.service -f     # Logs live verfolgen
```

### Ordnerstruktur und Dateinamen

Das alte Backend liest eine eigene, nach Art getrennte Struktur. Für das Upload-Tool gilt stattdessen ein Ordner pro Song (siehe README von `zamaric-toolchain` → „Ordnerstruktur und Namenskonvention“).

```
legacy/
├── stuecke/
│   ├── 1 Kategoriename/
│   │   ├── Noten/
│   │   │   └── Songname/
│   │   │       └── Song Name - Instrument in Transposition Level.pdf
│   │   └── Playbacks/
│   │       └── Songname/
│   │           ├── Song Name - Typ.mp3
│   │           ├── Song Name - Typ.txt  (optional)
│   │           └── Einzaehler/
│   │               └── Song Name Keyword.mp3
│   └── 2 Kategoriename/
│       └── ...
├── main.py
├── api.py
├── database.py
├── noten_watcher.py
├── playback_watcher.py
└── database.db
```

> **Wichtig:** Der Ordner `stuecke/` muss im **selben Verzeichnis** liegen wie die Watcher-Skripte.

Die Kategorie ist die Zahl am Anfang des Ordnernamens (`2 Absolute Beginners Brass` wird zu `2`). In der Datenbank steht nur diese Nummer, nicht der Name.

#### Grundregeln

- ` - ` trennt den Songnamen vom Rest.
- **Songname:** Wörter mit Leerzeichen getrennt.
- **Instrument:** **immer ein Wort**, mehrteilige Namen werden zusammengeschrieben (`DrumSet`, `EBass`).
- ` in ` trennt Instrument und Transposition, nur wenn es eine Transposition gibt.
- Umlaute sind erlaubt, sie werden intern umgewandelt.

#### Noten (PDF)

```
Song Name - Instrument in Transposition Level.pdf
Song Name - Instrument Level.pdf
Song Name - Instrument.pdf
```

| Teil | Bedeutung | Pflicht |
|---|---|---|
| `Song Name` | Name des Songs, z. B. `Chat de Gouttiere` | ja |
| `Instrument` | Instrumentenname in einem Wort, z. B. `Trompete`, `Altsaxophon` | ja |
| `Transposition` | `B`, `Es` oder `C` | nein |
| `Level` | Schwierigkeitsgrad; weglassen, wenn es nur eine Stimme gibt | nein |

Beispiele:

```
Chat de Gouttiere - Trompete in B leicht.pdf
Chat de Gouttiere - Posaune.pdf
Chat de Gouttiere - Altsaxophon in Es.pdf
```

Übliche Transpositionen:

| Transposition | Instrumente |
|---|---|
| `B` | Trompete, Klarinette, Bassklarinette, Tenorsaxophon, Sopransaxophon, Tenorhorn |
| `Es` | Altsaxophon, Baritonsaxophon |
| `C` | Flöte, Fagott, Oboe, Posaune, Euphonium, Tuba, DrumSet, E-Bass, Akkordeon, Akkordblatt, Klavier, Horn |

#### Playbacks (MP3)

```
Song Name - Typ.mp3
Song Name.mp3
```

`Typ` beschreibt die Variante, z. B. `langsamer`, `ohne Drums` oder `Solo`. Die Normal-Variante hat keinen Typ.

```
Chat de Gouttiere.mp3
Chat de Gouttiere - langsamer.mp3
Chat de Gouttiere - ohne Drums.mp3
```

#### Probenbuchstaben (TXT)

Gleicher Name wie die zugehörige MP3-Datei, nur mit `.txt`-Endung. Pro Zeile ein Buchstabe mit Startzeit und Einzähler-Keyword:

```
A 00:00:00 4-4
B 00:29:04 4-4
E 01:27:14 3-4
Coda 03:10:03 4-4
```

| Teil | Bedeutung |
|---|---|
| Buchstabe | Probenbuchstabe (A–Z), `Coda`, `D.S.` oder `D.C.` |
| Timestamp | Startzeit im Format `MM:SS:FF` (Minuten:Sekunden:Frames, 30 Frames pro Sekunde) |
| Keyword | Verweist auf den Einzähler, z. B. `4-4` oder `3-4langsamer` |

#### Einzähler (MP3)

Einzähler liegen im Unterordner `Einzaehler/` des Song-Ordners. Der Songname wird beim Einlesen abgezogen, als Kennung bleibt nur das Keyword:

```
Einzaehler/
├── Chat de Gouttiere 4-4.mp3
├── Chat de Gouttiere 3-4.mp3
├── Chat de Gouttiere 4-4langsamer.mp3
└── Chat de Gouttiere 3-4langsamer.mp3
```

In der Datenbank stehen Einzähler als normale Playback-Einträge mit `typ = "Einzaehler {Keyword}"`, z. B. `Einzaehler 4-4langsamer`.

### API-Endpunkte

```
GET /noten                   -> Alle Noten-Metadaten
GET /noten/{id}/pdf          -> Eine PDF ausliefern
GET /playbacks               -> Alle Playback-Metadaten
GET /playbacks/{id}/audio    -> Ein Playback ausliefern
```

**GET /noten**

```json
[
  {
    "id": 1,
    "kategorie": "2",
    "song": "Chat de Gouttiere",
    "instrument": "Trompete",
    "transposition": "B",
    "level": "leicht",
    "version": "2024-03-07 03:00:01"
  }
]
```

**GET /playbacks**

```json
[
  {
    "id": 21,
    "kategorie": "3",
    "song": "Chat de Gouttiere",
    "typ": null,
    "buchstaben": [
      {"buchstabe": "A", "timestamp": "00:00:00", "taktart": "4-4"},
      {"buchstabe": "B", "timestamp": "00:29:04", "taktart": "4-4"}
    ],
    "duration": 154000,
    "version": "2024-03-07 03:00:01"
  }
]
```

### Datenbankschema (Legacy)

Server (`database.db`) und App (`zamaric.db`) hatten dieselben zwei Tabellen. Unterschied: Der Server speichert den Dateipfad (`dateipfad`), die App den lokalen Download-Pfad (`local_path`). Seit DB-Version 3 löscht die App `noten` und `playbacks` und spiegelt stattdessen die Tabellen aus Supabase.

#### Tabelle `noten`

| Spalte | Typ | Beschreibung | Server | App |
|---|---|---|---|---|
| `id` | Integer | Primärschlüssel, gleich auf Server und App | ✓ | ✓ |
| `kategorie` | String | Kategorie-Nummer aus dem Ordnernamen | ✓ | ✓ |
| `song` | String | Songname | ✓ | ✓ |
| `instrument` | String | Instrumentenname (ein Wort) | ✓ | ✓ |
| `transposition` | String | `B`, `Es`, `C`; optional | ✓ | ✓ |
| `level` | String | Schwierigkeitsgrad; optional | ✓ | ✓ |
| `version` | DateTime / String | Letzte Änderung, Grundlage für den Sync | ✓ | ✓ |
| `dateipfad` | String | Dateipfad auf dem Server | ✓ | |
| `local_path` | String | Lokaler Pfad, wenn heruntergeladen | | ✓ |

#### Tabelle `playbacks`

| Spalte | Typ | Beschreibung | Server | App |
|---|---|---|---|---|
| `id` | Integer | Primärschlüssel, gleich auf Server und App | ✓ | ✓ |
| `kategorie` | String | Kategorie-Nummer aus dem Ordnernamen | ✓ | ✓ |
| `song` | String | Songname | ✓ | ✓ |
| `typ` | String | Variante oder `Einzaehler {Keyword}`; leer = Normal | ✓ | ✓ |
| `buchstaben` | String (JSON) | Probenbuchstaben mit Zeitstempel und Taktart; optional | ✓ | ✓ |
| `duration` | Integer | Länge in Millisekunden | ✓ | ✓ |
| `version` | DateTime / String | Letzte Änderung, Grundlage für den Sync | ✓ | ✓ |
| `dateipfad` | String | Dateipfad auf dem Server | ✓ | |
| `local_path` | String | Lokaler Pfad, wenn heruntergeladen | | ✓ |

### Terminal-Befehle der Watcher

Während `main.py` läuft, nimmt das Terminal diese Befehle an:

| Befehl | Beschreibung |
|---|---|
| `cycle` | Kompletter Durchlauf (`clean` + `fill`) für beide Watcher |
| `fill` | Ordner scannen, neue und geänderte Dateien eintragen |
| `clean` | Einträge löschen, deren Datei nicht mehr existiert |
| `clear` | Alle Einträge aus der Datenbank löschen |
| `quit` | Programm beenden |

Mit Präfix gilt ein Befehl nur für einen Watcher: `noten <befehl>` oder `playback <befehl>`.

### Log-Ausgaben der Watcher

Jede Zeile zeigt, welcher Watcher sie geschrieben hat:

```
[07.03.2026 03:00:01] [NOTEN] [ADDED] Chat de Gouttiere - Trompete in B leicht
[07.03.2026 03:00:01] [PLAYBACK] [ADDED] Chat de Gouttiere - langsamer
```

| Tag | Bedeutung |
|---|---|
| `[ADDED]` | Neue Datei gefunden und eingetragen |
| `[UPDATED]` | Datei geändert, Version aktualisiert |
| `[REMOVED]` | Datei existiert nicht mehr, Eintrag gelöscht |
| `[INFO]` | Keine Änderungen gefunden |
| `[DONE]` | Durchlauf fertig, nächster Termin wird angezeigt |
| `[WARNING]` | Transposition, Level oder Typ fehlt im Dateinamen, oder Länge der MP3 nicht lesbar |
| `[ERROR]` | Dateiname nicht lesbar, Namenskonvention prüfen |
