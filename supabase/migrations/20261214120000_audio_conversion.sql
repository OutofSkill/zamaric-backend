create table public.audio_conversion (
    id bigint generated always as identity primary key,
    table_name text not null check (table_name in ('count_in', 'playback')),
    row_id bigint not null,
    source_path text check (source_path ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.mp3$'),
    source_sha256 text not null check (source_sha256 ~ '^[0-9a-f]{64}$'),
    source_duration_ms integer check (source_duration_ms > 0),
    converted_path text not null unique
        check (converted_path ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.mp3$'),
    converted_sha256 text not null check (converted_sha256 ~ '^[0-9a-f]{64}$'),
    converted_duration_ms integer not null check (converted_duration_ms > 0),
    converted_at timestamptz not null default now(),
    reverted_at timestamptz,
    check ((source_path is null) = (source_duration_ms is null)),
    check (source_path is not null or reverted_at is null)
);
create index audio_conversion_source_path_index on public.audio_conversion (source_path) where reverted_at is null;

alter table public.audio_conversion enable row level security;

create policy "Admins lesen Umwandlungen" on public.audio_conversion
    for select to authenticated
    using ((select private.is_admin()));

revoke insert, update, delete, truncate, references, trigger on public.audio_conversion from anon, authenticated;
revoke select on public.audio_conversion from anon;

create function public.apply_audio_conversion(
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
        select path, sha256, duration_ms into current_path, current_sha256, current_duration_ms
        from public.count_in
        where id = apply_audio_conversion.row_id and song_id = target_song_id
        for update;
    else
        select path, sha256, duration_ms into current_path, current_sha256, current_duration_ms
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

revoke execute on function public.apply_audio_conversion(text, bigint, text, text, text, integer, text) from public, anon;
grant execute on function public.apply_audio_conversion(text, bigint, text, text, text, integer, text) to authenticated;

create function public.record_audio_conversions(conversions jsonb)
returns integer
language plpgsql
security definer set search_path = ''
as $$
declare
    conversion_entry jsonb;
    file_row record;
    recorded_count integer := 0;
    error_text text;
begin
    if not private.is_admin() then
        raise exception 'forbidden';
    end if;
    if jsonb_typeof(conversions) is distinct from 'array' then
        raise exception 'invalid_conversion' using detail = 'conversions ist keine Liste';
    end if;

    for conversion_entry in select value from jsonb_array_elements(conversions) loop
        if jsonb_typeof(conversion_entry) is distinct from 'object'
            or coalesce(conversion_entry ->> 'path', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.mp3$'
            or coalesce(conversion_entry ->> 'source_sha256', '') !~ '^[0-9a-f]{64}$' then
            raise exception 'invalid_conversion' using detail = 'Eintrag ohne gültigen path oder source_sha256';
        end if;

        select 'count_in' as table_name, coalesce(replaces_id, id) as row_id, sha256, duration_ms into file_row
        from public.count_in
        where path = conversion_entry ->> 'path';
        if not found then
            select 'playback' as table_name, coalesce(replaces_id, id) as row_id, sha256, duration_ms into file_row
            from public.playback
            where path = conversion_entry ->> 'path';
        end if;
        continue when not found;
        continue when file_row.sha256 is null;

        insert into public.audio_conversion (
            table_name,
            row_id,
            source_sha256,
            converted_path,
            converted_sha256,
            converted_duration_ms
        )
        values (
            file_row.table_name,
            file_row.row_id,
            conversion_entry ->> 'source_sha256',
            conversion_entry ->> 'path',
            file_row.sha256,
            file_row.duration_ms
        )
        on conflict (converted_path) do nothing;
        if found then
            recorded_count := recorded_count + 1;
        end if;
    end loop;
    return recorded_count;
exception
    when unique_violation or integrity_constraint_violation or data_exception then
        get stacked diagnostics error_text = message_text;
        raise exception 'invalid_conversion' using detail = error_text;
end;
$$;

revoke execute on function public.record_audio_conversions(jsonb) from public, anon;
grant execute on function public.record_audio_conversions(jsonb) to authenticated;

create function public.revert_audio_conversions()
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
    if not private.is_admin() then
        raise exception 'forbidden';
    end if;

    for conversion in
        select *
        from public.audio_conversion
        where source_path is not null
            and reverted_at is null
            and converted_at > now() - interval '14 days'
        order by id
    loop
        if conversion.table_name = 'count_in' then
            select id, song_id into target_row_id, target_song_id from public.count_in where path = conversion.converted_path;
        else
            select id, song_id into target_row_id, target_song_id from public.playback where path = conversion.converted_path;
        end if;
        continue when not found;
        perform 1 from public.song where id = target_song_id for update;
        if conversion.table_name = 'count_in' then
            select id into target_row_id
            from public.count_in
            where path = conversion.converted_path and song_id = target_song_id;
        else
            select id into target_row_id
            from public.playback
            where path = conversion.converted_path and song_id = target_song_id;
        end if;
        continue when not found;

        if conversion.table_name = 'count_in' then
            update public.count_in
            set path = conversion.source_path,
                sha256 = conversion.source_sha256,
                duration_ms = conversion.source_duration_ms
            where id = target_row_id and song_id = target_song_id and path = conversion.converted_path;
            is_reverted := found;
        else
            update public.playback
            set path = conversion.source_path,
                sha256 = conversion.source_sha256,
                duration_ms = conversion.source_duration_ms
            where id = target_row_id
                and song_id = target_song_id
                and path = conversion.converted_path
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

revoke execute on function public.revert_audio_conversions() from public, anon;
grant execute on function public.revert_audio_conversions() to authenticated;

create or replace function private.file_is_unused(bucket text, file_name text, uploaded_at timestamptz)
returns boolean
language sql
stable
security definer set search_path = ''
as $$
    select uploaded_at < now() - interval '1 hour'
        and case bucket
            when 'audio' then file_name ~ '^[0-9a-f-]{36}\.mp3$'
                and not exists (select 1 from public.playback where path = file_name)
                and not exists (select 1 from public.count_in where path = file_name)
                and not exists (
                    select 1
                    from public.audio_conversion as conversion
                    where conversion.source_path = file_name
                        and conversion.reverted_at is null
                        and conversion.converted_at > now() - interval '14 days 1 hour'
                )
            when 'sheet_music' then file_name ~ '^[0-9a-f-]{36}\.pdf$'
                and not exists (select 1 from public.sheet_music where path = file_name)
            else false
        end;
$$;

revoke execute on function private.file_is_unused(text, text, timestamptz) from public, anon, authenticated;
