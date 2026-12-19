create table private.release_setting (
    id boolean primary key default true check (id),
    is_delay_active boolean not null
);

alter table private.release_setting enable row level security;
revoke all on private.release_setting from public, anon, authenticated;

insert into private.release_setting (is_delay_active) values (false);

create function private.is_release_delay_active()
returns boolean
language sql
stable
security definer set search_path = ''
as $$
    select coalesce((select is_delay_active from private.release_setting), true);
$$;

revoke execute on function private.is_release_delay_active() from public, anon, authenticated;

create function public.is_release_delay_active()
returns boolean
language plpgsql
stable
security definer set search_path = ''
as $$
begin
    if not private.is_admin() then
        raise exception 'forbidden';
    end if;
    return private.is_release_delay_active();
end;
$$;

revoke execute on function public.is_release_delay_active() from public, anon;
grant execute on function public.is_release_delay_active() to authenticated;

create or replace function private.release_time(uploaded_at timestamptz, wanted_at timestamptz)
returns timestamptz
language sql
stable
set search_path = ''
as $$
    with setting as (
        select private.is_release_delay_active() as is_delay_active
    ), earliest as (
        select is_delay_active,
            greatest(
                uploaded_at + case when is_delay_active then interval '24 hours' else interval '0 hours' end,
                coalesce(wanted_at, uploaded_at)
            ) at time zone 'Europe/Berlin' as local_time
        from setting
    ), candidate as (
        select is_delay_active, local_time, date_trunc('day', local_time) + interval '4 hours' as local_release
        from earliest
    )
    select case
        when not is_delay_active and coalesce(wanted_at, uploaded_at) <= uploaded_at then uploaded_at
        else (
            case when local_release < local_time then local_release + interval '1 day' else local_release end
        ) at time zone 'Europe/Berlin'
    end
    from candidate;
$$;

create or replace function private.notify_new_song()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
declare
    category_name text;
begin
    select name into category_name from public.category where id = new.category_id;
    perform private.send_ntfy(
        case when new.release_at <= clock_timestamp() then 'Neuer Song sofort freigegeben' else 'Neuer Song wartet auf Freigabe' end,
        format(
            E'%s (%s)\nHochgeladen: %s\nFreigabe: %s',
            new.name,
            category_name,
            to_char(new.created_at at time zone 'Europe/Berlin', 'DD.MM.YYYY HH24:MI'),
            to_char(new.release_at at time zone 'Europe/Berlin', 'DD.MM.YYYY HH24:MI')
        )
    );
    return new;
end;
$$;

create or replace function public.update_song(payload jsonb)
returns timestamptz
language plpgsql
security definer set search_path = ''
as $$
declare
    target_song public.song;
    category_name text;
    song_waiting boolean;
    change_release timestamptz;
    release_immediately boolean;
    publisher_changed boolean;
    discarded_count integer;
    deleted_count integer;
    count_in_entry jsonb;
    playback_entry jsonb;
    letter_entry jsonb;
    sheet_entry jsonb;
    live_id bigint;
    live_playback public.playback;
    new_playback_id bigint;
    playback_duration integer;
    playback_mode text;
    playback_instrument_ids bigint[];
    letter_position integer;
    previous_position integer;
    letter_count_in_id bigint;
    change_count integer;
    error_text text;
