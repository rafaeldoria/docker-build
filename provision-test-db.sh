#!/bin/sh
set -eu

fail() {
    printf 'MySQL test database: %s\n' "$1" >&2
    exit 1
}

case "$DB_TEST_DATABASE" in
    ''|*[!a-z0-9_]*|mysql|sys|information_schema|performance_schema)
        fail 'DB_TEST_DATABASE must be a dedicated database name using lowercase letters, digits, and underscores.' ;;
esac
case "$DB_TEST_USERNAME" in
    ''|*[!a-z0-9_]*|root)
        fail 'DB_TEST_USERNAME must be a dedicated account name using lowercase letters, digits, and underscores.' ;;
esac

[ "${#DB_TEST_DATABASE}" -le 64 ] || fail 'DB_TEST_DATABASE exceeds 64 characters.'
[ "${#DB_TEST_USERNAME}" -le 32 ] || fail 'DB_TEST_USERNAME exceeds 32 characters.'
[ "$DB_TEST_DATABASE" != "$(printf '%s' "$MYSQL_DATABASE" | tr '[:upper:]' '[:lower:]')" ] \
    || fail 'The test database must differ from the development database.'
[ "$DB_TEST_USERNAME" != "$MYSQL_USER" ] || fail 'The test account must differ from the development account.'
[ -n "$DB_TEST_PASSWORD" ] || fail 'DB_TEST_PASSWORD must be set.'

root_mysql() {
    MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql --protocol=SOCKET --user=root \
        --binary-mode --batch --skip-column-names --raw "$@"
}

test_mysql() {
    MYSQL_PWD="$DB_TEST_PASSWORD" mysql --protocol=TCP --host=127.0.0.1 --user="$DB_TEST_USERNAME" \
        --batch --skip-column-names --raw "$@"
}

grant_database=$DB_TEST_DATABASE
if [ "$(root_mysql --execute='SELECT @@GLOBAL.partial_revokes')" = 0 ]; then
    # MySQL treats underscores as wildcards in database grants by default.
    grant_database=$(printf '%s' "$grant_database" | sed 's/_/\\_/g')
fi

sql_password=$(printf '%s.' "$DB_TEST_PASSWORD" | sed "s/'/''/g")
sql_password=${sql_password%.}
account="\`$DB_TEST_USERNAME\`@\`%\`"
grant="GRANT ALL PRIVILEGES ON \`$grant_database\`.* TO $account"
usage="GRANT USAGE ON *.* TO $account"

root_mysql <<SQL
SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
CREATE USER IF NOT EXISTS $account IDENTIFIED BY '$sql_password';
SQL

grants=$(root_mysql --execute="SHOW GRANTS FOR $account")
case "$grants" in
    "$usage"|"$usage
$grant") ;;
    *) fail 'The test account already has unexpected grants.' ;;
esac

current_account=$(test_mysql --execute='SELECT CURRENT_USER()')
[ "$current_account" = "$DB_TEST_USERNAME@%" ] || fail 'MySQL selected a different account for the test connection.'

root_mysql <<SQL
CREATE DATABASE IF NOT EXISTS \`$DB_TEST_DATABASE\`;
$grant;
SQL

test_mysql --database="$DB_TEST_DATABASE" --execute='SELECT 1' >/dev/null
printf 'MySQL test database %s is ready.\n' "$DB_TEST_DATABASE"
