-- Accounts mit Freischaltung, siehe README → Accounts und Anmeldung.
--
-- 1. profiles bekommt E-Mail, Name, Freischaltung und die Ersteinrichtung.
--    Direkt ändern darf das Profil über die API niemand mehr: Name und E-Mail
--    spiegeln Trigger aus auth.users, die Einrichtung schreibt save_own_setup(),
--    die Freischaltung setzt Phil im Dashboard.
-- 2. Inhalte lesen nur freigeschaltete Accounts (und Admins wie bisher).
--    Instrumente und Kategorien lesen alle Angemeldeten, für die Einrichtung.
-- 3. Der Custom Access Token Hook schreibt die Freischaltung als
--    app_metadata.is_approved ins Token, für die App (offline) und den
--    Storage-Worker. Die Policies lesen sie immer aus profiles, ein Entzug
--    wirkt in der Datenbank also sofort.
-- 4. save_own_setup(), get_own_setup() und delete_own_account() für die App.
--
-- Mehrfach ausführbar. Bestehende Accounts werden nur beim ersten Lauf
-- freigeschaltet.


-- ---------------------------------------------------------------------------
-- 1. Profil
-- ---------------------------------------------------------------------------

alter table public.profiles add column if not exists email text;
alter table public.profiles add column if not exists display_name text;
alter table public.profiles add column if not exists shows_beginner_parts boolean not null default false;
alter table public.profiles add column if not exists setup_completed_at timestamptz;

-- Die bestehenden Accounts sind Phils eigene (Admin, Test-Account). Nur beim
-- ersten Lauf, sonst würden inzwischen registrierte Accounts mit freigeschaltet.
do $$
begin
    if not exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'profiles' and column_name = 'is_approved'
    ) then
        alter table public.profiles add column is_approved boolean not null default false;
        update public.profiles set is_approved = true;
    end if;
end;
$$;

update public.profiles as profile
set email = users.email,
    display_name = users.raw_user_meta_data ->> 'display_name'
from auth.users as users
where users.id = profile.id
    and (profile.email is distinct from users.email
        or profile.display_name is distinct from users.raw_user_meta_data ->> 'display_name');

-- Liest die Freischaltung aus der Tabelle, nicht aus dem Token
create or replace function private.is_approved_user()
returns boolean
language sql
stable
security definer set search_path = ''
as $$
    select exists (
        select 1 from public.profiles where id = (select auth.uid()) and is_approved
    );
$$;

revoke execute on function private.is_approved_user() from public, anon;
grant execute on function private.is_approved_user() to authenticated;

-- Wie in 20261009000000_initial_schema, legt das Profil jetzt mit E-Mail und
-- Name an und meldet die Registrierung per ntfy, ohne E-Mail und Name. Die
-- Registrierung darf nie an ntfy scheitern.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
begin
    insert into public.profiles (id, email, display_name)
    values (new.id, new.email, new.raw_user_meta_data ->> 'display_name');
    begin
        perform private.send_ntfy('Neue Registrierung', 'Ein neues Konto wartet auf Freischaltung');
    exception when others then
        null;
    end;
    return new;
end;
$$;

revoke execute on function public.handle_new_user() from public, anon, authenticated;

create or replace function private.mirror_user_to_profile()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
begin
    update public.profiles
    set email = new.email,
        display_name = new.raw_user_meta_data ->> 'display_name'
    where id = new.id;
    return null;
end;
$$;

revoke execute on function private.mirror_user_to_profile() from public, anon, authenticated;

-- Nur bei geänderter E-Mail oder geändertem Namen, nicht bei jeder Anmeldung
drop trigger if exists on_auth_user_updated on auth.users;
create trigger on_auth_user_updated after update on auth.users
    for each row
    when (old.email is distinct from new.email
        or old.raw_user_meta_data ->> 'display_name' is distinct from new.raw_user_meta_data ->> 'display_name')
    execute function private.mirror_user_to_profile();

drop policy if exists "Eigenes Profil aendern" on public.profiles;
revoke insert, update, delete, truncate, references, trigger on public.profiles from anon, authenticated;
revoke select on public.profiles from anon;

