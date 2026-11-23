alter table public.count_in add constraint count_in_path_format_check
    check (path ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.mp3$');
alter table public.playback add constraint playback_path_format_check
    check (path ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.mp3$');
alter table public.sheet_music add constraint sheet_music_path_format_check
    check (path ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.pdf$');

drop function private.file_is_approved(text, text);
drop function private.song_is_pending(bigint);
drop function private.playback_is_pending(bigint);

revoke execute on function private.file_is_unused(text, text, timestamptz) from public, anon, authenticated;
revoke execute on function private.is_clean_name(text) from public, anon, authenticated;
revoke execute on function private.release_time(timestamptz, timestamptz) from public, anon, authenticated;

revoke insert, update, delete, truncate, references, trigger on
    public.category,
    public.song,
    public.instrument,
    public.level,
    public.count_in,
    public.playback,
    public.letter,
    public.sheet_music,
    public.display_playback,
    public.part,
    public.part_instrument,
    public.admin,
    public.notification
from anon, authenticated;
revoke insert, delete, truncate, references, trigger on public.profiles from anon, authenticated;
revoke update, truncate, references, trigger on public.user_instrument from anon, authenticated;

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
            or exists (select 1 from public.count_in where path = file_name);
    elsif bucket_name = 'sheet_music' then
        return exists (select 1 from public.sheet_music where path = file_name);
    end if;
    raise exception 'unknown_bucket';
end;
$$;
