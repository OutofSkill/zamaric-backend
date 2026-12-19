create table private.replaced_file (
    path text primary key,
    table_name text not null check (table_name in ('count_in', 'playback', 'sheet_music')),
    row_id bigint not null,
    sha256 text,
    duration_ms integer,
    replaced_at timestamptz not null
);

alter table private.replaced_file enable row level security;
revoke all on private.replaced_file from public, anon, authenticated;

-- Merkt sich jede Datei, auf die eine Zeile nicht mehr zeigt: geänderter Pfad oder
-- gelöschte Zeile, egal ob durch Freigabe, Änderung, Umwandlung oder von Hand.
-- Bekommt eine bestehende Zeile die Datei wieder, verschwindet der Eintrag.
create function private.remember_replaced_file()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
begin
    if tg_op = 'UPDATE' then
        delete from private.replaced_file where path = new.path;
    end if;
    if old.path is not null then
        insert into private.replaced_file (path, table_name, row_id, sha256, duration_ms, replaced_at)
        values (old.path, tg_table_name, old.id, old.sha256, (to_jsonb(old) ->> 'duration_ms')::integer, clock_timestamp())
        on conflict (path) do update
        set table_name = excluded.table_name,
            row_id = excluded.row_id,
            sha256 = excluded.sha256,
            duration_ms = excluded.duration_ms,
            replaced_at = excluded.replaced_at;
    end if;
    return null;
end;
$$;

revoke execute on function private.remember_replaced_file() from public, anon, authenticated;

create trigger count_in_remember_replaced_file after update on public.count_in
    for each row when (old.path is distinct from new.path) execute function private.remember_replaced_file();
create trigger count_in_remember_deleted_file after delete on public.count_in
    for each row execute function private.remember_replaced_file();
create trigger playback_remember_replaced_file after update on public.playback
    for each row when (old.path is distinct from new.path) execute function private.remember_replaced_file();
create trigger playback_remember_deleted_file after delete on public.playback
    for each row execute function private.remember_replaced_file();
create trigger sheet_music_remember_replaced_file after update on public.sheet_music
    for each row when (old.path is distinct from new.path) execute function private.remember_replaced_file();
create trigger sheet_music_remember_deleted_file after delete on public.sheet_music
    for each row execute function private.remember_replaced_file();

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
                        and conversion.reverted_at is null
                        and conversion.converted_at > now() - interval '14 days 1 hour'
                )
            when 'sheet_music' then file_name ~ '^[0-9a-f-]{36}\.pdf$'
                and not exists (select 1 from public.sheet_music where path = file_name)
            else false
        end;
$$;

revoke execute on function private.file_is_unused(text, text, timestamptz) from public, anon, authenticated;

create function private.forget_expired_replaced_files()
returns void
language sql
security definer set search_path = ''
as $$
    delete from private.replaced_file where replaced_at <= now() - interval '24 hours';
$$;

revoke execute on function private.forget_expired_replaced_files() from public, anon, authenticated;

select cron.schedule('forget_expired_replaced_files', '30 3 * * *', $$ select private.forget_expired_replaced_files() $$);