-- Der Auth-Dienst liest die Freischaltung für den Hook
grant usage on schema public to supabase_auth_admin;
grant select on public.profiles to supabase_auth_admin;
drop policy if exists "Auth-Dienst liest Freischaltung" on public.profiles;
create policy "Auth-Dienst liest Freischaltung" on public.profiles
    as permissive for select to supabase_auth_admin
    using (true);


-- ---------------------------------------------------------------------------
-- 2. Auswahl aus der Einrichtung
-- ---------------------------------------------------------------------------

-- Keine Zeile = alle Kategorien, wie in der App
create table if not exists public.user_category (
    user_id uuid not null references public.profiles (id) on delete cascade,
    category_id bigint not null references public.category (id) on delete cascade,
    primary key (user_id, category_id)
);
create index if not exists user_category_category_id_index on public.user_category (category_id);

alter table public.user_category enable row level security;
revoke insert, update, delete, truncate, references, trigger on public.user_category from anon, authenticated;
revoke select on public.user_category from anon;

drop policy if exists "Eigene Kategorien lesen" on public.user_category;
create policy "Eigene Kategorien lesen" on public.user_category
    for select to authenticated
    using ((select auth.uid()) = user_id);

-- Ein gelöschtes Instrument nimmt die Auswahl mit, statt das Löschen zu blockieren
do $$
declare
    foreign_key_name name;
begin
    for foreign_key_name in
        select constraint_entry.conname
        from pg_catalog.pg_constraint as constraint_entry
        where constraint_entry.conrelid = 'public.user_instrument'::regclass
            and constraint_entry.confrelid = 'public.instrument'::regclass
            and constraint_entry.contype = 'f'
    loop
        execute format('alter table public.user_instrument drop constraint %I', foreign_key_name);
    end loop;
end;
$$;
alter table public.user_instrument add constraint user_instrument_instrument_id_fkey
    foreign key (instrument_id) references public.instrument (id) on delete cascade;

-- Instrumente schreibt wie die Kategorien nur save_own_setup()
drop policy if exists "Eigene Instrumente hinzufuegen" on public.user_instrument;
drop policy if exists "Eigene Instrumente entfernen" on public.user_instrument;
revoke insert, update, delete, truncate, references, trigger on public.user_instrument from anon, authenticated;
revoke select on public.user_instrument from anon;


-- ---------------------------------------------------------------------------
-- 3. Lesen nur mit Freischaltung
-- ---------------------------------------------------------------------------

drop policy if exists "Angemeldete lesen freigegebene Stuecke" on public.song;
drop policy if exists "Freigeschaltete lesen freigegebene Stuecke" on public.song;
create policy "Freigeschaltete lesen freigegebene Stuecke" on public.song
    for select to authenticated
    using (((select private.is_approved_user()) and release_at <= now()) or (select private.is_admin()));

drop policy if exists "Angemeldete lesen freigegebene Einzaehler" on public.count_in;
drop policy if exists "Freigeschaltete lesen freigegebene Einzaehler" on public.count_in;
create policy "Freigeschaltete lesen freigegebene Einzaehler" on public.count_in
    for select to authenticated
    using (((select private.is_approved_user()) and release_at is null and private.song_is_approved(song_id)) or (select private.is_admin()));

drop policy if exists "Angemeldete lesen freigegebene Playbacks" on public.playback;
drop policy if exists "Freigeschaltete lesen freigegebene Playbacks" on public.playback;
create policy "Freigeschaltete lesen freigegebene Playbacks" on public.playback
    for select to authenticated
    using (((select private.is_approved_user()) and release_at is null and private.song_is_approved(song_id)) or (select private.is_admin()));

drop policy if exists "Angemeldete lesen freigegebene Noten" on public.sheet_music;
drop policy if exists "Freigeschaltete lesen freigegebene Noten" on public.sheet_music;
create policy "Freigeschaltete lesen freigegebene Noten" on public.sheet_music
    for select to authenticated
    using (((select private.is_approved_user()) and release_at is null and private.song_is_approved(song_id)) or (select private.is_admin()));

