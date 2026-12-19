-- Prüft die 24 Stunden für ersetzte Dateien aus 20261219150000_replaced_file_retention.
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

create function pg_temp.build_audio_path()
returns text
language sql
as $$
    select gen_random_uuid() || '.mp3';
$$;

create function pg_temp.build_files(playback_path text, count_in_path text, sheet_path text)
returns jsonb
language sql
as $$
    select jsonb_build_object(
        'playbacks', jsonb_build_array(jsonb_build_object(
            'type', 'Normal', 'path', playback_path, 'duration_ms', 60000, 'sha256', repeat('a', 64),
            'instrument_mode', 'all', 'instrument_ids', '[]'::jsonb, 'letters', '[]'::jsonb
        )),
        'count_ins', jsonb_build_array(jsonb_build_object(
            'name', '4-4', 'path', count_in_path, 'duration_ms', 4000, 'sha256', repeat('b', 64)
        )),
        'sheet_music', jsonb_build_array(jsonb_build_object(
            'part_id', (select min(id) from public.part), 'level_id', (select min(id) from public.level),
            'path', sheet_path, 'sha256', repeat('c', 64)
        ))
    );
$$;

create function pg_temp.upload_song(files jsonb, wanted_at timestamptz)
returns bigint
language sql
as $$
    select public.import_song(files || jsonb_build_object(
        'category_id', (select min(id) from public.category),
        'song_name', 'Aufbewahrungstest ' || gen_random_uuid(),
        'release_at', wanted_at, 'publisher_name', null, 'publisher_url', null
    ));
$$;

create function pg_temp.change_song(target_song_id bigint, files jsonb)
returns timestamptz
language sql
as $$
    select public.update_song(files || jsonb_build_object(
        'song_id', target_song_id, 'release_at', null, 'publisher_name', null, 'publisher_url', null
    ));
$$;

-- Wie viele der Dateien das Aufräumen löschen dürfte, wenn sie vor [file_age] hochgeladen wurden
create function pg_temp.count_unused(file_names text[], file_age interval default interval '10 days')
returns bigint
language sql
as $$
    select count(*)
    from public.unused_files((
        select jsonb_agg(jsonb_build_object(
            'bucket', case when file_name like '%.pdf' then 'sheet_music' else 'audio' end,
            'name', file_name,
            'uploaded_at', now() - file_age
        ))
        from unnest(file_names) as file_name
    ));
$$;

create function pg_temp.count_remembered(file_names text[])
returns bigint
language sql
as $$
    select count(*) from private.replaced_file where path = any (file_names);
$$;

create function pg_temp.age_records(file_names text[], record_age interval)
returns void
language sql
as $$
    update private.replaced_file set replaced_at = now() - record_age where path = any (file_names);
$$;

-- Die Liste und die drei Blöcke zum Zurückholen stehen so auch in der README
create function pg_temp.list_restorable(file_names text[])
returns table (song text, table_name text, entry text, path text)
language sql
as $$
    select
        song.name,
        replaced.table_name,
        coalesce(playback.type, count_in.name, concat_ws(' ', part.name, part.transposition, level.name)),
        replaced.path
    from private.replaced_file as replaced
    left join public.playback on replaced.table_name = 'playback' and playback.id = replaced.row_id
    left join public.count_in on replaced.table_name = 'count_in' and count_in.id = replaced.row_id
    left join public.sheet_music on replaced.table_name = 'sheet_music' and sheet_music.id = replaced.row_id
    left join public.part on part.id = sheet_music.part_id
    left join public.level on level.id = sheet_music.level_id
    left join public.song on song.id = coalesce(playback.song_id, count_in.song_id, sheet_music.song_id)
    left join public.category on category.id = song.category_id
    where replaced.replaced_at > now() - interval '24 hours'
        and replaced.path = any (file_names);
$$;

