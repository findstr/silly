#!/bin/sh
set -eu

service=${1:-}
case "$service" in
    mysql|mariadb|redis|etcd) ;;
    *)
        echo "Usage: sh test/integration/run.sh mysql|mariadb|redis|etcd [--case=PATTERN]" >&2
        exit 1
        ;;
esac
shift

# Give each run its own containers, ports and data, even on the same host.
project="silly-integration-$(date +%s)-$$"
compose() {
    docker compose -p "$project" -f test/integration/compose.yaml "$@"
}
trap 'compose down --volumes' EXIT
trap 'exit 1' HUP INT TERM
compose up --wait --wait-timeout 120 "$service"

case "$service" in
    mysql|mariadb)
        compose exec -T "$service" mysql -uroot -proot < test/integration/mysql.sql
        SILLY_MYSQL_TEST_ADDR=$(compose port "$service" 3306)
        export SILLY_MYSQL_TEST_ADDR
        suite=testmysql
        ;;
    redis)
        SILLY_REDIS_TEST_ADDR=$(compose port redis 6379)
        export SILLY_REDIS_TEST_ADDR
        suite=testredis
        ;;
    etcd)
        SILLY_ETCD_TEST_ADDR=$(compose port etcd 2379)
        export SILLY_ETCD_TEST_ADDR
        suite=testetcd
        ;;
esac

./silly test/test.lua --set="integration/$suite" "$@"