drop policy if exists "Angemeldete lesen freigegebene Buchstaben" on public.letter;
drop policy if exists "Freigeschaltete lesen freigegebene Buchstaben" on public.letter;
create policy "Freigeschaltete lesen freigegebene Buchstaben" on public.letter
    for select to authenticated
    using (((select private.is_approved_user()) and private.playback_is_approved(playback_id)) or (select private.is_admin()));

drop policy if exists "Angemeldete lesen freigegebene Playback-Instrumente" on public.display_playback;
drop policy if exists "Freigeschaltete lesen freigegebene Playback-Instrumente" on public.display_playback;
create policy "Freigeschaltete lesen freigegebene Playback-Instrumente" on public.display_playback
    for select to authenticated
    using (((select private.is_approved_user()) and private.playback_is_approved(playback_id)) or (select private.is_admin()));

-- Admins lesen wie bisher auch ohne Freischaltung (Upload-Tool)
drop policy if exists "Angemeldete lesen Level" on public.level;
drop policy if exists "Freigeschaltete lesen Level" on public.level;
create policy "Freigeschaltete lesen Level" on public.level
    for select to authenticated
    using ((select private.is_approved_user()) or (select private.is_admin()));

drop policy if exists "Angemeldete lesen Stimmen" on public.part;
drop policy if exists "Freigeschaltete lesen Stimmen" on public.part;
create policy "Freigeschaltete lesen Stimmen" on public.part
    for select to authenticated
    using ((select private.is_approved_user()) or (select private.is_admin()));

drop policy if exists "Angemeldete lesen Stimmen-Instrumente" on public.part_instrument;
drop policy if exists "Freigeschaltete lesen Stimmen-Instrumente" on public.part_instrument;
create policy "Freigeschaltete lesen Stimmen-Instrumente" on public.part_instrument
    for select to authenticated
    using ((select private.is_approved_user()) or (select private.is_admin()));

-- Wie in 20261102120000_content_version, ohne Freischaltung kommt not_approved
-- statt eines Abdrucks über leere Tabellen
create or replace function public.content_version()
returns text
language plpgsql
stable
security invoker
set search_path = ''
as $$
begin
    if not private.is_approved_user() then
        raise exception 'not_approved';
    end if;
    return md5(concat_ws('|',
        (select md5(coalesce(string_agg(t::text, ',' order by t::text), '')) from public.category t),
        (select md5(coalesce(string_agg(t::text, ',' order by t::text), '')) from public.song t),
        (select md5(coalesce(string_agg(t::text, ',' order by t::text), '')) from public.playback t),
        (select md5(coalesce(string_agg(t::text, ',' order by t::text), '')) from public.count_in t),
        (select md5(coalesce(string_agg(t::text, ',' order by t::text), '')) from public.letter t),
        (select md5(coalesce(string_agg(t::text, ',' order by t::text), '')) from public.display_playback t),
        (select md5(coalesce(string_agg(t::text, ',' order by t::text), '')) from public.sheet_music t),
        (select md5(coalesce(string_agg(t::text, ',' order by t::text), '')) from public.instrument t),
        (select md5(coalesce(string_agg(t::text, ',' order by t::text), '')) from public.part t),
        (select md5(coalesce(string_agg(t::text, ',' order by t::text), '')) from public.level t),
        (select md5(coalesce(string_agg(t::text, ',' order by t::text), '')) from public.instrument_part t)
    ));
end;
$$;

revoke execute on function public.content_version() from public, anon;
grant execute on function public.content_version() to authenticated;


-- ---------------------------------------------------------------------------
-- 4. Freischaltung im Token
-- ---------------------------------------------------------------------------

-- Custom Access Token Hook, unter Authentication → Hooks einschalten. Läuft als
-- supabase_auth_admin bei jeder Ausgabe eines Tokens. Ohne Profil false.
create or replace function public.custom_access_token_hook(event jsonb)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
declare
    claims jsonb := event -> 'claims';
    is_user_approved boolean;
