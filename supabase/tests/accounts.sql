-- Prüft Accounts und Freischaltung aus 20261222120000_accounts.
-- Im SQL-Editor als Ganzes ausführen. Legt Test-Accounts, ein Instrument und eine
-- Kategorie an und nimmt am Ende alles zurück (rollback), auch die Nachrichten an
-- ntfy: pg_net sendet erst nach einem Commit.
-- Läuft er ohne Fehler durch, sind alle Fälle bestanden. Sonst steht der Fall in der Meldung.
-- Zweimal anwendbar: die Migration vorher ein zweites Mal ausführen, der letzte
-- Block prüft, dass nichts doppelt oder in alter Fassung übrig ist.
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

create function pg_temp.is_rejected(statement text)
returns boolean
language plpgsql
as $$
begin
    execute statement;
    return false;
exception
    when check_violation or insufficient_privilege then
        return true;
end;
$$;

create function pg_temp.create_account(display_name text)
returns uuid
language plpgsql
as $$
declare
    new_user_id uuid := gen_random_uuid();
begin
    insert into auth.users (id, email, raw_user_meta_data)
    values (new_user_id, new_user_id || '@example.com', jsonb_build_object('display_name', display_name));
    return new_user_id;
end;
$$;

-- Zeilen je Tabelle, die der aktuelle Account sieht
create function pg_temp.visible_counts()
returns jsonb
language sql
as $$
    select jsonb_build_object(
        'category', (select count(*) from public.category),
        'instrument', (select count(*) from public.instrument),
        'song', (select count(*) from public.song),
        'count_in', (select count(*) from public.count_in),
        'playback', (select count(*) from public.playback),
        'letter', (select count(*) from public.letter),
        'sheet_music', (select count(*) from public.sheet_music),
        'display_playback', (select count(*) from public.display_playback),
        'level', (select count(*) from public.level),
        'part', (select count(*) from public.part),
        'part_instrument', (select count(*) from public.part_instrument),
        'instrument_part', (select count(*) from public.instrument_part)
    );
$$;

-- Was ein freigeschalteter Account sehen muss: dieselben Regeln wie vor der Migration
create function pg_temp.released_counts()
returns jsonb
language sql
as $$
    with released_song as (
        select id from public.song where release_at <= now()
    ), visible_playback as (
        select id from public.playback where release_at is null and song_id in (select id from released_song)
    )
    select jsonb_build_object(
        'category', (select count(*) from public.category),
        'instrument', (select count(*) from public.instrument),
        'song', (select count(*) from released_song),
        'count_in', (select count(*) from public.count_in where release_at is null and song_id in (select id from released_song)),
        'playback', (select count(*) from visible_playback),
        'letter', (select count(*) from public.letter where playback_id in (select id from visible_playback)),
        'sheet_music', (select count(*) from public.sheet_music where release_at is null and song_id in (select id from released_song)),
        'display_playback', (select count(*) from public.display_playback where playback_id in (select id from visible_playback)),
        'level', (select count(*) from public.level),
        'part', (select count(*) from public.part),
        'part_instrument', (select count(*) from public.part_instrument),
        'instrument_part', (select count(*) from public.instrument_part)
    );
$$;

create function pg_temp.run_hook(user_id uuid, app_metadata jsonb)
returns jsonb
language sql
as $$
    select public.custom_access_token_hook(jsonb_build_object(
        'user_id', user_id,
        'claims', jsonb_strip_nulls(jsonb_build_object('sub', user_id, 'role', 'authenticated', 'app_metadata', app_metadata))
    )) -> 'claims';
$$;

grant execute on all functions in schema pg_temp to authenticated;

do $$
declare
    original_role text := current_setting('role');
    admin_id uuid;
    waiting_id uuid;
    approved_id uuid;
    last_notification_id bigint;
    expected jsonb;
    seen jsonb;
    fingerprint text;
    is_refused boolean;
    first_instrument_id bigint;
    test_instrument_id bigint;
    test_category_id bigint;
    saved_at timestamptz;
    setup jsonb;
    claims jsonb;
