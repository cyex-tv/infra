-- For a restored production database, before the api starts on it (docs/restore-production.md):
--   docker exec -i cyextv-db psql -U cyextv -d cyextv < backups/after-restore.sql
--
-- A dump brings back every sign-in and token that was ended after it was made, and nothing in it says
-- which. So all of them end: everyone signs in again, developers make new keys, staff new tokens.
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
    -- Website, app and console sign-ins with what is being exchanged for one, keys, tokens made by
    -- staff, and trips to Twitch, Kick or Discord that aren't back yet. Last the live connections:
    -- they can't be picked up again, so chat clients read their sets anew.
    names constant text[] := ARRAY['app_refresh_tokens', 'app_auth_codes', 'app_device_grants',
        'sessions', 'api_keys', 'issued_tokens', 'oauth_states', 'event_sessions'];
    name text;
    gone bigint;
BEGIN
    FOREACH name IN ARRAY names LOOP
        -- An older dump may not have every table yet.
        CONTINUE WHEN to_regclass(name) IS NULL;
        EXECUTE format('DELETE FROM %I', name);
        GET DIAGNOSTICS gone = ROW_COUNT;
        RAISE NOTICE '%: % ended', name, gone;
    END LOOP;
END
$$;
COMMIT;