begin
    select profile.is_approved into is_user_approved
    from public.profiles as profile
    where profile.id = (event ->> 'user_id')::uuid;
    claims := jsonb_set(
        claims,
        '{app_metadata}',
        case when jsonb_typeof(claims -> 'app_metadata') = 'object' then claims -> 'app_metadata' else '{}'::jsonb end
            || jsonb_build_object('is_approved', coalesce(is_user_approved, false))
    );
    return jsonb_set(event, '{claims}', claims);
end;
$$;

revoke execute on function public.custom_access_token_hook(jsonb) from public, anon, authenticated;
grant execute on function public.custom_access_token_hook(jsonb) to supabase_auth_admin;


-- ---------------------------------------------------------------------------
-- 5. Funktionen für die App
-- ---------------------------------------------------------------------------

-- Ersetzt Instrumente und Kategorien des eigenen Accounts und setzt
-- „Anfängerstimmen anzeigen“. Auch ohne Freischaltung. Unbekannte IDs fallen
-- weg. Gibt den neuen Stand (updated_at) zurück.
create or replace function public.save_own_setup(instrument_ids bigint[], category_ids bigint[], shows_beginner_parts boolean)
returns timestamptz
language plpgsql
security definer set search_path = ''
as $$
declare
    saved_at timestamptz;
begin
    update public.profiles
    set shows_beginner_parts = save_own_setup.shows_beginner_parts,
        setup_completed_at = now(),
        updated_at = now()
    where id = (select auth.uid())
    returning updated_at into saved_at;
    if not found then
        raise exception 'forbidden';
    end if;

    delete from public.user_instrument where user_id = (select auth.uid());
    insert into public.user_instrument (user_id, instrument_id)
    select (select auth.uid()), instrument.id
    from public.instrument as instrument
    where instrument.id = any (coalesce(save_own_setup.instrument_ids, '{}'));

    delete from public.user_category where user_id = (select auth.uid());
    insert into public.user_category (user_id, category_id)
    select (select auth.uid()), category.id
    from public.category as category
    where category.id = any (coalesce(save_own_setup.category_ids, '{}'));

    return saved_at;
end;
$$;

revoke execute on function public.save_own_setup(bigint[], bigint[], boolean) from public, anon;
grant execute on function public.save_own_setup(bigint[], bigint[], boolean) to authenticated;

create or replace function public.get_own_setup()
returns jsonb
language plpgsql
stable
security definer set search_path = ''
as $$
declare
    setup jsonb;
begin
    select jsonb_build_object(
        'instrument_ids', (
            select coalesce(jsonb_agg(user_instrument.instrument_id order by user_instrument.instrument_id), '[]'::jsonb)
            from public.user_instrument as user_instrument
            where user_instrument.user_id = profile.id
        ),
        'category_ids', (
            select coalesce(jsonb_agg(user_category.category_id order by user_category.category_id), '[]'::jsonb)
            from public.user_category as user_category
            where user_category.user_id = profile.id
        ),
        'shows_beginner_parts', profile.shows_beginner_parts,
        'setup_completed_at', profile.setup_completed_at,
        'updated_at', profile.updated_at
    )
    into setup
    from public.profiles as profile
    where profile.id = (select auth.uid());
    if not found then
        raise exception 'forbidden';
    end if;
    return setup;
end;
$$;

revoke execute on function public.get_own_setup() from public, anon;
grant execute on function public.get_own_setup() to authenticated;

-- Löscht den eigenen Account, Profil und Auswahl gehen per cascade mit.
-- Admins nicht, sonst verwaist das Upload-Tool.
create or replace function public.delete_own_account()
returns void
language plpgsql
security definer set search_path = ''
as $$
begin
    if (select auth.uid()) is null then
        raise exception 'forbidden';
    end if;
    if private.is_admin() then
        raise exception 'admin_account';
    end if;
    delete from auth.users where id = (select auth.uid());
end;
$$;

revoke execute on function public.delete_own_account() from public, anon;
grant execute on function public.delete_own_account() to authenticated;
