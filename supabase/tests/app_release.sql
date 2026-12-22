-- Prüft die Mindestversion aus 20261221120000_app_release.
-- Im SQL-Editor als Ganzes ausführen. Nimmt am Ende alles zurück (rollback).
-- Läuft er ohne Fehler durch, sind alle Fälle bestanden. Sonst steht der Fall in der Meldung.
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

update private.app_release set minimum_build = 7, download_url = 'https://example.com/zamaric.apk' where platform = 'android';
update private.app_release set minimum_build = 3, download_url = null where platform = 'ios';

do $$
begin
    perform pg_temp.check_case(
        pg_temp.is_rejected('update private.app_release set minimum_build = 0'),
        'Mindest-Build 0 wird abgelehnt'
    );
    perform pg_temp.check_case(
        pg_temp.is_rejected('update private.app_release set download_url = ''http://example.com'''),
        'Link ohne https wird abgelehnt'
    );
    perform pg_temp.check_case(
        pg_temp.is_rejected('insert into private.app_release (platform) values (''web'')'),
        'Unbekannte Plattform wird abgelehnt'
    );
    perform pg_temp.check_case(
        (select not bool_or(has_table_privilege(role_name, 'private.app_release', privilege))
            from unnest(array['anon', 'authenticated']) as role_name, unnest(array['select', 'insert', 'update', 'delete']) as privilege),
        'Über die API ist die Tabelle weder lesbar noch änderbar'
    );
end;
$$;

grant execute on all functions in schema pg_temp to anon, authenticated;

set local role anon;

do $$
begin
    perform pg_temp.check_case(
        (select minimum_build = 7 and download_url = 'https://example.com/zamaric.apk' from public.app_release('android')),
        'Ohne Anmeldung liest man Android'
    );
    perform pg_temp.check_case(
        (select minimum_build = 3 and download_url is null from public.app_release('ios')),
        'Ohne Anmeldung liest man iOS ohne Link'
    );
    perform pg_temp.check_case(
        (select count(*) = 0 from public.app_release('web')),
        'Unbekannte Plattform liefert nichts'
    );
    perform pg_temp.check_case(
        pg_temp.is_rejected('select * from private.app_release'),
        'Ohne Anmeldung ist die Tabelle gesperrt'
    );
end;
$$;

reset role;
set local role authenticated;

do $$
begin
    perform pg_temp.check_case(
        (select minimum_build = 7 from public.app_release('android')),
        'Angemeldete lesen Android'
    );
    perform pg_temp.check_case(
        pg_temp.is_rejected('update private.app_release set minimum_build = 99'),
        'Angemeldete können nichts ändern'
    );
end;
$$;

reset role;
rollback;
