-- Prüft den Schalter der Wartezeit aus 20261219120000_release_delay_switch.
-- Im SQL-Editor als Ganzes ausführen. Legt Testsongs an und nimmt am Ende alles
-- zurück (rollback), auch die Nachrichten an ntfy: pg_net sendet erst nach einem Commit.
-- Läuft er ohne Fehler durch, sind alle Fälle bestanden. Sonst steht der Fall in der Meldung.
begin;

create function pg_temp.check_case(is_passed boolean, label text)
returns void
language plpgsql
as $$
begin
    if is_passed is not true then
        raise exception 'Nicht bestanden: %', label;
    end if;
end;
$$;

create function pg_temp.sign_in(user_id uuid)
returns void
language sql
as $$
    select set_config('request.jwt.claims', json_build_object('sub', user_id, 'role', 'authenticated')::text, true),
        set_config('request.jwt.claim.sub', user_id::text, true);
$$;

create function pg_temp.build_playback(file_name text)
returns jsonb
language sql
as $$
    select jsonb_build_array(jsonb_build_object(
        'type', 'Normal', 'path', file_name, 'duration_ms', 60000, 'sha256', repeat('a', 64),
        'instrument_mode', 'all', 'instrument_ids', '[]'::jsonb, 'letters', '[]'::jsonb
    ));
$$;

create function pg_temp.upload_song(wanted_at timestamptz)
returns bigint
language sql
as $$
    select public.import_song(jsonb_build_object(
        'category_id', (select min(id) from public.category),
        'song_name', 'Schaltertest ' || gen_random_uuid(),
        'release_at', wanted_at, 'publisher_name', null, 'publisher_url', null,
        'count_ins', '[]'::jsonb, 'sheet_music', '[]'::jsonb,
        'playbacks', pg_temp.build_playback(gen_random_uuid() || '.mp3')
    ));
$$;

create function pg_temp.change_song(target_song_id bigint, file_name text, wanted_at timestamptz)
returns timestamptz
language sql
as $$
    select public.update_song(jsonb_build_object(
        'song_id', target_song_id, 'release_at', wanted_at, 'publisher_name', null, 'publisher_url', null,
        'count_ins', '[]'::jsonb, 'sheet_music', '[]'::jsonb,
        'playbacks', pg_temp.build_playback(file_name)
    ));
$$;

do $$
declare
    admin_id uuid;
    outsider_id uuid := gen_random_uuid();
    original_role text := current_setting('role');
    should_wait boolean;
    later_date timestamptz := now() + interval '3 days';
    released_song_id bigint;
    tested_song_id bigint;
    tested_song public.song;
    release_before timestamptz;
    returned_release timestamptz;
    live_playback_id bigint;
    live_path text;
    new_path text;
    version_before text;
    version_after text;
    visible_count integer;
    refused_count integer;
    latest_title text;
