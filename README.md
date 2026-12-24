# zamaric-backend

Backend-Repo von Zamaric: das Schema von Supabase als SQL-Migrationen und der Storage-Worker vor den Cloudflare-R2-Buckets mit den Dateien.

Verwandte Repos:

- `zamaric`: Flutter-App für Bläserensembles, liest aus Supabase
- `zamaric-toolchain`: Upload-Tool und Entwicklerseite auf dem Pi, mit gemeinsamem Python-Code

---

## Inhalt

1. [TODO](#todo)
2. [Aufbau](#aufbau)
3. [Supabase](#supabase)
4. [Accounts und Anmeldung](#accounts-und-anmeldung)
5. [Storage-Worker (Cloudflare R2)](#storage-worker-cloudflare-r2)

---

## TODO

### Backend

- Accounts und Analytics in Supabase umsetzen
- Skript für DB Backup machen (evtl. für Song DB oder auch User)

### Tests

- Entwicklerseite, SQL (gegen lokales Postgres/PGlite mit allen Migrationen): `integrity_report()` je `check_name` ein Fall, der anschlägt, und einer, der nicht anschlägt (u. a. Buchstabe genau am Ende ist ok, wartender Song ohne Playback meldet nichts); `send_ntfy` schreibt eine Zeile in `notification`

---

## Aufbau

| Teil | Ordner | Stand |
|---|---|---|
| Supabase | `supabase/` | Neues Backend: Datenbank, Dateien, Accounts |
| Storage-Worker | `storage-worker/` | Cloudflare Worker vor den R2-Buckets. Liefert der App die Dateien aus |

```
supabase/migrations/      Schema von Supabase als SQL
supabase/tests/           Prüfungen für den SQL-Editor, nehmen am Ende alles zurück
storage-worker/           Cloudflare Worker für die Dateien in R2
storage-worker/test/      Tests des Workers (MP3-Scanner, Freischaltung im Token)
```

---

## Supabase

### Projekt

- Free-Plan, Region `eu-west-3` (Paris).
- **Buckets** `audio` und `sheet_music` in Supabase Storage: gelöscht. Seit `20261115180000_r2_dev_checks` gibt es keine Policies mehr auf `storage.objects`. Die Dateien liegen in Cloudflare R2 (siehe [Storage-Worker](#storage-worker-cloudflare-r2)):
  - `audio` (`audio/mpeg`): Playbacks und Einzähler
  - `sheet_music` (`application/pdf`): Noten
  - Dateien heißen `<uuid>.mp3` bzw. `<uuid>.pdf`.
- **Vault-Secret `ntfy_topic`:** Topic für die Benachrichtigung bei neuen und geänderten Songs und neuen Registrierungen. Fehlt es, schlägt jedes Anlegen und Ändern eines Songs fehl (außer wenn sich gar nichts ändert). Registrierungen gehen trotzdem durch, nur ohne Nachricht.
- **Extensions:** `moddatetime` (pflegt `updated_at`), `pg_cron` (wartende Änderungen übernehmen, abgelaufene Einträge zu ersetzten Dateien löschen), `pg_net` (ntfy).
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
| `20261214120000_audio_conversion` | VBR-MP3 in CBR 320: Tabelle `audio_conversion`, `apply_audio_conversion()`, `record_audio_conversions()`, `revert_audio_conversions()`; `file_is_unused` schützt Originale 14 Tage und 1 Stunde |
| `20261219120000_release_delay_switch` | [Schalter für die Wartezeit](#schalter-für-die-wartezeit) (`private.release_setting`, `is_release_delay_active()`), steht danach auf aus. `release_time`, `notify_new_song` und `update_song` geben dann sofort frei. Schon wartende Songs bleiben unberührt. Direkt danach `20261219150000_replaced_file_retention` einspielen und dazwischen nichts hochladen, sonst löscht das Aufräumen ersetzte Dateien sofort |
| `20261219150000_replaced_file_retention` | [Ersetzte Dateien](#ersetzte-dateien) bleiben 24 Stunden liegen: `private.replaced_file`, Trigger auf `count_in`, `playback` und `sheet_music`, `file_is_unused` beachtet die Frist, Cron-Job `forget_expired_replaced_files` |
| `20261221120000_app_release` | [Mindestversion](#mindestversion) der App: `private.app_release`, `app_release(platform_name)` auch ohne Anmeldung |
| `20261222120000_accounts` | [Accounts und Anmeldung](#accounts-und-anmeldung): `profiles` mit `email`, `display_name`, `is_approved`, `shows_beginner_parts`, `setup_completed_at` (bestehende Accounts freigeschaltet), `user_category`, `user_instrument` → `instrument` mit cascade und nur noch über `save_own_setup()` schreibbar. Inhalte lesen nur Freigeschaltete (`private.is_approved_user()`), Instrumente und Kategorien alle Angemeldeten, `content_version()` wirft sonst `not_approved`. Profil über die API nicht mehr änderbar, Trigger spiegeln E-Mail und Name aus `auth.users`, ntfy bei jeder Registrierung. `custom_access_token_hook()`, `save_own_setup()`, `get_own_setup()`, `delete_own_account()`. Mehrfach ausführbar |
| `20261223120000_audio_conversion_lockdown` | [Umwandlung in CBR 320](#umwandlung-in-cbr-320) stillgelegt: `apply_audio_conversion()` über die API nicht mehr aufrufbar und schreibt `audio_conversion.replaces_id` (für bestehende Umwandlungen einmalig nachgetragen), `revert_audio_conversions()` liegt jetzt in `private` (nur SQL-Editor) und stellt nur die umgewandelte Zeile zurück (`row_id` oder `replaces_id`), neueste zuerst. `file_is_unused` schützt Originale auch nach dem Zurücknehmen, `file_is_referenced` zählt auch Originale, umgewandelte und ersetzte Dateien. Mehrfach ausführbar |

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
    profiles ||--o{ user_category : ""
    category ||--o{ user_category : ""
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

**`profiles`**: ein Eintrag pro Account, legt der Trigger `handle_new_user` bei der Registrierung an. Über die API nur lesbar (eigenes Profil), siehe [Accounts und Anmeldung](#accounts-und-anmeldung)

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | uuid | → `auth.users`, wird mit dem Account gelöscht |
| `email` | text | Spiegel von `auth.users.email` (Trigger `on_auth_user_updated`), nur für Phil im Dashboard |
| `display_name` | text | Spiegel von `user_metadata.display_name`, frei und freiwillig, leer = kein Name |
| `is_approved` | boolean | Freischaltung, setzt nur Phil im Dashboard. Standard `false` |
| `shows_beginner_parts` | boolean | „Anfängerstimmen anzeigen“ aus der Einrichtung. Standard `false` |
| `setup_completed_at` | timestamptz | zuletzt gespeicherte Einrichtung; leer = App zeigt die Einrichtung |
| `updated_at` | timestamptz | Stand für den Abgleich der Einrichtung. Ändert sich auch bei Name, E-Mail und Freischaltung (`moddatetime`), die App übernimmt dann denselben Stand noch einmal |

**`user_instrument`**: welche Instrumente ein Nutzer spielt. Schlüssel: (`user_id` → `profiles`, `instrument_id` → `instrument`), beide werden mitgelöscht. Schreibt nur `save_own_setup()`.

**`user_category`**: welche Kategorien ein Nutzer sehen will, keine Zeile = alle. Schlüssel: (`user_id` → `profiles`, `category_id` → `category`), beide werden mitgelöscht. Schreibt nur `save_own_setup()`.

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

**`audio_conversion`**: jede MP3 (Playback oder Einzähler), die das Upload-Tool oder die Entwicklerseite in CBR 320 umgewandelt hat (siehe README von `zamaric-toolchain` → „MP3-Umwandlung“). Geschrieben nur von den drei Funktionen unter [Umwandlung in CBR 320](#umwandlung-in-cbr-320), über die API nur noch von `record_audio_conversions()`.

| Spalte | Typ | Regeln |
|---|---|---|
| `id` | bigint | |
| `table_name` | text | `count_in` oder `playback` |
| `row_id` | bigint | Zeile in `table_name`, ohne Fremdschlüssel (die Zeile darf später verschwinden). Beim Upload die Zeile, die eine wartende Änderung ersetzt (`replaces_id`), sonst die Zeile selbst |
| `replaces_id` | bigint | bei `apply_audio_conversion()` die sichtbare Zeile, die die umgewandelte wartende Zeile ersetzt (dorthin kopiert die Freigabe die Datei), sonst `null`. Beim Upload immer `null` |
| `source_path` | text | Original in R2 (`<uuid>.mp3`). `null` beim Upload, dort kommt das Original nie nach R2 |
| `source_sha256` | text | Prüfsumme des Originals (64 Hex-Zeichen) |
| `source_duration_ms` | integer | Länge des Originals, > 0. `null` genau dann, wenn `source_path` `null` ist |
| `converted_path` | text | neue Datei (`<uuid>.mp3`), einmalig |
| `converted_sha256` | text | 64 Hex-Zeichen |
| `converted_duration_ms` | integer | > 0 |
| `converted_at` | timestamptz | |
| `reverted_at` | timestamptz | gesetzt, wenn „Zurücknehmen“ die Zeile wieder aufs Original gestellt hat. Nur mit `source_path` |

#### Saubere Schreibweise

`private.is_clean_name()` prüft `song.name`, `song.publisher_name`, `playback.type` und `count_in.name`: nicht leer, höchstens 100 Zeichen, kein Leerzeichen am Anfang oder Ende, keine Steuer- oder Formatzeichen (Unicode `Cc`/`Cf`) und keine Zeilen- oder Absatztrenner (U+2028/U+2029). Die Regel hängt an den Tabellen und gilt deshalb auch für Einträge im SQL-Editor.

### Rechte (RLS)

RLS ist auf jeder Tabelle an. Ohne Anmeldung (`anon`) sieht man nur die [Mindestversion](#mindestversion) über `app_release()`, sonst nichts. „Freigeschaltete“ sind Angemeldete mit `profiles.is_approved` (siehe [Accounts und Anmeldung](#accounts-und-anmeldung)). Die Policies lesen das über `private.is_approved_user()` aus der Tabelle, nicht aus dem Token.

| Was | Angemeldete | Freigeschaltete | Admins |
|---|---|---|---|
| `category`, `instrument` | lesen | lesen | lesen |
| `level`, `part`, `part_instrument` | nichts | lesen | lesen, auch ohne Freischaltung |
| `song` und alles, was dazugehört | nichts | nur freigegebene lesen, ohne wartende Änderungen | alles lesen, auch ohne Freischaltung, neue Songs nur über `import_song()`, Änderungen nur über `update_song()` |
| `content_version()` | `not_approved` | Abdruck | wie Freigeschaltete |
| `profiles` | eigenes lesen, ändern nur über `save_own_setup()` und die Trigger | wie Angemeldete | wie Angemeldete |
| `user_instrument` | eigene lesen, schreiben nur über `save_own_setup()` | wie Angemeldete | wie Angemeldete |
| `user_category` | eigene lesen, schreiben nur über `save_own_setup()` | wie Angemeldete | wie Angemeldete |
| `admin` | nichts | nichts | nichts |
| `notification` | nichts | nichts | lesen |
| `private.release_setting` | nichts | nichts | nur den Stand über `is_release_delay_active()` |
| `private.replaced_file` | nichts | nichts | nichts |
| `private.app_release` | nur über `app_release()` lesen, auch ohne Anmeldung | wie Angemeldete | wie Angemeldete |
| `audio_conversion` | nichts | nichts | lesen, schreiben nur über `record_audio_conversions()`; Umwandeln und Zurücknehmen nur Phil im SQL-Editor (siehe [Umwandlung in CBR 320](#umwandlung-in-cbr-320)) |
| Dateien in R2 (über den Storage-Worker) | nichts (`403`) | jede Datei lesen | lesen nur mit Freischaltung (sonst `403`), hochladen, auflisten, unbenutzte Dateien löschen auch ohne Freischaltung |

- Ändern oder Löschen von Inhalten darf niemand direkt über die API. `anon` und `authenticated` haben auf allen Tabellen höchstens Leserechte, eigene Daten schreiben sie nur über `save_own_setup()` und `delete_own_account()`. Auf der View `instrument_part` haben sie nur Leserechte, auf den Sequenzen gar keine. Neue Tabellen, die `postgres` in `public` anlegt, bekommen für `anon` und `authenticated` nur Leserechte, neue Sequenzen gar keine (`alter default privileges` in `20261123130000_hardening_followup`). Admins ändern Songs nur über `update_song()`, die selbst prüft, was erlaubt ist. Alles andere macht Phil im Dashboard oder SQL-Editor, Dateien in R2 nur über den Storage-Worker.
- **Unbenutzte Dateien** (`private.file_is_unused()`): keine Zeile zeigt auf sie (auch keine wartende), der Name hat die Form `<uuid>.mp3` / `<uuid>.pdf`, sie ist älter als eine Stunde, in den letzten 24 Stunden hat keine Zeile aufgehört, auf sie zu zeigen (siehe [Ersetzte Dateien](#ersetzte-dateien)), und sie ist kein Original einer MP3-Umwandlung der letzten 14 Tage und 1 Stunde (`audio_conversion.source_path`, auch nach dem Zurücknehmen; die Stunde ist Puffer zum 14-Tage-Fenster von `private.revert_audio_conversions()`). Nur solche Dateien dürfen Admins löschen. So erwischt das Aufräumen nie eine Datei, die gerade erst hochgeladen wird, und „Zurücknehmen“ findet seine Originale noch.
- Kategorien, Level, Instrumente und Stimmen pflegt nur Phil.
- Hilfsfunktionen liegen im Schema `private` und sind nicht über die API aufrufbar: `is_admin()`, `is_approved_user()`, `mirror_user_to_profile()`, `is_clean_name()`, `song_is_approved()`, `playback_is_approved()`, `file_is_unused()`, `release_time()`, `is_release_delay_active()`, `send_ntfy()`, `apply_song_changes()`, `apply_due_song_changes()`, `remember_replaced_file()`, `forget_expired_replaced_files()`, `revert_audio_conversions()` (nur SQL-Editor, siehe [Umwandlung in CBR 320](#umwandlung-in-cbr-320)), `file_rows()` (alle Datei-Zeilen mit Bucket, für die Prüfungen der Entwicklerseite).

### Mindestversion

`private.app_release` hat je eine Zeile für `android` und `ios`: `minimum_build` ist die älteste Buildnummer, die noch abgleichen darf (aus dem Tag übersetzt: X·10000 + Y·100 + Z, `v0.2.1` → 201, siehe README der App → Version), `download_url` der Link hinter „Aktualisieren“ (nur `https`, leer = Hinweis ohne Knopf). Die App liest beides mit `public.app_release(platform_name)`, auch ohne Anmeldung, damit alte Apps den Hinweis noch bekommen, wenn ihr Account nicht mehr gilt. Ändern geht nur im SQL-Editor:

```sql
update private.app_release
set minimum_build = 201, download_url = 'https://…'
where platform = 'android';
```

`supabase/tests/app_release.sql` prüft Regeln und Rechte und nimmt am Ende alles zurück.

### Freigabe und Benachrichtigung

Die vier Punkte beschreiben den Stand mit aktiver Wartezeit. Bis zum Launch ist sie aus, siehe [Schalter für die Wartezeit](#schalter-für-die-wartezeit).

1. Beim Anlegen setzt der Trigger `song_prepare_new` `created_at` auf jetzt und rechnet `release_at` mit `private.release_time()` aus: der erste Zeitpunkt um 4 Uhr (Europe/Berlin), der mindestens 24 Stunden nach dem Upload und nicht vor dem Wunschtag liegt.
2. Ab `release_at` ist der Song in der App sichtbar. Dafür läuft kein Job, die Leserechte vergleichen nur mit der aktuellen Zeit.
3. Der Trigger `song_notify_new` schickt über `pg_net` eine Nachricht an ntfy.sh: Song, Kategorie, Upload-Zeitpunkt und Freigabe. `pg_net` sendet erst nach dem Commit, scheitert das Anlegen, geht also nichts raus. `private.send_ntfy()` schreibt jede Nachricht zusätzlich mit der `request_id` von `pg_net` in `notification` (scheitert das Anlegen, verschwindet auch diese Zeile). Das Topic steht nur im Vault, ntfy.sh selbst hebt Nachrichten nur 12 Stunden auf.
4. Änderungen an einem freigegebenen Song warten genauso (gleiche Regel, eigenes `release_at` an den Zeilen) und übernimmt der Cron-Job `apply_song_changes`. Wartet der Song selbst noch, gelten Änderungen sofort, seine Freigabe rückt aber auf frühestens 24 Stunden nach der Änderung (wieder um 4 Uhr). Verlag und Link gelten immer sofort.

#### Schalter für die Wartezeit

`private.release_setting` hat genau eine Zeile mit `is_delay_active`. Fehlt sie, gilt die Wartezeit. Über die API kann niemand die Tabelle lesen oder ändern. Das Upload-Tool fragt den Stand mit `public.is_release_delay_active()` ab (nur Admins, sonst `forbidden`).

Ist die Wartezeit aus:

- Ein neuer Song ohne gewählten Tag ist mit dem Ende von `import_song` freigegeben, eine Änderung an einem freigegebenen Song übernimmt `update_song` in derselben Transaktion. Kein Cron-Lauf nötig, `content_version()` ändert sich wie nach einer Freigabe durch den Cron.
- Ein gewählter späterer Tag gilt weiter: Freigabe um 4 Uhr, frühestens die nächste nach dem Upload. Eine Änderung an einem noch wartenden Song gilt sofort, sein Termin bleibt.
- Die Nachrichten heißen „Neuer Song sofort freigegeben“ und „Song geändert, sofort freigegeben“. Sie kommen, wenn der Inhalt schon sichtbar ist: Vorher prüfen geht in dieser Zeit nicht.
- Rechte, RLS und alle Prüfungen bleiben gleich. Eine ersetzte Datei bleibt 24 Stunden in R2 (siehe [Ersetzte Dateien](#ersetzte-dateien)). Eine falsche Änderung lässt sich so lange zurückholen, und eine offene App kann die alte Datei bis zu ihrem nächsten Abgleich noch laden.

**Zum Launch wieder einschalten** (im SQL-Editor, ohne Neubau der Container):

```sql
update private.release_setting set is_delay_active = true where id;
```

Danach gelten wieder 24 Stunden, 4 Uhr und die alten Nachrichten. Schon Freigegebenes bleibt sichtbar. `supabase/tests/release_delay_switch.sql` prüft beide Stände und das Zurückschalten an Testsongs und nimmt am Ende alles zurück.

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

#### Ersetzte Dateien

Zeigt eine Zeile in `count_in`, `playback` oder `sheet_music` nicht mehr auf ihre Datei, merkt sich ein Trigger die Datei in `private.replaced_file` (Dateiname, Tabelle, ID der Zeile, Prüfsumme, Länge, Zeitpunkt). Das gilt für jede Ursache: sofortige Änderung, Freigabe durch den Cron, Änderung an einem wartenden Song, verworfene wartende Änderung, MP3-Umwandlung, gelöschte Zeile und SQL von Hand, unabhängig vom Schalter für die Wartezeit. Ausgenommen sind nur `truncate` und hochgeladene Dateien, auf die nie eine Zeile gezeigt hat (gescheiterter Upload): Für sie gilt weiter eine Stunde.

- 24 Stunden lang meldet `unused_files(files)` die Datei nicht. Damit lehnt auch der Storage-Worker das Löschen ab, und die Entwicklerseite führt sie nicht unter „Unbenutzte Dateien“. Der Speicherverbrauch zählt sie mit.
- Danach löscht sie das Aufräumen nach dem nächsten Upload oder der Knopf „Löschen“ auf der Entwicklerseite. Bis dahin bleibt sie liegen.
- Bekommt eine bestehende Zeile die Datei wieder, verschwindet der Eintrag. Bei einer von Hand neu eingefügten Zeile bleibt er bis zum Ablauf stehen, gelöscht wird die benutzte Datei trotzdem nicht. Abgelaufene Einträge löscht der Cron-Job `forget_expired_replaced_files` täglich um 3:30 Uhr UTC.

**Was sich noch zurückholen lässt** (im SQL-Editor, neueste zuerst). Ohne Song ist die Zeile gelöscht, etwa bei einer verworfenen Änderung. Dann gibt es nur noch die Datei:

```sql
select
    replaced.replaced_at,
    category.name as category,
    song.name as song,
    replaced.table_name,
    coalesce(playback.type, count_in.name, concat_ws(' ', part.name, part.transposition, level.name)) as entry,
    replaced.path
from private.replaced_file as replaced
left join playback on replaced.table_name = 'playback' and playback.id = replaced.row_id
left join count_in on replaced.table_name = 'count_in' and count_in.id = replaced.row_id
left join sheet_music on replaced.table_name = 'sheet_music' and sheet_music.id = replaced.row_id
left join part on part.id = sheet_music.part_id
left join level on level.id = sheet_music.level_id
left join song on song.id = coalesce(playback.song_id, count_in.song_id, sheet_music.song_id)
left join category on category.id = song.category_id
where replaced.replaced_at > now() - interval '24 hours'
order by replaced.replaced_at desc;
```

Die Liste nennt jede Fassung, die in den letzten 24 Stunden ersetzt wurde, auch nach mehreren Änderungen hintereinander. In die Blöcke unten kommt der Dateiname aus der Spalte `path`. Die Ausgabe nennt Song und Eintrag zur Kontrolle, die gerade abgelöste Datei steht danach selbst in der Liste.

**Ein Playback zurückholen.** Buchstaben und Sichtbarkeit bleiben die der neuen Fassung. Kommt keine Zeile zurück, hat sich nichts geändert: Entweder stimmt der Dateiname nicht, oder der Eintrag ist abgelaufen, oder es wartet eine Änderung an dem Playback, oder ein Buchstabe liegt hinter dem Ende der alten Datei:

```sql
update playback
set path = replaced.path, sha256 = replaced.sha256, duration_ms = replaced.duration_ms
from private.replaced_file as replaced, song
where replaced.path = '….mp3'
    and replaced.table_name = 'playback'
    and replaced.replaced_at > now() - interval '24 hours'
    and playback.id = replaced.row_id
    and song.id = playback.song_id
    and playback.release_at is null
    and not exists (select 1 from playback as pending where pending.replaces_id = playback.id)
    and not exists (select 1 from letter where letter.playback_id = playback.id and letter.position_ms > replaced.duration_ms)
returning song.name as song, playback.type, playback.path;
```

**Einen Einzähler zurückholen.** Keine Zeile heißt: Der Dateiname stimmt nicht, der Eintrag ist abgelaufen oder es wartet eine Änderung an dem Einzähler:

```sql
update count_in
set path = replaced.path, sha256 = replaced.sha256, duration_ms = replaced.duration_ms
from private.replaced_file as replaced, song
where replaced.path = '….mp3'
    and replaced.table_name = 'count_in'
    and replaced.replaced_at > now() - interval '24 hours'
    and count_in.id = replaced.row_id
    and song.id = count_in.song_id
    and count_in.release_at is null
    and not exists (select 1 from count_in as pending where pending.replaces_id = count_in.id)
returning song.name as song, count_in.name, count_in.path;
```

**Noten zurückholen.** Eine wartende Änderung an denselben Noten kommt zu ihrem Termin trotzdem:

```sql
update sheet_music
set path = replaced.path, sha256 = replaced.sha256
from private.replaced_file as replaced, song, part
where replaced.path = '….pdf'
    and replaced.table_name = 'sheet_music'
    and replaced.replaced_at > now() - interval '24 hours'
    and sheet_music.id = replaced.row_id
    and song.id = sheet_music.song_id
    and part.id = sheet_music.part_id
    and sheet_music.release_at is null
returning song.name as song, part.name, part.transposition, sheet_music.path;
```

`supabase/tests/replaced_file_retention.sql` prüft Frist, Ursachen, Zurückholen und Rechte an Testsongs und nimmt am Ende alles zurück.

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
- Ist die [Wartezeit](#schalter-für-die-wartezeit) aus und kein späterer Tag gewählt, übernimmt sie die Änderung an einem freigegebenen Song sofort und gibt die aktuelle Zeit zurück. Bei einem wartenden Song bleibt der Termin stehen.
- Schickt eine ntfy-Nachricht pro Aufruf mit der Zahl der neuen oder geänderten Noten, Playbacks und Einzähler und, falls geändert, dem neuen Verlag und Link. Ändern sich nur Verlag oder Link oder wird eine wartende Änderung ohne Ersatz verworfen, kommt eine eigene Nachricht („Verlag oder Link geändert“ bzw. „Wartende Änderung verworfen“; bei beidem zusammen „Wartende Änderung verworfen“ mit Verlag und Link im Text). Ändert sich gar nichts, kommt keine.
- Fehler: `forbidden`, `invalid_manifest` (falsche Form, Song fehlt, Playback ohne `path` ohne Vorlage, Buchstaben nicht streng aufsteigend oder hinter der Länge, Einzähler fehlt, `instrument_ids` passen nicht zu `instrument_mode` oder sind doppelt, Regel der Tabellen verletzt).

**`set_file_sha256(kind, row_id, hash)`**: trägt die Prüfsumme einer alten Datei nach (`kind` = `count_in`, `playback` oder `sheet_music`). Nur für Admins, überschreibt nie eine vorhandene.

**`unused_files(files)`**: Aus einer Dateiliste von R2 (`[{"bucket", "name", "uploaded_at"}]`, wie sie `GET /list/<bucket>` des Storage-Workers liefert) die Dateien (`bucket`, `name`), die als unbenutzt gelöscht werden dürfen (siehe [Rechte](#rechte-rls)). Für Nicht-Admins leer.

**`file_is_referenced(bucket_name, file_name)`**: `true`, wenn irgendeine Zeile (sichtbar oder wartend) auf die Datei zeigt (`audio`: `playback` und `count_in`, `sheet_music`: `sheet_music`), sie Original oder umgewandelte Datei einer MP3-Umwandlung ist (`audio_conversion.source_path` bzw. `converted_path`, auch zurückgenommen) oder in `private.replaced_file` steht (Tabelle passend zum Bucket), jeweils ohne Zeitfenster. Der Storage-Worker fragt das vor und nach dem Speichern jeder Datei, damit niemand eine Datei erst nach der Freigabe hochladen kann. Nur für Admins (sonst `forbidden`), bei einem anderen Bucket `unknown_bucket`.

### Umwandlung in CBR 320

Aus `20261214120000_audio_conversion` in der Fassung aus `20261223120000_audio_conversion_lockdown`. Alle drei laufen als Besitzer (`security definer`, `search_path ''`). Über die API ist nur noch `record_audio_conversions()` aufrufbar (nur `authenticated`, prüft zuerst `private.is_admin()`, sonst `forbidden`); Umwandeln und Zurücknehmen gehen an der Freigabe vorbei (eine geänderte Datei ist sofort live, ohne ntfy) und sind deshalb Phil im SQL-Editor vorbehalten. Inhaltlich ändert sich nichts, die App lädt nur die neue Datei, weil sich `path` ändert.

**`apply_audio_conversion(kind, row_id, expected_path, converted_path, converted_sha256, converted_duration_ms, source_sha256)`**: stellt eine Zeile von `count_in` oder `playback` (sichtbar oder wartend) auf die umgewandelte Datei um, die schon in R2 liegt. Für niemanden über die API ausführbar (auch nicht `service_role`) und prüft weiter `private.is_admin()`. Sperrt Song und Zeile, dann:

- `conflict`, wenn es die Zeile nicht mehr gibt oder `path` bzw. `sha256` nicht mehr `expected_path` bzw. `source_sha256` sind (die Zeile hat sich seit dem Lesen geändert).
- `rehearsal_mark_beyond_end`, wenn ein Buchstabe des Playbacks oder einer wartenden Änderung ohne eigene MP3, die es ersetzt, hinter `converted_duration_ms` liegt.
- Setzt `path`, `sha256` und `duration_ms`; bei einem Playback auch `sha256` und `duration_ms` wartender Änderungen ohne eigene MP3, die es ersetzen (die übernehmen sonst bei der Freigabe die alten Werte). Schreibt eine Zeile in `audio_conversion` mit Original-Pfad und -Länge und, bei einer wartenden Zeile, deren `replaces_id`.
- `invalid_conversion` bei falscher Form oder verletzter Regel der Tabellen.

Ein späterer Durchgang (die Entwicklerseite hat dafür keinen Knopf mehr) läuft nur mit kurzer Freigabe im SQL-Editor und danach wieder gesperrt:

```sql
grant execute on function public.apply_audio_conversion(text, bigint, text, text, text, integer, text) to authenticated;
-- Durchgang laufen lassen
revoke execute on function public.apply_audio_conversion(text, bigint, text, text, text, integer, text) from authenticated;
```

Weil die Funktion weiter `private.is_admin()` prüft, braucht jeder Aufruf das JWT eines Admins: nach dem `grant` also über die API mit Admin-Anmeldung oder im SQL-Editor erst nach `set_config('request.jwt.claims', …)` wie in `supabase/tests/audio_conversion_lockdown.sql`.

**`record_audio_conversions(conversions)`**: Das Upload-Tool meldet nach `import_song`/`update_song` seine umgewandelten Dateien (`[{"path", "source_sha256"}]`, `path` = Dateiname im Bucket). Je Eintrag sucht sie die Zeile in `count_in`, dann in `playback`, und schreibt eine Zeile in `audio_conversion` ohne `source_path`; als `row_id` die Zeile, die eine wartende Änderung ersetzt (`coalesce(replaces_id, id)`), weil die wartende Zeile bei der Freigabe verschwindet. Unbekannte Pfade, Zeilen ohne Prüfsumme und schon eingetragene Pfade überspringt sie. Gibt die Zahl der eingetragenen Zeilen zurück. `invalid_conversion` bei falscher Form.

**`private.revert_audio_conversions(conversion_ids)`**: Zurücknehmen, nur im SQL-Editor (über die API für niemanden ausführbar, ohne Admin-Prüfung). Stellt jede Umwandlung der letzten 14 Tage mit Original und ohne `reverted_at` wieder auf das Original (`path`, `sha256`, `duration_ms` und wie oben die wartenden Änderungen ohne eigene MP3) und setzt `reverted_at`, neueste zuerst, damit eine Kette A → B → C in einem Aufruf bis A zurückgeht. Mit `conversion_ids` nur diese Zeilen von `audio_conversion`. Zurückgestellt wird nur die umgewandelte Zeile selbst: `id = row_id` oder `id = replaces_id` (hat eine Freigabe die Datei von der wartenden Zeile in die ersetzte kopiert, steht sie dort), und nur, wenn sie noch auf `converted_path` mit `converted_sha256` zeigt, keine andere Zeile derselben Tabelle das Original hat und kein Buchstabe hinter der Länge des Originals liegt. Eine andere Zeile mit demselben Pfad fasst sie nie an. Nach dem Sperren des Songs sucht sie noch einmal, damit eine gleichzeitige Freigabe (`apply_due_song_changes`) nicht dazwischenkommt. Alles andere bleibt, wie es ist, die Umwandlung bleibt dann offen. Gibt die Zahl der zurückgenommenen Zeilen zurück.

```sql
-- alle offenen Umwandlungen der letzten 14 Tage
select private.revert_audio_conversions();
-- nur bestimmte (IDs aus audio_conversion)
select private.revert_audio_conversions(array[…, …]);
```

`supabase/tests/audio_conversion_lockdown.sql` prüft Rechte, Zurücknehmen (fremde Zeile mit demselben Pfad, Kette, freigegebene wartende Zeile), den Schutz der Originale und `file_is_referenced` an Testsongs und nimmt am Ende alles zurück.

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

## Accounts und Anmeldung

Jeder kann sich registrieren, mit E-Mail und Passwort oder mit Google. Inhalte sieht ein Account erst, wenn Phil ihn freischaltet (`profiles.is_approved`). Bis dahin zeigt die App nur Anmelde-, Einrichtungs- oder Warteseite. Aus `20261222120000_accounts`.

- **Registrierung und „Passwort vergessen“** bestätigt man mit dem Code aus der Mail (E-Mail-OTP, Typ `signup` bzw. `recovery`), nie mit einem Link. Der Trigger `handle_new_user` legt das Profil mit E-Mail und Name an und schickt über `send_ntfy()` „Neue Registrierung“, ohne E-Mail und Name. Scheitert ntfy, geht die Registrierung trotzdem durch.
- **Name:** `user_metadata.display_name`, frei und freiwillig. Der Trigger `on_auth_user_updated` spiegelt Name und E-Mail nach `profiles`, nur wenn sich eins davon ändert.
- **Einrichtung** (Instrumente, Kategorien, Anfängerstimmen) geht schon vor der Freischaltung: `instrument` und `category` lesen alle Angemeldeten, gespeichert wird über `save_own_setup()`.
- **Freischaltung im Token:** Der Custom Access Token Hook `public.custom_access_token_hook(event)` schreibt bei jedem neuen Token `app_metadata.is_approved` aus `profiles` hinein (ohne Profil `false`). Die App liest das offline aus dem gespeicherten Token, der Storage-Worker prüft es. Aufrufen darf ihn nur `supabase_auth_admin`, der dafür `profiles` lesen darf (Grant und Policy „Auth-Dienst liest Freischaltung“). Die Datenbank selbst fragt immer `profiles.is_approved` ab (`private.is_approved_user()`).

| Funktion | Was |
|---|---|
| `save_own_setup(instrument_ids bigint[], category_ids bigint[], shows_beginner_parts boolean) returns timestamptz` | ersetzt in einer Transaktion Instrumente und Kategorien des eigenen Accounts, setzt `shows_beginner_parts`, `setup_completed_at` und `updated_at` und gibt `updated_at` zurück. Unbekannte IDs fallen weg. Auch ohne Freischaltung |
| `get_own_setup() returns jsonb` | `{"instrument_ids", "category_ids", "shows_beginner_parts", "setup_completed_at", "updated_at"}`, IDs aufsteigend |
| `delete_own_account()` | löscht den eigenen Account aus `auth.users`. Profil, `user_instrument` und `user_category` gehen per cascade mit, Sitzungen und Identitäten löscht Supabase selbst. Admins bekommen `admin_account`, sonst verwaist das Upload-Tool. Ein schon ausgestelltes Access Token bleibt bis zum Ablauf gültig, sieht in der Datenbank aber nichts mehr |

Alle drei laufen als Besitzer (`security definer`, `search_path ''`), nur für `authenticated`, ohne Profil `forbidden`. `supabase/tests/accounts.sql` prüft Sichtbarkeit, Rechte, Einrichtung, Löschen und Hook und nimmt am Ende alles zurück.

### Anmeldung einrichten

#### 1. Google Cloud

In der [Google Cloud Console](https://console.cloud.google.com) ein Projekt für Zamaric anlegen, dann unter **Google Auth Platform**:

1. **Branding:** App-Name „Zamaric“, Support-E-Mail, Kontakt-E-Mail.
2. **Zielgruppe:** Extern, dann veröffentlichen („In Produktion“). Im Status „Testen“ können sich nur eingetragene Testnutzer anmelden.
3. **Datenzugriff:** Bereiche `openid`, `…/auth/userinfo.email` und `…/auth/userinfo.profile` (die beiden letzten sind schon drin).
4. **Clients**, je „Client erstellen“:
   - **Webanwendung** („Zamaric Supabase“), ohne Weiterleitungs-URIs, die App meldet sich nativ an. Client-ID und Client-Secret kommen in Supabase (siehe 3.), die Client-ID außerdem als `serverClientId` in die App (`AppConfiguration`).
   - **iOS:** Bundle-ID `de.zamaric.app` (Team-ID und App-Store-ID, sobald es sie gibt). Die Client-ID kommt in Supabase und in die App (`AppConfiguration`), die umgekehrte Client-ID (`com.googleusercontent.apps.…`) als URL-Schema in `ios/Runner/Info.plist` der App (`CFBundleURLTypes` → `CFBundleURLSchemes`).
   - **Android**, ein Client je Signaturschlüssel: Paketname `de.zamaric.app` mit dem SHA-1 des Debug-Keystores, ein zweiter mit dem SHA-1 des Release-Keystores. Kommt die App später über Google Play mit Play App Signing, noch einer mit dem SHA-1 des App-Signaturschlüssels aus der Play Console. Die Client-IDs kommen in Supabase.

SHA-1 auslesen (Zeile `SHA1:`), die zweite fragt nach dem Keystore-Passwort:

```bash
keytool -list -v -keystore ~/.android/debug.keystore -alias androiddebugkey -storepass android -keypass android
keytool -list -v -keystore <storeFile aus android/key.properties> -alias <keyAlias aus android/key.properties>
```

Alternativ zeigt `./gradlew signingReport` im Ordner `android/` der App beide.

#### 2. Mailversand (Scaleway Transactional Email)

1. In der Scaleway-Console unter **Transactional Email** die Domain `zamaric.de` hinzufügen.
2. DNS bei Strato:
   - **SPF:** Auf `zamaric.de` darf nur EIN TXT-Eintrag mit `v=spf1` stehen. Den bestehenden von Strato um `include:_spf.tem.scaleway.com` ergänzen, z. B. wird aus `v=spf1 include:smtp.rzone.de ~all` dann `v=spf1 include:smtp.rzone.de include:_spf.tem.scaleway.com ~all`. Steht dort `redirect=smtp.rzone.de`, daraus `include:smtp.rzone.de` machen und `~all` ans Ende setzen. Den genauen Strato-Wert vorher ablesen, das Beispiel ist nur die Form.
   - **DKIM:** TXT-Eintrag mit Name (endet auf `._domainkey`) und Wert aus der Scaleway-Console.
   - **DMARC:** TXT auf `_dmarc.zamaric.de` mit `v=DMARC1; p=none; rua=mailto:<Adresse für Berichte>`. Laufen die Berichte ein paar Wochen sauber, auf `p=quarantine` stellen.
   - MX bleibt bei Strato.

   Danach in Scaleway prüfen lassen, bis die Domain bestätigt ist.
3. SMTP-Zugang: einen API-Schlüssel mit Recht auf Transactional Email anlegen. Benutzername ist die Projekt-ID, Passwort der Secret Key.
4. In Supabase unter **Authentication → SMTP** eigenes SMTP einschalten: Host `smtp.tem.scaleway.com`, Port `587`, Benutzer und Passwort aus 3., Absender `noreply@zamaric.de`, Name „Zamaric“.

#### 3. Supabase Auth

1. **E-Mail** (Authentication → Sign In / Providers → Email): Provider an, „Confirm email“ an. „Email OTP expiration“ 3600 Sekunden (Standard, höchstens 86 400). „Email OTP length“ auf 6 stellen, passend zur App (der Standard ist nicht in jedem Projekt 6).
2. **Mailvorlagen** (Authentication → Emails): Nur der Code, kein Link, denn Link-Scanner der Mailanbieter verbrauchen Links. Im Free-Plan lassen sich die Vorlagen erst mit eigenem SMTP ändern, also nach 2.
   - **Confirm sign up**, Betreff `Dein Code für Zamaric`:

     ```html
     <h2>Willkommen bei Zamaric</h2>
     <p>Dein Bestätigungscode:</p>
     <p style="font-size: 28px; font-weight: bold; letter-spacing: 4px">{{ .Token }}</p>
     <p>Gib ihn in der App ein. Er gilt eine Stunde.</p>
     <p>Hast du dich nicht bei Zamaric registriert, kannst du diese Mail ignorieren.</p>
     ```

   - **Reset password**, Betreff `Dein Code zum Zurücksetzen des Passworts`:

     ```html
     <h2>Passwort zurücksetzen</h2>
     <p>Dein Code:</p>
     <p style="font-size: 28px; font-weight: bold; letter-spacing: 4px">{{ .Token }}</p>
     <p>Gib ihn in der App ein und wähle danach ein neues Passwort. Er gilt eine Stunde.</p>
     <p>Hast du das nicht angefordert, kannst du diese Mail ignorieren. Dein Passwort bleibt dann, wie es ist.</p>
     ```

3. **Google** (Authentication → Sign In / Providers → Google): an. Client IDs: die Web-Client-ID zuerst, dann iOS- und Android-Client-IDs, durch Komma getrennt. Client Secret des Web-Clients. „Skip nonce check“ an (nötig für die native Anmeldung unter iOS).
4. **Hook** (Authentication → Hooks): „Customize Access Token (JWT) Claims“ hinzufügen, Typ Postgres, Schema `public`, Funktion `custom_access_token_hook`. Erst nach der Migration, vorher gibt es die Funktion nicht.
5. **Rate Limits** (Authentication → Rate Limits): Mit eigenem SMTP setzt Supabase das Limit für Mails auf 30 pro Stunde. Wenn sich ein ganzes Ensemble auf einmal registriert, höher stellen, z. B. auf 100. Einen neuen Code gibt es pro Adresse höchstens alle 60 Sekunden.

#### 4. Reihenfolge

1. Migration `20261222120000_accounts` im SQL-Editor ausführen, danach `supabase/tests/accounts.sql`.
2. Hook einschalten (3.4).
3. Storage-Worker deployen (siehe [Einrichten](#einrichten)). Tokens von vor dem Hook haben den Claim noch nicht und bekommen `403`, bis die App sie erneuert (spätestens nach 1 Stunde).
4. App-Build mit Anmeldung. Wer die alte App mit Test-Account hat, braucht danach die neue.

#### 5. Freischalten

Im Dashboard unter Table Editor → `profiles` den Haken `is_approved` setzen, E-Mail und Name stehen daneben. ntfy meldet jede neue Registrierung. Auch neue Admin-Accounts brauchen den Haken, sonst liefert der Storage-Worker ihnen keine Dateien und keine signierten Adressen (`403`). Zum Entziehen den Haken entfernen: In der Datenbank wirkt das sofort, im Storage-Worker spätestens, wenn das Token abläuft (1 Stunde), schon signierte Datei-Adressen gelten bis zu ihrem Ablauf (höchstens 12 Stunden).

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
| `GET` / `HEAD /<bucket>/<pfad>` | Liefert die Datei, mit `Range` (Teilabrufe fürs Streamen, Antwort `206`, ungültiger Bereich `416`), bei `GET` `If-None-Match`/`If-Modified-Since` (`304`) und `If-Match`/`If-Unmodified-Since` (`412`, nicht zwischenspeicherbar). `HEAD` wertet keine Bedingungen aus. Dateiantworten tragen `X-Content-Type-Options: nosniff`. Scheitert R2 ohne `Range`, kommt `502`. Erlaubt mit gültigem Supabase-Login mit Freischaltung im Header `Authorization: Bearer <token>` (ohne Freischaltung `403`) oder mit gültiger Signatur (`?expires=…&signature=…`) |
| `POST /sign` | Body `{"bucket": "audio", "paths": ["…"], "expiresIn": 43200}`. Nur mit gültigem Login mit Freischaltung (ohne `403`). Gibt `{"urls": [{"path", "url", "expiresAt"}]}` zurück. Höchstens 100 Pfade mit je höchstens 512 Zeichen (ohne einzelne Surrogat-Zeichen, sonst `400`), höchstens 12 Stunden gültig. Ein Body über 64 KB wird nicht vollständig gelesen (`413`) |
| `PUT /<bucket>/<name>` | Nur für Admins. Lädt eine Datei hoch, Name `<uuid>.mp3` in `audio` bzw. `<uuid>.pdf` in `sheet_music`, sonst `400` (noch vor der Login-Prüfung). Den Content-Type setzt der Worker. Antwortet `201` mit `{"name", "bytes"}`, `409`, wenn die Datei schon existiert (nie überschreiben, auch nicht bei gleichzeitigen Uploads, weil R2 nur schreibt, wenn der Name noch frei ist) oder schon eine Zeile auf den Namen zeigt (`file_is_referenced`, so lassen sich Dateien nicht nach der Freigabe nachreichen). Die Prüfung läuft vor und nach dem Speichern: zeigt danach eine Zeile auf den Namen, löscht der Worker die Datei wieder (`409`). Speichern und Prüfung danach laufen zusammen über `waitUntil` und werden deshalb auch zu Ende geführt, wenn der Client die Verbindung trennt, sobald die Datei vollständig angekommen ist (innerhalb des Zeitlimits, das Cloudflare `waitUntil` nach einem Abbruch lässt; die Datenbank-Aufrufe brechen vorher nach 10 Sekunden ab und löschen die Datei dann). Scheitert das Löschen, versucht der Worker es ein zweites Mal. `502`, wenn die Datenbank nicht antwortet (nach dem Speichern wird die Datei dann ebenfalls gelöscht), `411` ohne `Content-Length` oder bei leerer Datei. Pflicht ist der Header `X-Content-SHA256` mit der SHA-256 der Datei (64 Hex-Zeichen, sonst `400`). R2 prüft sie beim Speichern und lehnt eine abweichende Datei ab (`502`). In `audio` speichert der Worker nur MP3s mit konstanter Bitrate (siehe [VBR-Sperre](#vbr-sperre)): `413` über 30 MB, `422` bei variabler Bitrate oder ungültiger MP3, `400`, wenn mehr oder weniger Bytes als `Content-Length` ankommen oder der Client vorher abbricht. Noten gehen ungeprüft als Stream nach R2. Höchstens 100 MB pro Datei (Grenze von Cloudflare, darüber `413`, bevor der Worker läuft) |
| `POST /delete` | Nur für Admins. Body `{"bucket": "audio", "names": ["…"]}`, höchstens 64 KB (sonst `413`), höchstens 100 Namen mit je höchstens 512 Zeichen. Löscht nur, was `unused_files(files)` mit der Upload-Zeit aus R2 als unbenutzt meldet. Gibt `{"deleted": ["…"]}` zurück |
| `GET /list/<bucket>` | Nur für Admins. Gibt `{"files": [{"bucket", "name", "bytes", "uploaded_at"}]}` mit allen Dateien des Buckets zurück, im Format, das `unused_files(files)` erwartet |
| `GET` / `HEAD /health` | Antwortet `200` mit `{"ok": true}`, ohne Login und ohne Zugriff auf R2. Die App prüft damit, ob der Worker erreichbar ist (jede Antwort unter `500` zählt als erreichbar, deshalb geht auch ein älterer Worker ohne `/health`, der `404` liefert) |
| `GET /health/storage` | Fragt R2 nach einer festen Datei, die es nicht gibt (`head` auf `health-check` in `audio` und `sheet_music`, beide gleichzeitig), und antwortet `200` mit `{"ok": true}`, sobald R2 geantwortet hat, sonst `502`. Ohne Login, gibt nichts über die Dateien preis. Ein erfolgreicher Test gilt 30 Sekunden, in der Zeit antwortet der Worker ohne R2 (pro Worker-Instanz). Die Entwicklerseite misst damit jede Minute, wie schnell der Speicher antwortet |

Die drei Admin-Endpunkte antworten `401` ohne gültigen Login, `403` ohne Admin-Recht und `502`, wenn Supabase (Login-Schlüssel oder Datenbank) oder R2 nicht erreichbar ist. Auch `GET`/`HEAD` mit Login-Header und `POST /sign` antworten `502` statt `401`, wenn die Login-Schlüssel von Supabase nicht abrufbar sind, damit die App kein abgelaufenes Login vermutet. Ein unbekannter Bucket in `/list/<bucket>` gibt schon vor der Login-Prüfung `404`. Aufrufe an Supabase brechen nach 10 Sekunden ab und zählen dann als nicht erreichbar.

- **Login-Prüfung:** Das Token wird mit dem öffentlichen ECC-Schlüssel des Supabase-Projekts geprüft (`<SUPABASE_URL>/auth/v1/.well-known/jwks.json`, Paket `jose`), dazu Aussteller und Zielgruppe `authenticated`. Tokens ohne `role: authenticated` oder mit `is_anonymous: true` lehnt er ab (`401`). Für Dateien und `/sign` muss außerdem `app_metadata.is_approved` `true` sein (Claim aus dem [Custom Access Token Hook](#accounts-und-anmeldung), `storage-worker/src/token_approval.js`), sonst `403` mit `{"error": "Nicht freigeschaltet"}`. Die Admin-Endpunkte prüfen das nicht. Die Schlüssel gelten 10 Minuten; ein Token mit unbekannter Schlüssel-ID lädt sie neu, aber höchstens alle 30 Sekunden. Der Worker kennt kein Supabase-Geheimnis.
- **Signatur:** HMAC-SHA256 über `<bucket>/<pfad>` und Ablaufzeit, mit dem Worker-Geheimnis `SIGNING_SECRET`. Eine Ablaufzeit mehr als 12 Stunden (plus 1 Minute Toleranz) in der Zukunft wird abgelehnt, auch wenn die Signatur stimmt.
- **Rechte:** Jeder Freigeschaltete darf jede Datei lesen. Die Regel aus Supabase (nur freigegebene Songs, Admins alles) gilt im Worker noch nicht. Ein Entzug der Freischaltung wirkt hier erst, wenn das Token abläuft (1 Stunde), schon signierte Adressen gelten bis zu ihrem Ablauf (höchstens 12 Stunden). Hochladen, Löschen und die Liste prüft der Worker über `rpc/is_admin` mit dem Token des Nutzers, beim Hochladen zusätzlich über `rpc/file_is_referenced`, dass noch keine Zeile auf den Namen zeigt. Signierte Adressen reichen dafür nicht.
- **Logs:** Die Worker-Logs sind aus (`observability.enabled = false`), damit keine signierten Adressen gespeichert werden.

### VBR-Sperre

Feste Regel: Im Bucket `audio` landet nie eine MP3 mit variabler Bitrate, egal welches Werkzeug sie hochlädt. Die Sperre greift bei jedem Upload über den Worker; direkte Schreibzugriffe auf R2 (rclone, Cloudflare-Dashboard, `wrangler r2 object put`) umgehen sie und sind nicht erlaubt. Deshalb prüft der Worker jede MP3 bei `PUT /audio/<name>`, bevor er sie speichert, zusätzlich zu den Prüfungen im Upload-Tool und in der Umwandlung der Entwicklerseite.

- **Ablauf:** Nach Login, `Content-Length`, Prüfsummen-Header und den beiden `409`-Prüfungen liest der Worker die Datei mit `request.arrayBuffer()` ganz in den Speicher; weicht die Länge von `Content-Length` ab, gibt er `400`. Größer als 30 MB (`maximumAudioUploadBytes` = 31 457 280 Bytes) lehnt er schon anhand von `Content-Length` mit `413` ab, ohne den Body zu lesen. Die Grenze kommt vom CPU-Limit von Cloudflare Workers Free (10 ms pro Anfrage), in dem Lesen und Prüfen der ganzen Datei bleiben müssen. Nach dem ersten Deploy einmal eine große CBR-Datei (nahe 30 MB) hochladen und im Cloudflare-Dashboard unter Workers → `zamaric-storage` → Metrics die CPU-Zeit ansehen; liegt sie nahe 10 ms, muss die Grenze sinken oder der Plan wechseln. Erst nach der Prüfung geht die Datei mit denselben Optionen wie Noten nach R2 (nie überschreiben, Content-Type, `sha256`), danach folgt die zweite Prüfung über `file_is_referenced`.
- **Regel:** Variable Bitrate heißt: die Layer-III-Frames haben mehr als eine Bitrate. Gezählt werden nur Frames mit derselben MPEG-Version und Abtastrate wie der erste; ID3v2-Tags vorn (auch mit Footer) und ein Xing-, Info- oder VBRI-Kopf-Frame am Anfang zählen nicht mit, so geht auch eine CBR-Datei mit LAME- oder Lavf-Info-Frame in anderer Bitrate durch. Hinter dem ersten Frame zählt er Abweichungen über die ganze Datei: jeden Frame einer anderen MPEG-Version oder Abtastrate (hinter dem an der berechneten Länge ein gültiger Frame-Kopf oder das Dateiende steht), jedes ID3v2- oder APE-Tag, auch am Dateiende (als Ganzes über seine angegebene Größe übersprungen, ohne den Inhalt zu durchsuchen; nur wenn diese Größe innerhalb der Datei auf einem Frame-Kopf, einem weiteren Tag, dem Dateiende oder einem ID3v1-Tag am Ende endet, sonst zählt es wie Müll; Nullbytes direkt hinter der angegebenen Größe, bis 4096, gehören noch zum Tag, geprüft wird dann das erste Byte dahinter), jede Lücke aus Müll vor dem nächsten Frame oder Tag (die Suche nimmt jedes Format) und jeden Frame-Kopf, den die Suche dabei überspringt, auch am Dateiende: Layer III und freies Format einzeln, Layer I/II nur, wenn an ihrer berechneten Länge wieder ein Frame-Kopf oder das Dateiende steht (lose Köpfe in kaputten Bytes zählen so seltener). Nur ein ID3v1-Tag am Ende zählt nicht. Ein Frame im eigenen Format, der über das Dateiende reicht, gilt als abgeschnitten: Steht hinter seinem Kopf noch ein verketteter Frame, zählen sein Kopf, die Lücke bis dorthin und die Frame-Köpfe darin wie oben, und der Scan geht dort weiter; sonst zählt er selbst nicht, wohl aber die Frame-Köpfe hinter ihm. Mehr als 2 Abweichungen gelten als ungültige MP3, sonst könnte ein VBR-Rumpf hinter Frames in anderem Format oder Layer oder zwischen Müll-Bytes als CBR durchgehen; saubere Exporte haben keine, zwei aneinandergehängte Dateien mit ID3v1 und ID3v2 dazwischen zwei. Mehr als eine Bitrate gibt `422` („MP3 mit variabler Bitrate“), kein Layer-III-Frame (auch: erster Frame nicht in den ersten 64 KB hinter den Tags) oder mehr als 2 Abweichungen `422` („Ungültige MP3-Datei“).
- **Scanner:** `storage-worker/src/mp3_bitrate_scan.js`, eine genaue Übertragung von `shared/mp3_bitrate_scan.py` aus `zamaric-toolchain`. Ändert sich die Regel dort, muss sie hier mitziehen. Ein reines JavaScript-Modul ohne Abhängigkeiten mit den Typen in `mp3_bitrate_scan.d.ts`: Wrangler bündelt die `.js`-Datei, `tsc` liest die Typen aus der `.d.ts` (`allowJs` bleibt aus), und die Tests laufen ohne Build-Schritt.
- **Tests:** `node test/mp3_bitrate_scan.test.js` im Ordner `storage-worker/` (geht auch mit `jsc -m` von macOS, `/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc`). Sie liegen außerhalb von `src/`, damit weder `tsc` noch Wrangler sie anfassen.

### Einrichten

Im Ordner `storage-worker/`:

```bash
npm ci
npm run typecheck
node test/mp3_bitrate_scan.test.js
node test/token_approval.test.js
npx wrangler login
npx wrangler secret put SIGNING_SECRET   # z. B. Ausgabe von: openssl rand -hex 32
npx wrangler deploy
```

- `SUPABASE_URL` und `SUPABASE_PUBLISHABLE_KEY` stehen als normale Variablen in `wrangler.toml`. Sie sind kein Geheimnis und stehen auch in der App.
- `SIGNING_SECRET` liegt nur bei Cloudflare, nie im Repo. Für `npx wrangler dev` gehört es in `storage-worker/.dev.vars`, die von Git ignoriert wird.
- Nach dem Deploy nennt Wrangler die Adresse `https://zamaric-storage.<subdomain>.workers.dev`.
- `npm run typecheck` prüft die Typen und muss vor jedem Deploy ohne Fehler durchlaufen, ebenso die Tests des MP3-Scanners (siehe [VBR-Sperre](#vbr-sperre)) und der Freischaltung (`test/token_approval.test.js`, geht auch mit `jsc -m`).
