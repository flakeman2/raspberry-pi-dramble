-- The coach's own login and database, in the same PostgreSQL instance kagent
-- and Agent Substrate use. Run with psql as the postgres superuser over the
-- pod's local socket (scripts/setup-kagent-database.sh does this).
--
-- Unlike 00-kagent-setup.sql and 01-substrate-setup.sql this script must NOT
-- run inside --single-transaction: CREATE DATABASE cannot run in a transaction.
-- It is idempotent, so re-running the whole setup script is safe.
--
-- No password is set for coach_user and none is needed: pg_hba.conf admits it
-- with `hostssl coach,kagent coach_user all cert`, so the login is proven by a
-- PodCertificate issued to the coach ServiceAccount.

DO $setup$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'coach_user') THEN
        -- NOCREATEDB on purpose: the database is created below, so the app
        -- never needs the privilege at runtime.
        CREATE ROLE coach_user LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION;
    END IF;
END
$setup$;

-- Certificate-only, even if someone previously set a password by hand.
ALTER ROLE coach_user PASSWORD NULL;

-- ensure_database() in the coach checks pg_database first and only creates the
-- database when it is missing, so doing it here keeps the app privilege-free.
SELECT 'CREATE DATABASE coach OWNER coach_user'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'coach')
\gexec

-- `coach memory` reads the ADK compaction summaries out of kagent's schema.
-- Direct SELECT grants rather than `GRANT kagent_readwrite TO coach_user`:
-- coach_user is NOINHERIT and the app never issues SET ROLE, so a role grant
-- would give it nothing. This is read-only, which is all that command needs.
GRANT USAGE ON SCHEMA kagent TO coach_user;
GRANT SELECT ON ALL TABLES IN SCHEMA kagent TO coach_user;
ALTER DEFAULT PRIVILEGES FOR ROLE :kagent_owner_role IN SCHEMA kagent
    GRANT SELECT ON TABLES TO coach_user;
