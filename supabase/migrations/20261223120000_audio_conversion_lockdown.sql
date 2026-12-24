-- Audio-Umwandlung stilllegen, siehe README → Umwandlung in CBR 320.
--
-- 1. audio_conversion merkt sich bei einer wartenden Zeile die sichtbare, die
--    sie ersetzt (replaces_id). Bestehende Umwandlungen bekommen sie nachgetragen.
-- 2. apply_audio_conversion() schreibt replaces_id mit und ist über die API
--    nicht mehr aufrufbar.
-- 3. Zurücknehmen geht nur noch im SQL-Editor (private.revert_audio_conversions())
--    und stellt nur die umgewandelte Zeile zurück (row_id oder replaces_id),
--    nicht mehr jede Zeile, die gerade auf die umgewandelte Datei zeigt.
-- 4. file_is_unused() schützt Originale 14 Tage und 1 Stunde, auch nach dem
--    Zurücknehmen.
-- 5. file_is_referenced() zählt auch Originale, umgewandelte und ersetzte
--    Dateien, der Storage-Worker nimmt solche Namen nicht neu an.
--
-- Mehrfach ausführbar. replaces_id wird nur beim ersten Lauf nachgetragen.


-- ---------------------------------------------------------------------------
-- 1. Ersetzte Zeile einer Umwandlung
-- ---------------------------------------------------------------------------

do $$
declare
    unmatched_count integer;
begin
    if not exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'audio_conversion' and column_name = 'replaces_id'
    ) then
        alter table public.audio_conversion add column replaces_id bigint;

        -- Die umgewandelte Zeile wartet noch
        update public.audio_conversion as conversion
        set replaces_id = count_in.replaces_id
        from public.count_in as count_in
        where conversion.table_name = 'count_in'
            and conversion.source_path is not null
            and conversion.replaces_id is null
            and count_in.id = conversion.row_id
            and count_in.replaces_id is not null;
        update public.audio_conversion as conversion
        set replaces_id = playback.replaces_id
        from public.playback as playback
        where conversion.table_name = 'playback'
            and conversion.source_path is not null
            and conversion.replaces_id is null
            and playback.id = conversion.row_id
            and playback.replaces_id is not null;

        -- Die umgewandelte Zeile ist freigegeben, die Freigabe hat ihre Datei in
        -- die ältere sichtbare Zeile kopiert
        update public.audio_conversion as conversion
        set replaces_id = count_in.id
        from public.count_in as count_in
        where conversion.table_name = 'count_in'
            and conversion.source_path is not null
            and conversion.reverted_at is null
            and conversion.replaces_id is null
            and not exists (select 1 from public.count_in as converted where converted.id = conversion.row_id)
            and count_in.path = conversion.converted_path
            and count_in.release_at is null
            and count_in.id < conversion.row_id;
        update public.audio_conversion as conversion
        set replaces_id = playback.id
        from public.playback as playback
        where conversion.table_name = 'playback'
            and conversion.source_path is not null
            and conversion.reverted_at is null
            and conversion.replaces_id is null
            and not exists (select 1 from public.playback as converted where converted.id = conversion.row_id)
            and playback.path = conversion.converted_path
            and playback.release_at is null
            and playback.id < conversion.row_id;
    end if;

    select count(*) into unmatched_count
    from public.audio_conversion as conversion
    where conversion.source_path is not null
        and conversion.reverted_at is null
        and conversion.replaces_id is null
        and not exists (
            select 1 from public.count_in as count_in
            where conversion.table_name = 'count_in' and count_in.id = conversion.row_id
        )
        and not exists (
            select 1 from public.playback as playback
            where conversion.table_name = 'playback' and playback.id = conversion.row_id
        );
    if unmatched_count > 0 then
        raise notice '% offene Umwandlung(en) ohne Zeile, Zurücknehmen lässt sie aus', unmatched_count;
    end if;
end;
$$;


-- ---------------------------------------------------------------------------
-- 2. Umwandeln nur noch als Besitzer
-- ---------------------------------------------------------------------------

-- Wie in 20261214120000_audio_conversion, schreibt zusätzlich replaces_id der
-- umgewandelten Zeile. Für einen späteren Durchgang im SQL-Editor kurz für
-- authenticated freigeben und danach wieder sperren (README).
create or replace function public.apply_audio_conversion(
    kind text,
    row_id bigint,
    expected_path text,
    converted_path text,
    converted_sha256 text,
    converted_duration_ms integer,
    source_sha256 text
)
returns void
language plpgsql
security definer set search_path = ''
as $$
declare
    target_song_id bigint;
    current_path text;
    current_sha256 text;
    current_duration_ms integer;
    current_replaces_id bigint;
    error_text text;