begin
    if not private.is_admin() then
        raise exception 'forbidden';
    end if;
    if jsonb_typeof(payload) is distinct from 'object'
        or jsonb_typeof(payload -> 'count_ins') is distinct from 'array'
        or jsonb_typeof(payload -> 'playbacks') is distinct from 'array'
        or jsonb_typeof(payload -> 'sheet_music') is distinct from 'array' then
        raise exception 'invalid_manifest' using detail = 'payload hat nicht die erwartete Form';
    end if;

    select * into target_song from public.song where id = (payload ->> 'song_id')::bigint for update;
    if not found then
        raise exception 'invalid_manifest' using detail = 'Song gibt es nicht';
    end if;
    song_waiting := target_song.release_at > now();
    change_release := case
        when song_waiting then now()
        else private.release_time(clock_timestamp(), (payload ->> 'release_at')::timestamptz)
    end;
    release_immediately := not song_waiting and change_release <= clock_timestamp();
    if release_immediately then
        change_release := now();
    end if;

    -- Verlag und Link gelten sofort
    publisher_changed := target_song.publisher_name is distinct from payload ->> 'publisher_name'
        or target_song.publisher_url is distinct from payload ->> 'publisher_url';
    if publisher_changed then
        update public.song
        set publisher_name = payload ->> 'publisher_name',
            publisher_url = payload ->> 'publisher_url'
        where id = target_song.id;
    end if;

    -- Eine schon wartende Änderung wird durch diese ersetzt
    delete from public.playback where song_id = target_song.id and release_at is not null;
    get diagnostics discarded_count = row_count;
    delete from public.sheet_music where song_id = target_song.id and release_at is not null;
    get diagnostics deleted_count = row_count;
    discarded_count := discarded_count + deleted_count;
    delete from public.count_in where song_id = target_song.id and release_at is not null;
    get diagnostics deleted_count = row_count;
    discarded_count := discarded_count + deleted_count;

    for count_in_entry in select value from jsonb_array_elements(payload -> 'count_ins') loop
        select id into live_id
        from public.count_in
        where song_id = target_song.id and release_at is null and lower(name) = lower(count_in_entry ->> 'name');
        insert into public.count_in (song_id, name, path, duration_ms, sha256, replaces_id, release_at)
        values (
            target_song.id,
            count_in_entry ->> 'name',
            count_in_entry ->> 'path',
            (count_in_entry ->> 'duration_ms')::integer,
            count_in_entry ->> 'sha256',
            live_id,
            change_release
        );
        live_id := null;
    end loop;

    for playback_entry in select value from jsonb_array_elements(payload -> 'playbacks') loop
        playback_mode := playback_entry ->> 'instrument_mode';
        select coalesce(array_agg(value::bigint), '{}')
        into playback_instrument_ids
        from jsonb_array_elements_text(coalesce(playback_entry -> 'instrument_ids', '[]'));
        if (playback_mode = 'all') <> (cardinality(playback_instrument_ids) = 0)
            or cardinality(playback_instrument_ids) <> (select count(distinct id) from unnest(playback_instrument_ids) as id) then
            raise exception 'invalid_manifest'
                using detail = format('instrument_ids passen nicht zu instrument_mode bei „%s“', playback_entry ->> 'type');
        end if;

        live_playback := null;
        select * into live_playback
        from public.playback
        where song_id = target_song.id and release_at is null and lower(type) = lower(playback_entry ->> 'type');
        if playback_entry ->> 'path' is null and live_playback.id is null then
            raise exception 'invalid_manifest'
                using detail = format('Playback „%s“ ohne MP3, aber es gibt keins zum Ersetzen', playback_entry ->> 'type');
        end if;

        insert into public.playback (song_id, duration_ms, path, type, instrument_mode, sha256, replaces_id, release_at)
        values (
            target_song.id,
            case when playback_entry ->> 'path' is null then live_playback.duration_ms else (playback_entry ->> 'duration_ms')::integer end,
            playback_entry ->> 'path',
            playback_entry ->> 'type',
            playback_mode,
            case when playback_entry ->> 'path' is null then live_playback.sha256 else playback_entry ->> 'sha256' end,
            live_playback.id,
            change_release
        )
        returning id, duration_ms into new_playback_id, playback_duration;

        insert into public.display_playback (instrument_id, playback_id)
        select instrument_id, new_playback_id from unnest(playback_instrument_ids) as instrument_id;

        previous_position := null;
        for letter_entry in select value from jsonb_array_elements(coalesce(playback_entry -> 'letters', '[]')) loop
            letter_position := (letter_entry ->> 'position_ms')::integer;
            if letter_position <= previous_position or letter_position > playback_duration then
                raise exception 'invalid_manifest'
                    using detail = format('Buchstabe „%s“ bei „%s“ nicht aufsteigend oder hinter dem Ende', letter_entry ->> 'name', playback_entry ->> 'type');
            end if;

            -- Erst ein Einzähler aus dieser Änderung, sonst ein sichtbarer
            letter_count_in_id := null;
            select id into letter_count_in_id
            from public.count_in
            where song_id = target_song.id and lower(name) = lower(letter_entry ->> 'count_in')
            order by release_at is null
            limit 1;
            if letter_count_in_id is null then
                raise exception 'invalid_manifest'
                    using detail = format('Einzähler „%s“ fehlt bei „%s“', letter_entry ->> 'count_in', playback_entry ->> 'type');
            end if;

            insert into public.letter (playback_id, name, position_ms, count_in_id)
            values (new_playback_id, letter_entry ->> 'name', letter_position, letter_count_in_id);
            previous_position := letter_position;
        end loop;
    end loop;

    for sheet_entry in select value from jsonb_array_elements(payload -> 'sheet_music') loop
        select id into live_id
        from public.sheet_music
        where song_id = target_song.id
            and release_at is null
            and part_id = (sheet_entry ->> 'part_id')::bigint
            and level_id = (sheet_entry ->> 'level_id')::bigint;
        insert into public.sheet_music (song_id, part_id, level_id, path, sha256, replaces_id, release_at)
        values (
            target_song.id,
            (sheet_entry ->> 'part_id')::bigint,
            (sheet_entry ->> 'level_id')::bigint,
            sheet_entry ->> 'path',
            sheet_entry ->> 'sha256',
            live_id,
            change_release
        );
        live_id := null;
    end loop;

    select name into category_name from public.category where id = target_song.category_id;
    change_count := jsonb_array_length(payload -> 'count_ins')
        + jsonb_array_length(payload -> 'playbacks')
        + jsonb_array_length(payload -> 'sheet_music');
    if change_count = 0 then
        if publisher_changed or discarded_count > 0 then
            perform private.send_ntfy(
                case when discarded_count > 0 then 'Wartende Änderung verworfen' else 'Verlag oder Link geändert' end,
                concat_ws(
                    E'\n',
                    format('%s (%s)', target_song.name, category_name),
                    case when discarded_count > 0 then 'Die wartende Änderung wurde verworfen' end,
                    case when publisher_changed then format(
                        'Verlag: %s, Link: %s',
                        coalesce(payload ->> 'publisher_name', '–'),
                        coalesce(payload ->> 'publisher_url', '–')
                    ) end
                )
            );
        end if;
        return now();
    end if;

    -- Wartet der Song noch auf seine erste Freigabe, gilt die Änderung sofort,
    -- die Freigabe rückt aber auf frühestens 24 Stunden nach dieser Änderung.
    -- Ist die Wartezeit aus, bleibt sein Termin stehen
    if song_waiting then
        perform private.apply_song_changes(target_song.id);
        update public.song
        set release_at = greatest(target_song.release_at, private.release_time(clock_timestamp(), null))
        where id = target_song.id
        returning release_at into target_song.release_at;
    elsif release_immediately then
        perform private.apply_song_changes(target_song.id);
    end if;

    perform private.send_ntfy(
        case
            when song_waiting then 'Wartender Song geändert'
            when release_immediately then 'Song geändert, sofort freigegeben'
            else 'Song geändert, wartet auf Freigabe'
        end,
        concat_ws(
            E'\n',
            format('%s (%s)', target_song.name, category_name),
            format(
                '%s Noten, %s Playbacks, %s Einzähler neu oder geändert',
                jsonb_array_length(payload -> 'sheet_music'),
                jsonb_array_length(payload -> 'playbacks'),
                jsonb_array_length(payload -> 'count_ins')
            ),
            case when publisher_changed then format(
                'Verlag: %s, Link: %s',
                coalesce(payload ->> 'publisher_name', '–'),
                coalesce(payload ->> 'publisher_url', '–')
            ) end,
            format(
                'Freigabe: %s',
                to_char(
                    (case when song_waiting then target_song.release_at else change_release end) at time zone 'Europe/Berlin',
                    'DD.MM.YYYY HH24:MI'
                )
            )
        )
    );
    return case when song_waiting then target_song.release_at else change_release end;
exception
    when unique_violation or integrity_constraint_violation or data_exception then
        get stacked diagnostics error_text = message_text;
        raise exception 'invalid_manifest' using detail = error_text;
end;
$$;
