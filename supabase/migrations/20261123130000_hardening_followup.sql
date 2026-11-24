do $$
begin
    if exists (select 1 from public.song where name ~ '[\U00002028\U00002029]' or publisher_name ~ '[\U00002028\U00002029]')
        or exists (select 1 from public.playback where type ~ '[\U00002028\U00002029]')
        or exists (select 1 from public.count_in where name ~ '[\U00002028\U00002029]') then
        raise exception 'Zeilen- oder Absatztrenner (U+2028/U+2029) in vorhandenen Namen, erst bereinigen';
    end if;
end;
$$;

create or replace function private.is_clean_name(value text)
returns boolean
language sql
immutable
set search_path = ''
as $$
    select value <> ''
        and char_length(value) <= 100
        and value !~ '^[[:space:]]|[[:space:]]$'
        and value !~ '[\U00000001-\U0000001f\U0000007f-\U0000009f\U000000ad\U00000600-\U00000605\U0000061c\U000006dd\U0000070f\U00000890-\U00000891\U000008e2\U0000180e\U0000200b-\U0000200f\U00002028-\U0000202e\U00002060-\U00002064\U00002066-\U0000206f\U0000feff\U0000fff9-\U0000fffb\U000110bd\U000110cd\U00013430-\U0001343f\U0001bca0-\U0001bca3\U0001d173-\U0001d17a\U000e0001\U000e0020-\U000e007f]';
$$;

create or replace function private.send_ntfy(title text, message text)
returns void
language plpgsql
security definer set search_path = ''
as $$
declare
    topic text;
    new_request_id bigint;
begin
    select decrypted_secret into topic
    from vault.decrypted_secrets
    where name = 'ntfy_topic';
    if topic is null then
        raise exception 'Vault-Secret ntfy_topic fehlt';
    end if;
    new_request_id := net.http_post(
        url := 'https://ntfy.sh',
        body := jsonb_build_object('topic', topic, 'title', send_ntfy.title, 'message', send_ntfy.message, 'priority', 4)
    );
    insert into public.notification (title, message, request_id, sent_at)
    values (send_ntfy.title, send_ntfy.message, new_request_id, clock_timestamp());
end;
$$;

create or replace function private.prepare_new_song()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    new.created_at := clock_timestamp();
    new.release_at := private.release_time(new.created_at, new.release_at);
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
    -- die Freigabe rückt aber auf frühestens 24 Stunden nach dieser Änderung
    if song_waiting then
        perform private.apply_song_changes(target_song.id);
        update public.song
        set release_at = greatest(target_song.release_at, private.release_time(clock_timestamp(), null))
        where id = target_song.id
        returning release_at into target_song.release_at;
    end if;

    perform private.send_ntfy(
        case when song_waiting then 'Wartender Song geändert' else 'Song geändert, wartet auf Freigabe' end,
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

revoke insert, update, delete, truncate, references, trigger on public.instrument_part from anon, authenticated;
revoke usage, select, update on all sequences in schema public from anon, authenticated;

alter default privileges for role postgres in schema public
    revoke insert, update, delete, truncate, references, trigger on tables from anon, authenticated;
alter default privileges for role postgres in schema public
    revoke usage, select, update on sequences from anon, authenticated;