create function pg_temp.restore_playback(file_path text)
returns bigint
language sql
as $$
    with restored as (
        update public.playback
        set path = replaced.path, sha256 = replaced.sha256, duration_ms = replaced.duration_ms
        from private.replaced_file as replaced, public.song
        where replaced.path = file_path
            and replaced.table_name = 'playback'
            and replaced.replaced_at > now() - interval '24 hours'
            and playback.id = replaced.row_id
            and song.id = playback.song_id
            and playback.release_at is null
            and not exists (select 1 from public.playback as pending where pending.replaces_id = playback.id)
            and not exists (select 1 from public.letter where letter.playback_id = playback.id and letter.position_ms > replaced.duration_ms)
        returning song.name as song, playback.type, playback.path
    )
    select count(*) from restored;
$$;

create function pg_temp.restore_count_in(file_path text)
returns bigint
language sql
as $$
    with restored as (
        update public.count_in
        set path = replaced.path, sha256 = replaced.sha256, duration_ms = replaced.duration_ms
        from private.replaced_file as replaced, public.song
        where replaced.path = file_path
            and replaced.table_name = 'count_in'
            and replaced.replaced_at > now() - interval '24 hours'
            and count_in.id = replaced.row_id
            and song.id = count_in.song_id
            and count_in.release_at is null
            and not exists (select 1 from public.count_in as pending where pending.replaces_id = count_in.id)
        returning song.name as song, count_in.name, count_in.path
    )
    select count(*) from restored;
$$;

create function pg_temp.restore_sheet_music(file_path text)
returns bigint
language sql
as $$
    with restored as (
        update public.sheet_music
        set path = replaced.path, sha256 = replaced.sha256
        from private.replaced_file as replaced, public.song, public.part
        where replaced.path = file_path
            and replaced.table_name = 'sheet_music'
            and replaced.replaced_at > now() - interval '24 hours'
            and sheet_music.id = replaced.row_id
            and song.id = sheet_music.song_id
            and part.id = sheet_music.part_id
            and sheet_music.release_at is null
        returning song.name as song, part.name, part.transposition, sheet_music.path
    )
    select count(*) from restored;
$$;

do $$
declare
    admin_id uuid;
    outsider_id uuid := gen_random_uuid();
    original_role text := current_setting('role');
    should_wait boolean;
    tested_song_id bigint;
    tested_playback_id bigint;
    first_paths text[];
    second_paths text[];
    third_paths text[];
    latest_paths text[];
    waiting_test_path text;
    is_refused boolean;
