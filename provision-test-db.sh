#!/bin/sh
# Provisions the dedicated PostgreSQL test role and database. start.sh runs it inside `db`
# as the development role, which the postgres image creates as the superuser. The backend CI
# provisions the same isolation in a short form in backend/.github/workflows/ci.yml.
set -eu

fail() {
    printf 'PostgreSQL test database: %s\n' "$1" >&2
    exit 1
}

check_name() {
    case "$2" in
        ''|*[!a-z0-9_]*) fail "$1 must use lowercase letters, digits, and underscores." ;;
        postgres|template0|template1|"$POSTGRES_DB"|"$POSTGRES_USER")
            fail "$1 must not be a system name or the development database or role." ;;
    esac
    [ "${#2}" -le 63 ] || fail "$1 exceeds 63 characters."
}

check_name DB_TEST_DATABASE "$DB_TEST_DATABASE"
check_name DB_TEST_USERNAME "$DB_TEST_USERNAME"
[ -n "$DB_TEST_PASSWORD" ] || fail 'DB_TEST_PASSWORD must be set.'

admin_psql() {
    database=$1
    shift
    psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$database" \
        -v dev_db="$POSTGRES_DB" -v dev_role="$POSTGRES_USER" \
        -v test_db="$DB_TEST_DATABASE" -v test_role="$DB_TEST_USERNAME" "$@"
}

test_psql() {
    PGPASSWORD="$DB_TEST_PASSWORD" psql -X -At -v ON_ERROR_STOP=1 -h 127.0.0.1 \
        -U "$DB_TEST_USERNAME" -d "$1" -c 'SELECT 1'
}

# An existing role must keep exactly the attributes created below and belong to no other role.
attributes=$(admin_psql postgres <<'SQL'
SELECT concat_ws(',', rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolinherit, rolreplication,
    rolbypassrls, EXISTS (SELECT FROM pg_auth_members WHERE member = oid))
FROM pg_roles WHERE rolname = :'test_role';
SQL
)
case "$attributes" in
    ''|'t,f,f,f,f,f,f,f') ;;
    *) fail 'The test role already exists with unexpected attributes or memberships.' ;;
esac

admin_psql postgres -v test_password="$DB_TEST_PASSWORD" <<'SQL'
SELECT format('CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT', :'test_role')
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'test_role') \gexec
ALTER ROLE :"test_role" PASSWORD :'test_password';

-- PostgreSQL has no CREATE DATABASE IF NOT EXISTS.
SELECT format('CREATE DATABASE %I OWNER %I', :'test_db', :'test_role')
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'test_db') \gexec

-- PUBLIC can connect to every database by default. Revoking it keeps the test role out of the
-- development and postgres databases and everyone except its owner out of the test database.
REVOKE ALL ON DATABASE :"dev_db" FROM PUBLIC;
REVOKE ALL ON DATABASE postgres FROM PUBLIC;
REVOKE ALL ON DATABASE :"test_db" FROM PUBLIC;
SELECT format('GRANT CONNECT ON DATABASE %I TO %I', datname, :'dev_role')
FROM pg_database WHERE datname IN (:'dev_db', 'postgres') AND datdba <> :'dev_role'::regrole \gexec
SQL

owner=$(admin_psql postgres -c "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = '$DB_TEST_DATABASE'")
[ "$owner" = "$DB_TEST_USERNAME" ] || fail 'The test database already exists with a different owner.'

for database in "$POSTGRES_DB" "$DB_TEST_DATABASE"; do
    admin_psql "$database" -c 'REVOKE CREATE ON SCHEMA public FROM PUBLIC'
done

[ "$(test_psql "$DB_TEST_DATABASE")" = 1 ] || fail 'The test role cannot query the test database.'
if test_psql "$POSTGRES_DB" >/dev/null 2>&1; then
    fail 'The test role can connect to the development database.'
fi
access=$(admin_psql postgres <<'SQL'
SELECT has_database_privilege(:'test_role', :'dev_db', 'CONNECT')
    OR has_database_privilege(:'test_role', 'postgres', 'CONNECT');
SQL
)
[ "$access" = f ] || fail 'The test role has access to the development or postgres database.'

printf 'PostgreSQL test database %s is ready.\n' "$DB_TEST_DATABASE"