begin
    select id into admin_id from public.admin limit 1;
    perform pg_temp.check_case(admin_id is not null, 'es gibt einen Admin');
    perform pg_temp.sign_in(admin_id);

    -- Normaler Account, seit 20261222120000_accounts nur mit Freischaltung
    insert into auth.users (id) values (outsider_id);
    update public.profiles set is_approved = true where id = outsider_id;

    -- aus, an, wieder aus
    foreach should_wait in array array[false, true, false] loop
        update private.release_setting set is_delay_active = should_wait where id;
        perform pg_temp.check_case(public.is_release_delay_active() = should_wait, 'die Website bekommt den Stand des Schalters');

        -- Neuer Song, frühestmöglich
        tested_song_id := pg_temp.upload_song(null);
        select * into tested_song from public.song where id = tested_song_id;
        select title into latest_title from public.notification order by id desc limit 1;
        if should_wait then
            perform pg_temp.check_case(tested_song.release_at >= tested_song.created_at + interval '24 hours', 'an: neuer Song wartet mindestens 24 Stunden');
            perform pg_temp.check_case(to_char(tested_song.release_at at time zone 'Europe/Berlin', 'HH24:MI:SS') = '04:00:00', 'an: neuer Song kommt um 4 Uhr');
            perform pg_temp.check_case(latest_title = 'Neuer Song wartet auf Freigabe', 'an: alte Nachricht zum neuen Song');
        else
            perform pg_temp.check_case(tested_song.release_at = tested_song.created_at, 'aus: neuer Song ist sofort frei');
            perform pg_temp.check_case(latest_title = 'Neuer Song sofort freigegeben', 'aus: Nachricht zum sofort freigegebenen Song');
        end if;

        -- Neuer Song mit späterem Tag
        tested_song_id := pg_temp.upload_song(later_date);
        select * into tested_song from public.song where id = tested_song_id;
        perform pg_temp.check_case(
            tested_song.release_at >= later_date and tested_song.release_at <= later_date + interval '25 hours'
                and to_char(tested_song.release_at at time zone 'Europe/Berlin', 'HH24:MI') = '04:00',
            'neuer Song wartet auf den gewählten Tag'
        );

        -- Änderung an diesem wartenden Song: gilt sofort, der spätere Termin bleibt
        release_before := tested_song.release_at;
        new_path := gen_random_uuid() || '.mp3';
        returned_release := pg_temp.change_song(tested_song_id, new_path, null);
        perform pg_temp.check_case(returned_release = release_before, 'Änderung am wartenden Song lässt den späteren Termin stehen');
        perform pg_temp.check_case(
            (select count(*) = 1 and bool_and(path = new_path and release_at is null) from public.playback where song_id = tested_song_id),
            'Änderung am wartenden Song gilt sofort'
        );

        -- Änderung an einem Song, der in einer Stunde frei würde
        update public.song set release_at = now() + interval '1 hour' where id = tested_song_id;
        returned_release := pg_temp.change_song(tested_song_id, gen_random_uuid() || '.mp3', null);
        if should_wait then
            perform pg_temp.check_case(returned_release >= now() + interval '24 hours', 'an: Änderung schiebt den nahen Termin um 24 Stunden');
        else
            perform pg_temp.check_case(returned_release = now() + interval '1 hour', 'aus: Änderung lässt den nahen Termin stehen');
        end if;

        -- Freigegebener Song als Vorlage für Änderungen
        released_song_id := pg_temp.upload_song(null);
        update public.song set release_at = now() - interval '1 day' where id = released_song_id;
        select id, path into live_playback_id, live_path from public.playback where song_id = released_song_id;

        -- Änderung am freigegebenen Song, frühestmöglich
        perform pg_temp.sign_in(outsider_id);
        perform set_config('role', 'authenticated', true);
        version_before := public.content_version()::text;
        perform set_config('role', original_role, true);
        perform pg_temp.sign_in(admin_id);

        new_path := gen_random_uuid() || '.mp3';
        returned_release := pg_temp.change_song(released_song_id, new_path, null);
        select title into latest_title from public.notification order by id desc limit 1;

        perform pg_temp.sign_in(outsider_id);
        perform set_config('role', 'authenticated', true);
        version_after := public.content_version()::text;
        select count(*) into visible_count from public.playback where song_id = released_song_id and path = new_path;
        perform set_config('role', original_role, true);
        perform pg_temp.sign_in(admin_id);

        if should_wait then
            perform pg_temp.check_case(returned_release >= now() + interval '24 hours', 'an: Änderung wartet mindestens 24 Stunden');
            perform pg_temp.check_case((select path = live_path from public.playback where id = live_playback_id), 'an: alter Stand bleibt sichtbar');
            perform pg_temp.check_case(visible_count = 0, 'an: normale Nutzer sehen die Änderung nicht');
            perform pg_temp.check_case(version_after = version_before, 'an: die App hat nichts abzugleichen');
            perform pg_temp.check_case(latest_title = 'Song geändert, wartet auf Freigabe', 'an: alte Nachricht zur Änderung');
        else
            perform pg_temp.check_case(returned_release = now(), 'aus: Änderung ist sofort frei');
            perform pg_temp.check_case((select path = new_path from public.playback where id = live_playback_id), 'aus: die Zeile behält ihre ID und zeigt auf die neue Datei');
            perform pg_temp.check_case((select count(*) = 1 from public.playback where song_id = released_song_id), 'aus: keine wartende Zeile bleibt übrig');
            perform pg_temp.check_case(visible_count = 1, 'aus: normale Nutzer sehen die Änderung');
            perform pg_temp.check_case(version_after <> version_before, 'aus: die App bemerkt die Änderung');
            perform pg_temp.check_case(latest_title = 'Song geändert, sofort freigegeben', 'aus: Nachricht zur sofortigen Änderung');
        end if;

        -- Änderung am freigegebenen Song mit späterem Tag
        select path into live_path from public.playback where id = live_playback_id;
        returned_release := pg_temp.change_song(released_song_id, gen_random_uuid() || '.mp3', later_date);
        perform pg_temp.check_case(returned_release >= later_date, 'Änderung wartet auf den gewählten Tag');
        perform pg_temp.check_case((select path = live_path from public.playback where id = live_playback_id), 'bis dahin bleibt der alte Stand');
        perform pg_temp.check_case(
            exists (select 1 from public.pending_releases() where song_id = released_song_id and not is_new_song and playbacks = 1),
            'die Änderung steht in der Warteliste'
        );

        -- Ohne Admin-Recht geht nichts
        perform pg_temp.sign_in(outsider_id);
        refused_count := 0;
        begin
            perform pg_temp.upload_song(null);
        exception when raise_exception then
            refused_count := refused_count + (sqlerrm = 'forbidden')::integer;
        end;
        begin
            perform pg_temp.change_song(released_song_id, gen_random_uuid() || '.mp3', null);
        exception when raise_exception then
            refused_count := refused_count + (sqlerrm = 'forbidden')::integer;
        end;
        begin
            perform public.is_release_delay_active();
        exception when raise_exception then
            refused_count := refused_count + (sqlerrm = 'forbidden')::integer;
        end;
        begin
            perform * from public.pending_releases();
        exception when raise_exception then
            refused_count := refused_count + (sqlerrm = 'forbidden')::integer;
        end;
        perform pg_temp.check_case(refused_count = 4, 'ohne Admin-Recht kommt überall forbidden');
        perform pg_temp.sign_in(admin_id);
    end loop;

    -- Feste Zeiten: an rechnet wie vor der Migration
    update private.release_setting set is_delay_active = true where id;
    perform pg_temp.check_case(private.release_time('2026-12-19 03:00+01', null) = '2026-12-20 04:00+01', 'an: Upload um 3 Uhr');
    perform pg_temp.check_case(private.release_time('2026-12-19 04:00+01', null) = '2026-12-20 04:00+01', 'an: Upload um 4 Uhr');
    perform pg_temp.check_case(private.release_time('2026-12-19 10:00+01', null) = '2026-12-21 04:00+01', 'an: Upload um 10 Uhr');
    perform pg_temp.check_case(private.release_time('2026-12-19 10:00+01', '2026-12-24 04:00+01') = '2026-12-24 04:00+01', 'an: gewählter Tag');

    -- Ausführungsrechte und Sperre der Tabelle
    perform pg_temp.check_case(
        (select bool_and(has_function_privilege('authenticated', name, 'execute') and not has_function_privilege('anon', name, 'execute'))
            from unnest(array['public.import_song(jsonb)', 'public.update_song(jsonb)', 'public.is_release_delay_active()', 'public.pending_releases()']) as name),
        'nur Angemeldete dürfen die öffentlichen Funktionen aufrufen'
    );
    perform pg_temp.check_case(
        (select not bool_or(has_table_privilege(role_name, 'private.release_setting', privilege))
            from unnest(array['anon', 'authenticated']) as role_name, unnest(array['select', 'insert', 'update', 'delete']) as privilege),
        'über die API ist der Schalter weder lesbar noch änderbar'
    );

    -- Fehlt die Zeile, gilt die Wartezeit
    delete from private.release_setting where id;
    perform pg_temp.check_case(private.is_release_delay_active(), 'ohne Zeile gilt die Wartezeit');
end;
$$;

rollback;
