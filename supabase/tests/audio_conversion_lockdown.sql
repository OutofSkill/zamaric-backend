-- Prüft die stillgelegte Audio-Umwandlung aus 20261223120000_audio_conversion_lockdown.
-- Im SQL-Editor als Ganzes ausführen. Legt Testsongs an und nimmt am Ende alles
-- zurück (rollback), auch die Nachrichten an ntfy: pg_net sendet erst nach einem Commit.
-- Läuft er ohne Fehler durch, sind alle Fälle bestanden. Sonst steht der Fall in der Meldung.
-- Zurückgenommen werden nur die Umwandlungen der Testsongs (immer mit conversion_ids).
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

create function pg_temp.build_fresh_files()
returns jsonb
language sql
as $$
    select pg_temp.build_files(pg_temp.build_audio_path(), pg_temp.build_audio_path(), gen_random_uuid() || '.pdf');
$$;

-- Legt einen Song an, der schon freigegeben ist, Änderungen warten also
create function pg_temp.upload_released_song(files jsonb)
returns bigint
language plpgsql
as $$
declare
    new_song_id bigint;
begin
    new_song_id := public.import_song(files || jsonb_build_object(
        'category_id', (select min(id) from public.category),
        'song_name', 'Umwandlungstest ' || gen_random_uuid(),
        'release_at', null, 'publisher_name', null, 'publisher_url', null
    ));
    update public.song set release_at = now() - interval '1 day' where id = new_song_id;
    return new_song_id;
end;
$$;

create function pg_temp.change_song(target_song_id bigint, files jsonb)
returns timestamptz
language sql
as $$
    select public.update_song(files || jsonb_build_object(
        'song_id', target_song_id, 'release_at', null, 'publisher_name', null, 'publisher_url', null
    ));
$$;

-- Wie viele der Dateien das Aufräumen löschen dürfte, wenn sie vor 10 Tagen hochgeladen wurden
create function pg_temp.count_unused(file_names text[])
returns bigint
language sql
as $$
    select count(*)
    from public.unused_files((
        select jsonb_agg(jsonb_build_object(
            'bucket', case when file_name like '%.pdf' then 'sheet_music' else 'audio' end,
            'name', file_name,
            'uploaded_at', now() - interval '10 days'
        ))
        from unnest(file_names) as file_name
    ));
$$;

create function pg_temp.age_records(file_names text[], record_age interval)
returns void
language sql
as $$
    update private.replaced_file set replaced_at = now() - record_age where path = any (file_names);
$$;

do $$
declare
    admin_id uuid;
    outsider_id uuid := gen_random_uuid();
    original_role text := current_setting('role');
    tested_song_id bigint;
    other_song_id bigint;
    visible_playback_id bigint;
    pending_playback_id bigint;
    original_file text;
    middle_file text;
    converted_file text;
    sheet_file text;
    pending_files jsonb;
    first_conversion_id bigint;
    second_conversion_id bigint;
    is_refused boolean;
    error_text text;