begin
    select id into admin_id from public.admin limit 1;
    perform pg_temp.check_case(admin_id is not null, 'es gibt einen Admin');
    perform pg_temp.sign_in(admin_id);

    foreach should_wait in array array[false, true] loop
        update private.release_setting set is_delay_active = should_wait where id;
        first_paths := array[pg_temp.build_audio_path(), pg_temp.build_audio_path(), gen_random_uuid() || '.pdf'];
        second_paths := array[pg_temp.build_audio_path(), pg_temp.build_audio_path(), gen_random_uuid() || '.pdf'];
        third_paths := array[pg_temp.build_audio_path(), pg_temp.build_audio_path(), gen_random_uuid() || '.pdf'];

        tested_song_id := pg_temp.upload_song(pg_temp.build_files(first_paths[1], first_paths[2], first_paths[3]), null);
        update public.song set release_at = now() - interval '1 day' where id = tested_song_id;
        perform pg_temp.check_case(pg_temp.count_unused(first_paths) = 0, 'Dateien in Gebrauch sind nicht unbenutzt');
        perform pg_temp.check_case(pg_temp.count_unused(second_paths) = 3, 'Dateien ohne Zeile sind nach 1 Stunde unbenutzt');
        perform pg_temp.check_case(pg_temp.count_unused(second_paths, interval '59 minutes') = 0, 'vor 1 Stunde ist keine Datei unbenutzt');

        perform pg_temp.change_song(tested_song_id, pg_temp.build_files(second_paths[1], second_paths[2], second_paths[3]));
        if should_wait then
            -- Verworfene wartende Änderung
            perform pg_temp.change_song(tested_song_id, pg_temp.build_files(third_paths[1], third_paths[2], third_paths[3]));
            perform pg_temp.check_case(pg_temp.count_unused(second_paths) = 0, 'verworfene Änderung: Dateien sind geschützt');
            perform pg_temp.check_case(pg_temp.count_remembered(second_paths) = 3, 'verworfene Änderung: Dateien sind gemerkt');
            perform pg_temp.check_case(pg_temp.count_remembered(first_paths || third_paths) = 0, 'sichtbare und wartende Dateien sind nicht gemerkt');

            -- Zurückholen, während eine Änderung wartet
            waiting_test_path := pg_temp.build_audio_path();
            select id into tested_playback_id from public.playback where song_id = tested_song_id and release_at is null;
            insert into private.replaced_file (path, table_name, row_id, sha256, duration_ms, replaced_at)
            values (waiting_test_path, 'playback', tested_playback_id, repeat('e', 64), 60000, now());
            perform pg_temp.check_case(pg_temp.restore_playback(waiting_test_path) = 0, 'wartende Änderung: Zurückholen ändert nichts');
            delete from private.replaced_file where path = waiting_test_path;

            -- Freigabe durch den Cron-Job
            update public.playback set release_at = now() where song_id = tested_song_id and release_at is not null;
            update public.count_in set release_at = now() where song_id = tested_song_id and release_at is not null;
            update public.sheet_music set release_at = now() where song_id = tested_song_id and release_at is not null;
            perform private.apply_due_song_changes();
            perform pg_temp.check_case(
                (select path = third_paths[1] from public.playback where song_id = tested_song_id),
                'der Cron-Job übernimmt die Änderung'
            );
            perform pg_temp.check_case(pg_temp.count_remembered(third_paths) = 0, 'freigegebene Dateien sind nicht mehr gemerkt');
        else
            perform pg_temp.check_case(
                (select path = second_paths[1] from public.playback where song_id = tested_song_id),
                'die Änderung gilt sofort'
            );
            perform pg_temp.check_case(pg_temp.count_remembered(second_paths) = 0, 'neue Dateien sind nicht gemerkt');
        end if;

        perform pg_temp.check_case(pg_temp.count_unused(first_paths) = 0, 'ersetzte Dateien sind direkt danach geschützt');
        perform pg_temp.check_case(
            (select count(*) = 3 and bool_and(case replaced.table_name
                when 'playback' then replaced.duration_ms = 60000 and replaced.sha256 = repeat('a', 64)
                    and replaced.row_id = (select id from public.playback where song_id = tested_song_id)
                when 'count_in' then replaced.duration_ms = 4000 and replaced.sha256 = repeat('b', 64)
                    and replaced.row_id = (select id from public.count_in where song_id = tested_song_id)
                else replaced.duration_ms is null and replaced.sha256 = repeat('c', 64)
                    and replaced.row_id = (select id from public.sheet_music where song_id = tested_song_id)
            end)
            from private.replaced_file as replaced where replaced.path = any (first_paths)),
            'der Eintrag nennt die sichtbare Zeile und den alten Stand'
        );
        perform pg_temp.age_records(first_paths, interval '23 hours 59 minutes');
        perform pg_temp.check_case(pg_temp.count_unused(first_paths) = 0, 'kurz vor 24 Stunden noch geschützt');
        perform pg_temp.age_records(first_paths, interval '24 hours');
        perform pg_temp.check_case(pg_temp.count_unused(first_paths) = 3, 'nach 24 Stunden frei');

        -- Abgelaufene Einträge verschwinden, die Dateien bleiben frei
        perform pg_temp.age_records(second_paths, interval '1 hour');
        perform private.forget_expired_replaced_files();
        perform pg_temp.check_case(pg_temp.count_remembered(first_paths) = 0, 'abgelaufene Einträge sind gelöscht');
        perform pg_temp.check_case(pg_temp.count_remembered(second_paths) = case when should_wait then 3 else 0 end, 'laufende Einträge bleiben');
        perform pg_temp.check_case(pg_temp.count_unused(first_paths) = 3, 'ohne Eintrag bleiben die Dateien frei');
    end loop;

    -- Änderung an einem wartenden Song
    first_paths := array[pg_temp.build_audio_path(), pg_temp.build_audio_path(), gen_random_uuid() || '.pdf'];
    second_paths := array[pg_temp.build_audio_path(), pg_temp.build_audio_path(), gen_random_uuid() || '.pdf'];
    tested_song_id := pg_temp.upload_song(pg_temp.build_files(first_paths[1], first_paths[2], first_paths[3]), now() + interval '3 days');
    perform pg_temp.change_song(tested_song_id, pg_temp.build_files(second_paths[1], second_paths[2], second_paths[3]));
    perform pg_temp.check_case(pg_temp.count_unused(first_paths) = 0, 'wartender Song: ersetzte Dateien sind geschützt');
    perform pg_temp.check_case(pg_temp.count_remembered(first_paths) = 3, 'wartender Song: ersetzte Dateien sind gemerkt');

    -- Nach zwei Änderungen die erste Fassung zurückholen
    latest_paths := array[pg_temp.build_audio_path(), pg_temp.build_audio_path(), gen_random_uuid() || '.pdf'];
    perform pg_temp.change_song(tested_song_id, pg_temp.build_files(latest_paths[1], latest_paths[2], latest_paths[3]));
    select id into tested_playback_id from public.playback where song_id = tested_song_id;
    perform pg_temp.check_case(
        (select count(*) = 6
                and bool_and(restorable.song = (select name from public.song where id = tested_song_id))
                and bool_and(case restorable.table_name
                    when 'playback' then restorable.entry = 'Normal'
                    when 'count_in' then restorable.entry = '4-4'
                    else restorable.entry <> ''
                end)
            from pg_temp.list_restorable(first_paths || second_paths) as restorable),
        'die Liste nennt beide alten Fassungen mit Song und Eintrag'
    );
    insert into public.letter (playback_id, name, position_ms, count_in_id)
    values (tested_playback_id, 'A', 60001, (select id from public.count_in where song_id = tested_song_id));
    perform pg_temp.check_case(pg_temp.restore_playback(first_paths[1]) = 0, 'Buchstabe hinter dem alten Ende: Zurückholen ändert nichts');
    update public.letter set position_ms = 60000 where playback_id = tested_playback_id;
    perform pg_temp.check_case(pg_temp.restore_playback(first_paths[1]) = 1, 'Playback zurückgeholt');
    delete from public.letter where playback_id = tested_playback_id;
    perform pg_temp.check_case(pg_temp.restore_count_in(first_paths[2]) = 1, 'Einzähler zurückgeholt');
    perform pg_temp.check_case(pg_temp.restore_sheet_music(first_paths[3]) = 1, 'Noten zurückgeholt');
    perform pg_temp.check_case(
        (select path = first_paths[1] and sha256 = repeat('a', 64) and duration_ms = 60000 from public.playback where song_id = tested_song_id)
            and (select path = first_paths[2] and sha256 = repeat('b', 64) and duration_ms = 4000 from public.count_in where song_id = tested_song_id)
            and (select path = first_paths[3] and sha256 = repeat('c', 64) from public.sheet_music where song_id = tested_song_id),
        'die erste Fassung ist zurück'
    );
    perform pg_temp.check_case(pg_temp.count_remembered(first_paths) = 0, 'wieder benutzte Dateien sind nicht mehr gemerkt');
    perform pg_temp.check_case(pg_temp.count_remembered(second_paths || latest_paths) = 6, 'die abgelösten Dateien sind gemerkt');
    perform pg_temp.check_case(pg_temp.count_unused(first_paths || second_paths || latest_paths) = 0, 'alle drei Fassungen bleiben liegen');
    perform pg_temp.age_records(second_paths, interval '24 hours');
    perform pg_temp.check_case(
        pg_temp.restore_playback(second_paths[1]) + pg_temp.restore_count_in(second_paths[2]) + pg_temp.restore_sheet_music(second_paths[3]) = 0,
        'nach 24 Stunden lässt sich nichts mehr zurückholen'
    );

    -- Original einer Umwandlung: 14 Tage und 1 Stunde wie bisher
    third_paths := array[pg_temp.build_audio_path()];
    perform public.apply_audio_conversion('playback', tested_playback_id, first_paths[1], third_paths[1], repeat('d', 64), 60000, repeat('a', 64));
    perform pg_temp.age_records(first_paths[1:1], interval '25 hours');
    perform pg_temp.check_case(pg_temp.count_unused(first_paths[1:1]) = 0, 'Original bleibt nach 24 Stunden geschützt');
    update public.audio_conversion set converted_at = now() - interval '14 days 30 minutes' where source_path = first_paths[1];
    perform pg_temp.check_case(pg_temp.count_unused(first_paths[1:1]) = 0, 'Original bleibt bis 14 Tage und 1 Stunde geschützt');
    update public.audio_conversion set converted_at = now() - interval '14 days 1 hour' where source_path = first_paths[1];
    perform pg_temp.check_case(pg_temp.count_unused(first_paths[1:1]) = 1, 'Original ist danach frei');

    -- Gelöschter Song
    delete from public.playback where song_id = tested_song_id;
    delete from public.sheet_music where song_id = tested_song_id;
    delete from public.song where id = tested_song_id;
    perform pg_temp.check_case(
        pg_temp.count_unused(array[third_paths[1], first_paths[2], first_paths[3]]) = 0,
        'Dateien eines gelöschten Songs sind geschützt'
    );
    perform pg_temp.age_records(array[third_paths[1], first_paths[2], first_paths[3]], interval '25 hours');
    perform pg_temp.check_case(
        pg_temp.count_unused(array[third_paths[1], first_paths[2], first_paths[3]]) = 3,
        'Dateien eines gelöschten Songs sind nach 24 Stunden frei'
    );

    -- Ohne Admin-Recht geht nichts
    perform pg_temp.sign_in(outsider_id);
    perform pg_temp.check_case(
        pg_temp.count_unused(array[third_paths[1], first_paths[2], first_paths[3]]) = 0,
        'ohne Admin-Recht ist die Liste der unbenutzten Dateien leer'
    );
    is_refused := false;
    perform set_config('role', 'authenticated', true);
    begin
        perform 1 from private.replaced_file;
    exception when insufficient_privilege then
        is_refused := true;
    end;
    perform set_config('role', original_role, true);
    perform pg_temp.check_case(is_refused, 'Angemeldete können die Tabelle nicht lesen');
    perform pg_temp.check_case(
        (select not bool_or(has_table_privilege(role_name, 'private.replaced_file', privilege))
            from unnest(array['anon', 'authenticated']) as role_name, unnest(array['select', 'insert', 'update', 'delete']) as privilege),
        'über die API ist die Tabelle weder lesbar noch änderbar'
    );
    perform pg_temp.check_case(
        (select not bool_or(has_function_privilege(role_name, name, 'execute'))
            from unnest(array['anon', 'authenticated']) as role_name, unnest(array[
                'private.remember_replaced_file()',
                'private.forget_expired_replaced_files()',
                'private.file_is_unused(text, text, timestamptz)'
            ]) as name),
        'über die API ist keine der Funktionen aufrufbar'
    );
    perform pg_temp.check_case(
        (select count(*) = 1 from cron.job where jobname = 'forget_expired_replaced_files' and active),
        'der Cron-Job zum Vergessen ist angelegt'
    );
end;
$$;

rollback;