begin
    select id into admin_id from public.admin limit 1;
    perform pg_temp.check_case(admin_id is not null, 'es gibt einen Admin');
    perform pg_temp.check_case(
        not exists (select 1 from public.admin join public.profiles using (id) where not profiles.is_approved),
        'bestehende Admin-Accounts sind freigeschaltet'
    );

    -- Registrierung
    select coalesce(max(id), 0) into last_notification_id from public.notification;
    waiting_id := pg_temp.create_account('Wartende');
    approved_id := pg_temp.create_account(null);
    perform pg_temp.check_case(
        (select email = waiting_id || '@example.com' and display_name = 'Wartende' and not is_approved
                and not shows_beginner_parts and setup_completed_at is null
            from public.profiles where id = waiting_id),
        'neues Profil mit E-Mail und Name, nicht freigeschaltet'
    );
    perform pg_temp.check_case(
        (select display_name is null from public.profiles where id = approved_id),
        'ohne Namen bleibt display_name leer'
    );
    perform pg_temp.check_case(
        (select count(*) = 2 and bool_and(title = 'Neue Registrierung' and message = 'Ein neues Konto wartet auf Freischaltung')
            from public.notification where id > last_notification_id),
        'je Registrierung eine Nachricht ohne E-Mail und Name'
    );
    update public.profiles set is_approved = true where id = approved_id;

    -- Name und E-Mail aus auth.users
    update auth.users set raw_user_meta_data = raw_user_meta_data || '{"display_name": "Neuer Name"}' where id = waiting_id;
    update auth.users set email = 'neu-' || waiting_id || '@example.com' where id = waiting_id;
    perform pg_temp.check_case(
        (select display_name = 'Neuer Name' and email = 'neu-' || waiting_id || '@example.com' from public.profiles where id = waiting_id),
        'geänderter Name und E-Mail landen im Profil'
    );
    update public.profiles set display_name = 'Von Hand' where id = waiting_id;
    update auth.users set last_sign_in_at = now() where id = waiting_id;
    perform pg_temp.check_case(
        (select display_name = 'Von Hand' from public.profiles where id = waiting_id),
        'eine Anmeldung schreibt das Profil nicht'
    );

    -- Sichtbarkeit
    expected := pg_temp.released_counts();
    perform pg_temp.check_case((expected ->> 'song')::integer > 0 and (expected ->> 'level')::integer > 0, 'es gibt freigegebene Songs und Level');

    perform pg_temp.sign_in(waiting_id);
    perform set_config('role', 'authenticated', true);
    seen := pg_temp.visible_counts();
    is_refused := false;
    begin
        perform public.content_version();
    exception when raise_exception then
        is_refused := sqlerrm = 'not_approved';
    end;
    perform set_config('role', original_role, true);
    perform pg_temp.check_case(
        seen = (select jsonb_object_agg(key, case when key in ('category', 'instrument') then value else '0'::jsonb end) from jsonb_each(expected)),
        'nicht freigeschaltet: nur Instrumente und Kategorien'
    );
    perform pg_temp.check_case(is_refused, 'nicht freigeschaltet: content_version wirft not_approved');

    perform pg_temp.sign_in(approved_id);
    perform set_config('role', 'authenticated', true);
    seen := pg_temp.visible_counts();
    fingerprint := public.content_version();
    perform set_config('role', original_role, true);
    perform pg_temp.check_case(seen = expected, 'freigeschaltet: alles Freigegebene wie bisher');
    perform pg_temp.check_case(fingerprint ~ '^[0-9a-f]{32}$', 'freigeschaltet: content_version liefert einen Abdruck');

    update public.profiles set is_approved = false where id = approved_id;
    perform set_config('role', 'authenticated', true);
    seen := pg_temp.visible_counts();
    perform set_config('role', original_role, true);
    perform pg_temp.check_case((seen ->> 'song')::integer = 0 and (seen ->> 'level')::integer = 0, 'Entzug wirkt sofort');
    update public.profiles set is_approved = true where id = approved_id;

    -- Kein Selbst-Freischalten
    perform pg_temp.sign_in(waiting_id);
    perform set_config('role', 'authenticated', true);
    perform pg_temp.check_case(
        pg_temp.is_rejected('update public.profiles set is_approved = true where id = auth.uid()'),
        'eigenes Profil lässt sich nicht freischalten'
    );
    perform pg_temp.check_case(
        pg_temp.is_rejected('update public.profiles set display_name = ''X'' where id = auth.uid()'),
        'eigenes Profil lässt sich nicht direkt ändern'
    );
    perform pg_temp.check_case(
        pg_temp.is_rejected('insert into public.user_category (user_id, category_id) select auth.uid(), min(id) from public.category'),
        'Kategorien lassen sich nicht direkt eintragen'
    );
    perform pg_temp.check_case(
        pg_temp.is_rejected('insert into public.user_instrument (user_id, instrument_id) select auth.uid(), min(id) from public.instrument'),
        'Instrumente lassen sich nicht direkt eintragen'
    );
    perform pg_temp.check_case(
        pg_temp.is_rejected('delete from public.user_instrument where user_id = auth.uid()'),
        'Instrumente lassen sich nicht direkt entfernen'
    );
    perform pg_temp.check_case(
        (select count(*) = 1 and bool_and(id = waiting_id) from public.profiles),
        'eigenes Profil lesbar, fremde nicht'
    );
    perform set_config('role', original_role, true);
    perform pg_temp.check_case((select not is_approved from public.profiles where id = waiting_id), 'Freischaltung unverändert');
    perform pg_temp.check_case(
        (select not bool_or(has_table_privilege(role_name, 'public.profiles', privilege))
            from unnest(array['anon', 'authenticated']) as role_name, unnest(array['insert', 'update', 'delete']) as privilege)
            and not has_table_privilege('anon', 'public.profiles', 'select'),
        'über die API ist das Profil nicht änderbar'
    );
    perform pg_temp.check_case(
        (select not bool_or(has_table_privilege(role_name, table_name, privilege))
            from unnest(array['anon', 'authenticated']) as role_name,
                unnest(array['public.user_instrument', 'public.user_category']) as table_name,
                unnest(array['insert', 'update', 'delete']) as privilege),
        'über die API ist die Auswahl nicht änderbar'
    );

    -- Einrichtung speichern und ersetzen
    select min(id) into first_instrument_id from public.instrument;
    perform pg_temp.check_case(first_instrument_id is not null, 'es gibt ein Instrument');
    insert into public.instrument (name, transposition) values ('Testinstrument ' || gen_random_uuid(), '') returning id into test_instrument_id;
    insert into public.category (name, position) values ('Testkategorie ' || gen_random_uuid(), 999) returning id into test_category_id;

    perform pg_temp.sign_in(waiting_id);
    perform set_config('role', 'authenticated', true);
    saved_at := public.save_own_setup(array[test_instrument_id, first_instrument_id, -1, first_instrument_id], array[test_category_id, -1], true);
    setup := public.get_own_setup();
    perform set_config('role', original_role, true);
    perform pg_temp.check_case(
        setup -> 'instrument_ids' = jsonb_build_array(first_instrument_id, test_instrument_id)
            and setup -> 'category_ids' = jsonb_build_array(test_category_id)
            and (setup ->> 'shows_beginner_parts')::boolean
            and (setup ->> 'setup_completed_at') is not null
            and (setup ->> 'updated_at')::timestamptz = saved_at,
        'Einrichtung gespeichert, unbekannte und doppelte IDs fallen weg'
    );
    perform pg_temp.check_case((select not is_approved from public.profiles where id = waiting_id), 'Einrichtung schaltet nicht frei');

    perform set_config('role', 'authenticated', true);
    perform public.save_own_setup(array[test_instrument_id], '{}', false);
    setup := public.get_own_setup();
    perform set_config('role', original_role, true);
    perform pg_temp.check_case(
        setup -> 'instrument_ids' = jsonb_build_array(test_instrument_id)
            and setup -> 'category_ids' = '[]'::jsonb
            and not (setup ->> 'shows_beginner_parts')::boolean,
        'Einrichtung ersetzt die alte Auswahl'
    );

    perform set_config('role', 'authenticated', true);
    perform public.save_own_setup(array[test_instrument_id], array[test_category_id], false);
    perform set_config('role', original_role, true);
    delete from public.instrument where id = test_instrument_id;
    delete from public.category where id = test_category_id;
    perform pg_temp.check_case(
        not exists (select 1 from public.user_instrument where user_id = waiting_id)
            and not exists (select 1 from public.user_category where user_id = waiting_id),
        'gelöschte Instrumente und Kategorien verschwinden aus der Auswahl'
    );

    -- Hook
    claims := pg_temp.run_hook(waiting_id, '{"provider": "email"}');
    perform pg_temp.check_case(
        claims #> '{app_metadata,is_approved}' = 'false'::jsonb
            and claims #>> '{app_metadata,provider}' = 'email'
            and claims ->> 'sub' = waiting_id::text,
        'Hook: nicht freigeschaltet, übrige Claims bleiben'
    );
    perform pg_temp.check_case(
        pg_temp.run_hook(approved_id, '{"provider": "google"}') #> '{app_metadata,is_approved}' = 'true'::jsonb,
        'Hook: freigeschaltet'
    );
    perform pg_temp.check_case(
        pg_temp.run_hook(gen_random_uuid(), '{}') #> '{app_metadata,is_approved}' = 'false'::jsonb,
        'Hook: ohne Profil false'
    );
    perform pg_temp.check_case(
        pg_temp.run_hook(approved_id, null) -> 'app_metadata' = '{"is_approved": true}'::jsonb,
        'Hook: legt app_metadata an, wenn es fehlt'
    );
    perform pg_temp.check_case(
        has_function_privilege('supabase_auth_admin', 'public.custom_access_token_hook(jsonb)', 'execute')
            and not has_function_privilege('authenticated', 'public.custom_access_token_hook(jsonb)', 'execute')
            and not has_function_privilege('anon', 'public.custom_access_token_hook(jsonb)', 'execute')
            and has_table_privilege('supabase_auth_admin', 'public.profiles', 'select')
            and exists (select 1 from pg_catalog.pg_policies where schemaname = 'public' and tablename = 'profiles'
                and cmd = 'SELECT' and roles = array['supabase_auth_admin']::name[]),
        'Hook: nur der Auth-Dienst ruft ihn auf und liest profiles'
    );

    -- Löschen
    perform pg_temp.sign_in(admin_id);
    perform set_config('role', 'authenticated', true);
    is_refused := false;
    begin
        perform public.delete_own_account();
    exception when raise_exception then
        is_refused := sqlerrm = 'admin_account';
    end;
    perform set_config('role', original_role, true);
    perform pg_temp.check_case(is_refused and exists (select 1 from auth.users where id = admin_id), 'Admins können sich nicht selbst löschen');

    insert into public.user_instrument (user_id, instrument_id) values (waiting_id, first_instrument_id);
    insert into public.user_category (user_id, category_id) select waiting_id, min(id) from public.category;
    perform pg_temp.sign_in(waiting_id);
    perform set_config('role', 'authenticated', true);
    perform public.delete_own_account();
    perform set_config('role', original_role, true);
    perform pg_temp.check_case(
        not exists (select 1 from auth.users where id = waiting_id)
            and not exists (select 1 from public.profiles where id = waiting_id)
            and not exists (select 1 from public.user_instrument where user_id = waiting_id)
            and not exists (select 1 from public.user_category where user_id = waiting_id),
        'Löschen entfernt Account, Profil und Auswahl'
    );
    perform pg_temp.check_case(exists (select 1 from auth.users where id = approved_id), 'andere Accounts bleiben');

    perform pg_temp.check_case(
        (select bool_and(has_function_privilege('authenticated', name, 'execute') and not has_function_privilege('anon', name, 'execute'))
            from unnest(array['public.save_own_setup(bigint[], bigint[], boolean)', 'public.get_own_setup()', 'public.delete_own_account()', 'public.content_version()']) as name)
            and not has_function_privilege('anon', 'private.is_approved_user()', 'execute'),
        'nur Angemeldete dürfen die Funktionen aufrufen'
    );

    -- Nach zweitem Lauf: nichts doppelt, nichts in alter Fassung
    perform pg_temp.check_case(
        (select count(*) = 1 and bool_and(confdeltype = 'c') from pg_catalog.pg_constraint
            where conrelid = 'public.user_instrument'::regclass and confrelid = 'public.instrument'::regclass and contype = 'f'),
        'genau ein Fremdschlüssel user_instrument → instrument, mit cascade'
    );
    perform pg_temp.check_case(
        (select count(*) = 2 from pg_catalog.pg_trigger
            where tgrelid = 'auth.users'::regclass and tgname in ('on_auth_user_created', 'on_auth_user_updated')),
        'beide Trigger auf auth.users genau einmal'
    );
    perform pg_temp.check_case(
        not exists (select 1 from pg_catalog.pg_policies where schemaname = 'public'
            and (policyname like 'Angemeldete lesen%' and tablename not in ('category', 'instrument')
                or policyname in ('Eigenes Profil aendern', 'Eigene Instrumente hinzufuegen', 'Eigene Instrumente entfernen'))),
        'keine alten Lese-Policies übrig'
    );
end;
$$;

rollback;