begin
    select id into admin_id from public.admin limit 1;
    perform pg_temp.check_case(admin_id is not null, 'es gibt einen Admin');
    perform pg_temp.sign_in(admin_id);
    update private.release_setting set is_delay_active = true where id;

    -- Rechte
    perform pg_temp.check_case(
        (select not bool_or(has_function_privilege(role_name, function_signature, 'execute'))
            from unnest(array['anon', 'authenticated', 'service_role']) as role_name,
                unnest(array[
                    'public.apply_audio_conversion(text, bigint, text, text, text, integer, text)',
                    'private.revert_audio_conversions(bigint[])'
                ]) as function_signature),
        'über die API sind Umwandeln und Zurücknehmen nicht aufrufbar'
    );
    perform pg_temp.check_case(
        (select not bool_or(has_function_privilege(role_name, 'private.file_is_unused(text, text, timestamptz)', 'execute'))
            from unnest(array['anon', 'authenticated']) as role_name),
        'file_is_unused bleibt gesperrt'
    );
    perform pg_temp.check_case(to_regprocedure('public.revert_audio_conversions()') is null, 'das alte Zurücknehmen ist entfernt');
    perform pg_temp.check_case(
        has_function_privilege('authenticated', 'public.record_audio_conversions(jsonb)', 'execute')
            and has_function_privilege('authenticated', 'public.file_is_referenced(text, text)', 'execute')
            and not has_function_privilege('anon', 'public.file_is_referenced(text, text)', 'execute'),
        'Upload-Tool und Storage-Worker behalten ihre Funktionen'
    );
    original_file := pg_temp.build_audio_path();
    converted_file := pg_temp.build_audio_path();
    is_refused := false;
    perform set_config('role', 'authenticated', true);
    begin
        perform public.apply_audio_conversion('playback', 0, original_file, converted_file, repeat('d', 64), 60000, repeat('a', 64));
    exception when insufficient_privilege then
        is_refused := true;
    end;
    perform set_config('role', original_role, true);
    perform pg_temp.check_case(is_refused, 'ein Admin kann über die API nicht mehr umwandeln');

    -- Kette A → B → C, ein anderer Song zeigt danach wartend auf B
    tested_song_id := pg_temp.upload_released_song(pg_temp.build_fresh_files());
    select id, path into visible_playback_id, original_file from public.playback where song_id = tested_song_id;
    middle_file := pg_temp.build_audio_path();
    converted_file := pg_temp.build_audio_path();
    perform public.apply_audio_conversion('playback', visible_playback_id, original_file, middle_file, repeat('d', 64), 59990, repeat('a', 64));
    perform public.apply_audio_conversion('playback', visible_playback_id, middle_file, converted_file, repeat('e', 64), 59980, repeat('d', 64));
    select id into first_conversion_id from public.audio_conversion where converted_path = middle_file;
    select id into second_conversion_id from public.audio_conversion where converted_path = converted_file;
    perform pg_temp.check_case(
        (select count(*) = 2 and bool_and(row_id = visible_playback_id and replaces_id is null)
            from public.audio_conversion where id in (first_conversion_id, second_conversion_id)),
        'Umwandlungen einer sichtbaren Zeile haben kein replaces_id'
    );

    other_song_id := pg_temp.upload_released_song(pg_temp.build_fresh_files());
    perform pg_temp.change_song(
        other_song_id,
        pg_temp.build_files(middle_file, pg_temp.build_audio_path(), gen_random_uuid() || '.pdf')
    );
    select id into pending_playback_id from public.playback where song_id = other_song_id and release_at is not null;
    perform pg_temp.check_case(
        (select path = middle_file from public.playback where id = pending_playback_id),
        'der andere Song wartet mit der Zwischendatei'
    );

    perform pg_temp.check_case(
        private.revert_audio_conversions(array[first_conversion_id]) = 0,
        'Zurücknehmen von A → B fasst die Zeile des anderen Songs nicht an'
    );
    perform pg_temp.check_case(
        (select path = middle_file and sha256 = repeat('a', 64) and duration_ms = 60000 from public.playback where id = pending_playback_id)
            and (select path = converted_file from public.playback where id = visible_playback_id)
            and (select reverted_at is null from public.audio_conversion where id = first_conversion_id),
        'beide Zeilen unverändert, A → B bleibt offen'
    );
    perform pg_temp.check_case(
        private.revert_audio_conversions(array[first_conversion_id, second_conversion_id]) = 0,
        'liegt B an einer anderen Zeile, bleibt die ganze Kette stehen'
    );
    perform pg_temp.check_case(
        (select path = middle_file from public.playback where id = pending_playback_id)
            and (select path = converted_file and sha256 = repeat('e', 64) from public.playback where id = visible_playback_id)
            and (select bool_and(reverted_at is null) from public.audio_conversion where id in (first_conversion_id, second_conversion_id)),
        'nach dem zweiten Versuch ist alles unverändert'
    );

    -- Nach dem Verwerfen geht die Kette in einem Aufruf bis A zurück
    perform pg_temp.change_song(
        other_song_id,
        jsonb_build_object('count_ins', '[]'::jsonb, 'playbacks', '[]'::jsonb, 'sheet_music', '[]'::jsonb)
    );
    perform pg_temp.check_case(
        not exists (select 1 from public.playback where id = pending_playback_id),
        'die wartende Änderung ist verworfen'
    );
    perform pg_temp.age_records(array[original_file, middle_file], interval '25 hours');
    perform pg_temp.check_case(
        pg_temp.count_unused(array[original_file, middle_file]) = 0,
        'Originale offener Umwandlungen bleiben nach 24 Stunden geschützt'
    );
    perform pg_temp.check_case(
        private.revert_audio_conversions(array[first_conversion_id, second_conversion_id]) = 2,
        'C → B → A in einem Aufruf'
    );
    perform pg_temp.check_case(
        (select path = original_file and sha256 = repeat('a', 64) and duration_ms = 60000 from public.playback where id = visible_playback_id)
            and (select bool_and(reverted_at is not null) from public.audio_conversion where id in (first_conversion_id, second_conversion_id)),
        'die Zeile hat wieder Original, Prüfsumme und Länge, beide Umwandlungen sind zurückgenommen'
    );
    perform pg_temp.check_case(
        private.revert_audio_conversions(array[first_conversion_id, second_conversion_id]) = 0,
        'zurückgenommene Umwandlungen bleiben, wie sie sind'
    );

    -- Original einer zurückgenommenen Umwandlung: 14 Tage und 1 Stunde
    perform pg_temp.age_records(array[middle_file], interval '25 hours');
    perform pg_temp.check_case(pg_temp.count_unused(array[middle_file]) = 0, 'Original bleibt nach dem Zurücknehmen geschützt');
    update public.audio_conversion set converted_at = now() - interval '14 days 30 minutes' where id = second_conversion_id;
    perform pg_temp.check_case(pg_temp.count_unused(array[middle_file]) = 0, 'Original bleibt bis 14 Tage und 1 Stunde geschützt');
    update public.audio_conversion set converted_at = now() - interval '14 days 1 hour' where id = second_conversion_id;
    perform pg_temp.check_case(pg_temp.count_unused(array[middle_file]) = 1, 'Original ist danach frei');

    -- Wartende Zeile umgewandelt, danach freigegeben
    tested_song_id := pg_temp.upload_released_song(pg_temp.build_fresh_files());
    select id into visible_playback_id from public.playback where song_id = tested_song_id;
    pending_files := pg_temp.build_fresh_files();
    perform pg_temp.change_song(tested_song_id, pending_files);
    select id, path into pending_playback_id, original_file from public.playback where song_id = tested_song_id and release_at is not null;
    converted_file := pg_temp.build_audio_path();
    perform public.apply_audio_conversion('playback', pending_playback_id, original_file, converted_file, repeat('f', 64), 59990, repeat('a', 64));
    select id into first_conversion_id from public.audio_conversion where converted_path = converted_file;
    perform pg_temp.check_case(
        (select row_id = pending_playback_id and replaces_id = visible_playback_id from public.audio_conversion where id = first_conversion_id),
        'die Umwandlung einer wartenden Zeile merkt sich die ersetzte Zeile'
    );
    update public.playback set release_at = now() where song_id = tested_song_id and release_at is not null;
    update public.count_in set release_at = now() where song_id = tested_song_id and release_at is not null;
    update public.sheet_music set release_at = now() where song_id = tested_song_id and release_at is not null;
    perform private.apply_song_changes(tested_song_id);
    perform pg_temp.check_case(
        not exists (select 1 from public.playback where id = pending_playback_id)
            and (select path = converted_file and sha256 = repeat('f', 64) from public.playback where id = visible_playback_id),
        'die Freigabe hat die umgewandelte Datei in die ersetzte Zeile kopiert'
    );
    perform pg_temp.check_case(
        private.revert_audio_conversions(array[first_conversion_id]) = 1,
        'die freigegebene Umwandlung geht zurück'
    );
    perform pg_temp.check_case(
        (select path = original_file and sha256 = repeat('a', 64) and duration_ms = 60000 from public.playback where id = visible_playback_id)
            and (select reverted_at is not null from public.audio_conversion where id = first_conversion_id),
        'die ersetzte Zeile hat das Original der wartenden Zeile'
    );

    -- Belegte Namen für den Storage-Worker, ohne Zeitfenster
    original_file := pg_temp.build_audio_path();
    converted_file := pg_temp.build_audio_path();
    middle_file := pg_temp.build_audio_path();
    sheet_file := gen_random_uuid() || '.pdf';
    insert into public.audio_conversion (
        table_name, row_id, source_path, source_sha256, source_duration_ms,
        converted_path, converted_sha256, converted_duration_ms, converted_at, reverted_at
    )
    values (
        'playback', 0, original_file, repeat('a', 64), 60000,
        converted_file, repeat('d', 64), 60000, now() - interval '30 days', now() - interval '29 days'
    );
    insert into private.replaced_file (path, table_name, row_id, sha256, duration_ms, replaced_at)
    values
        (middle_file, 'playback', 0, repeat('a', 64), 60000, now() - interval '3 days'),
        (sheet_file, 'sheet_music', 0, repeat('c', 64), null, now() - interval '3 days');
    perform pg_temp.check_case(
        public.file_is_referenced('audio', original_file)
            and public.file_is_referenced('audio', converted_file)
            and public.file_is_referenced('audio', middle_file)
            and public.file_is_referenced('sheet_music', sheet_file),
        'Original, umgewandelte und ersetzte Dateien sind belegt'
    );
    perform pg_temp.check_case(
        not public.file_is_referenced('audio', pg_temp.build_audio_path())
            and not public.file_is_referenced('sheet_music', gen_random_uuid() || '.pdf')
            and not public.file_is_referenced('audio', sheet_file)
            and not public.file_is_referenced('sheet_music', middle_file),
        'frische Namen und Namen aus dem anderen Bucket sind frei'
    );
    error_text := null;
    begin
        perform public.file_is_referenced('other', original_file);
    exception when raise_exception then
        error_text := sqlerrm;
    end;
    perform pg_temp.check_case(error_text = 'unknown_bucket', 'unbekannter Bucket gibt unknown_bucket');

    perform pg_temp.sign_in(outsider_id);
    error_text := null;
    begin
        perform public.file_is_referenced('audio', original_file);
    exception when raise_exception then
        error_text := sqlerrm;
    end;
    perform pg_temp.check_case(error_text = 'forbidden', 'ohne Admin-Recht gibt file_is_referenced forbidden');
end;
$$;

rollback;
