create table private.app_release (
    platform text primary key check (platform in ('android', 'ios')),
    minimum_build integer not null default 1 check (minimum_build > 0),
    download_url text check (download_url ~ '^https://[^[:space:]]+$')
);

alter table private.app_release enable row level security;
revoke all on private.app_release from public, anon, authenticated;

insert into private.app_release (platform) values ('android'), ('ios');

-- Auch ohne Anmeldung lesbar, damit alte Apps den Hinweis noch bekommen,
-- wenn ihr Account nicht mehr gilt
create function public.app_release(platform_name text)
returns table (minimum_build integer, download_url text)
language sql
stable
security definer set search_path = ''
as $$
    select release.minimum_build, release.download_url
    from private.app_release as release
    where release.platform = platform_name;
$$;

revoke execute on function public.app_release(text) from public;
grant execute on function public.app_release(text) to anon, authenticated;
