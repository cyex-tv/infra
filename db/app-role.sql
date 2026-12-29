-- A role of the services' own, so that they stop connecting as the Postgres superuser
-- (docs/database-role.md). db/app-role.sh runs it as that superuser, and gives the role its password.
--
-- It makes the role cyextv_app and hands it the database with everything our migrations made. A superuser
-- may use all of that whoever owns it, so services that still connect as one don't notice. Safe to run
-- again: it hands over what is new, and has to, after a restore and after migrations the superuser ran.
\set ON_ERROR_STOP on
BEGIN;
-- Each table is locked for a moment. Behind a long query this gives up and has changed nothing.
SET LOCAL lock_timeout = '5s';
DO $$
DECLARE
    item regclass;
    routine regprocedure;
    handed integer := 0;
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'cyextv_app') THEN
        CREATE ROLE cyextv_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
    END IF;
    -- Whoever owns the database may make tables in its schema `public`, as migrations do.
    EXECUTE format('ALTER DATABASE %I OWNER TO cyextv_app', current_database());

    -- A table takes its indexes and the sequences of its columns along (those can't be handed over
    -- by themselves). What an extension brought stays the extension's.
    FOR item IN
        SELECT c.oid::regclass FROM pg_class c
         WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'S')
           AND c.relowner <> 'cyextv_app'::regrole
           AND NOT EXISTS (SELECT FROM pg_depend d
                            WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid
                              AND (d.deptype = 'e' OR (c.relkind = 'S' AND d.deptype IN ('a', 'i'))))
    LOOP
        EXECUTE format('ALTER TABLE %s OWNER TO cyextv_app', item);
        handed := handed + 1;
    END LOOP;
    FOR routine IN
        SELECT p.oid::regprocedure FROM pg_proc p
         WHERE p.pronamespace = 'public'::regnamespace AND p.proowner <> 'cyextv_app'::regrole
           AND NOT EXISTS (SELECT FROM pg_depend d
                            WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e')
    LOOP
        EXECUTE format('ALTER ROUTINE %s OWNER TO cyextv_app', routine);
        handed := handed + 1;
    END LOOP;

    IF NOT has_schema_privilege('cyextv_app', 'public', 'CREATE') THEN
        RAISE EXCEPTION 'cyextv_app may not make tables in the schema public, so migrations would fail; nothing was changed';
    END IF;
    RAISE NOTICE '% tables, sequences and functions handed to cyextv_app', handed;
END
$$;
COMMIT;