begin
    if not private.is_admin() then
        raise exception 'forbidden';
    end if;
    if kind is null
        or kind not in ('count_in', 'playback')
        or apply_audio_conversion.row_id is null
        or coalesce(expected_path, '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.mp3$'
        or coalesce(apply_audio_conversion.converted_path, '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.mp3$'
        or apply_audio_conversion.converted_path = expected_path
        or coalesce(apply_audio_conversion.converted_sha256, '') !~ '^[0-9a-f]{64}$'
        or coalesce(apply_audio_conversion.source_sha256, '') !~ '^[0-9a-f]{64}$'
        or coalesce(apply_audio_conversion.converted_duration_ms, 0) <= 0 then
        raise exception 'invalid_conversion';
    end if;

    if kind = 'count_in' then
        select song_id into target_song_id from public.count_in where id = apply_audio_conversion.row_id;
    else
        select song_id into target_song_id from public.playback where id = apply_audio_conversion.row_id;
    end if;
    if not found then
        raise exception 'conflict';
    end if;
    perform 1 from public.song where id = target_song_id for update;

    if kind = 'count_in' then
        select path, sha256, duration_ms, replaces_id
        into current_path, current_sha256, current_duration_ms, current_replaces_id
        from public.count_in
        where id = apply_audio_conversion.row_id and song_id = target_song_id
        for update;
    else
        select path, sha256, duration_ms, replaces_id
        into current_path, current_sha256, current_duration_ms, current_replaces_id
        from public.playback
        where id = apply_audio_conversion.row_id and song_id = target_song_id
        for update;
    end if;
    if not found
        or current_path is distinct from expected_path
        or current_sha256 is distinct from apply_audio_conversion.source_sha256 then
        raise exception 'conflict';
    end if;

    if kind = 'count_in' then
        update public.count_in
        set path = apply_audio_conversion.converted_path,
            sha256 = apply_audio_conversion.converted_sha256,
            duration_ms = apply_audio_conversion.converted_duration_ms
        where id = apply_audio_conversion.row_id;
    else
        if exists (
            select 1
            from public.letter as letter
            join public.playback as playback on playback.id = letter.playback_id
            where (playback.id = apply_audio_conversion.row_id
                    or (playback.replaces_id = apply_audio_conversion.row_id and playback.path is null))
                and letter.position_ms > apply_audio_conversion.converted_duration_ms
        ) then
            raise exception 'rehearsal_mark_beyond_end';
        end if;
        update public.playback
        set path = apply_audio_conversion.converted_path,
            sha256 = apply_audio_conversion.converted_sha256,
            duration_ms = apply_audio_conversion.converted_duration_ms
        where id = apply_audio_conversion.row_id;
        update public.playback
        set sha256 = apply_audio_conversion.converted_sha256,
            duration_ms = apply_audio_conversion.converted_duration_ms
        where replaces_id = apply_audio_conversion.row_id and path is null;
    end if;

    insert into public.audio_conversion (
        table_name,
        row_id,
        replaces_id,
        source_path,
        source_sha256,
        source_duration_ms,
        converted_path,
        converted_sha256,
        converted_duration_ms
    )
    values (
        kind,
        apply_audio_conversion.row_id,
        current_replaces_id,
        expected_path,
        apply_audio_conversion.source_sha256,
        current_duration_ms,
        apply_audio_conversion.converted_path,
        apply_audio_conversion.converted_sha256,
        apply_audio_conversion.converted_duration_ms
    );
exception
    when unique_violation or integrity_constraint_violation or data_exception then
        get stacked diagnostics error_text = message_text;
        raise exception 'invalid_conversion' using detail = error_text;
end;
$$;

revoke execute on function public.apply_audio_conversion(text, bigint, text, text, text, integer, text)
    from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------------
-- 3. Zurücknehmen im SQL-Editor
-- ---------------------------------------------------------------------------

drop function if exists public.revert_audio_conversions();

-- Ohne Admin-Prüfung, im SQL-Editor gibt es keinen angemeldeten Admin. Ohne
-- conversion_ids alle offenen Umwandlungen der letzten 14 Tage, neueste zuerst,
-- damit eine Kette A → B → C über B bis A zurückgeht.
create or replace function private.revert_audio_conversions(conversion_ids bigint[] default null)
returns integer
language plpgsql
security definer set search_path = ''
as $$
declare
    conversion public.audio_conversion;
    target_row_id bigint;
    target_song_id bigint;
    is_reverted boolean;
    reverted_count integer := 0;
begin
    for conversion in
        select *
        from public.audio_conversion
        where source_path is not null
            and reverted_at is null
            and converted_at > now() - interval '14 days'
            and (conversion_ids is null or id = any (conversion_ids))
        order by id desc
    loop
        if conversion.table_name = 'count_in' then
            select song_id into target_song_id
            from public.count_in
            where path = conversion.converted_path
                and (id = conversion.row_id or id = conversion.replaces_id);
        else
            select song_id into target_song_id
            from public.playback
            where path = conversion.converted_path
                and (id = conversion.row_id or id = conversion.replaces_id);
        end if;
        continue when not found;
        perform 1 from public.song where id = target_song_id for update;
        if conversion.table_name = 'count_in' then
            select id into target_row_id
            from public.count_in
            where path = conversion.converted_path
                and song_id = target_song_id
                and (id = conversion.row_id or id = conversion.replaces_id)
            for update;
        else
            select id into target_row_id
            from public.playback
            where path = conversion.converted_path
                and song_id = target_song_id
                and (id = conversion.row_id or id = conversion.replaces_id)
            for update;
        end if;
        continue when not found;

        if conversion.table_name = 'count_in' then
            update public.count_in
            set path = conversion.source_path,
                sha256 = conversion.source_sha256,
                duration_ms = conversion.source_duration_ms
            where id = target_row_id
                and song_id = target_song_id
                and path = conversion.converted_path
                and sha256 = conversion.converted_sha256
                and not exists (select 1 from public.count_in as holder where holder.path = conversion.source_path);
            is_reverted := found;
        else
            update public.playback
            set path = conversion.source_path,
                sha256 = conversion.source_sha256,
                duration_ms = conversion.source_duration_ms
            where id = target_row_id
                and song_id = target_song_id
                and path = conversion.converted_path
                and sha256 = conversion.converted_sha256
                and not exists (select 1 from public.playback as holder where holder.path = conversion.source_path)
                and not exists (
                    select 1
                    from public.letter as letter
                    join public.playback as playback on playback.id = letter.playback_id
                    where (playback.id = target_row_id
                            or (playback.replaces_id = target_row_id and playback.path is null))
                        and letter.position_ms > conversion.source_duration_ms
                );
            is_reverted := found;
            if is_reverted then
                update public.playback
                set sha256 = conversion.source_sha256,
                    duration_ms = conversion.source_duration_ms
                where replaces_id = target_row_id and path is null;
            end if;
        end if;

        if is_reverted then
            update public.audio_conversion set reverted_at = now() where id = conversion.id;
            reverted_count := reverted_count + 1;
        end if;
    end loop;
    return reverted_count;
end;
$$;

revoke execute on function private.revert_audio_conversions(bigint[]) from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------------
-- 4. Originale
-- ---------------------------------------------------------------------------

-- Wie in 20261219150000_replaced_file_retention, das Original einer Umwandlung
-- bleibt auch nach dem Zurücknehmen 14 Tage und 1 Stunde geschützt
create or replace function private.file_is_unused(bucket text, file_name text, uploaded_at timestamptz)
returns boolean
language sql
stable
security definer set search_path = ''
as $$
    select uploaded_at < now() - interval '1 hour'
        and not exists (
            select 1
            from private.replaced_file as replaced
            where replaced.path = file_name
                and replaced.replaced_at > now() - interval '24 hours'
        )
        and case bucket
            when 'audio' then file_name ~ '^[0-9a-f-]{36}\.mp3$'
                and not exists (select 1 from public.playback where path = file_name)
                and not exists (select 1 from public.count_in where path = file_name)
                and not exists (
                    select 1
                    from public.audio_conversion as conversion
                    where conversion.source_path = file_name
                        and conversion.converted_at > now() - interval '14 days 1 hour'
                )
            when 'sheet_music' then file_name ~ '^[0-9a-f-]{36}\.pdf$'
                and not exists (select 1 from public.sheet_music where path = file_name)
            else false
        end;
$$;

revoke execute on function private.file_is_unused(text, text, timestamptz) from public, anon, authenticated;


-- ---------------------------------------------------------------------------
-- 5. Belegte Dateinamen für den Storage-Worker
-- ---------------------------------------------------------------------------

-- Wie in 20261123120000_backend_hardening, belegt sind zusätzlich Originale
-- und umgewandelte Dateien aus audio_conversion und ersetzte Dateien aus
-- private.replaced_file, jeweils ohne Zeitfenster
create or replace function public.file_is_referenced(bucket_name text, file_name text)
returns boolean
language plpgsql
stable
security definer set search_path = ''
as $$
begin
    if not private.is_admin() then
        raise exception 'forbidden';
    end if;
    if bucket_name = 'audio' then
        return exists (select 1 from public.playback where path = file_name)
            or exists (select 1 from public.count_in where path = file_name)
            or exists (
                select 1
                from public.audio_conversion as conversion
                where conversion.source_path = file_name or conversion.converted_path = file_name
            )
            or exists (
                select 1
                from private.replaced_file as replaced
                where replaced.path = file_name and replaced.table_name in ('count_in', 'playback')
            );
    elsif bucket_name = 'sheet_music' then
        return exists (select 1 from public.sheet_music where path = file_name)
            or exists (
                select 1
                from private.replaced_file as replaced
                where replaced.path = file_name and replaced.table_name = 'sheet_music'
            );
    end if;
    raise exception 'unknown_bucket';
end;
$$;

revoke execute on function public.file_is_referenced(text, text) from public, anon;
grant execute on function public.file_is_referenced(text, text) to authenticated;
