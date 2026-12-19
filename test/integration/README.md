# Integration tests

The regular MySQL, Redis and etcd tests use local peers. Running
`sh test/test.sh` does not start or require any of these services.

To run against a real server, install Docker with Compose v2
(with support for `up --wait`). From the repository root, build once
and choose a service.

```sh
make -j1 test
sh test/integration/run.sh mysql
sh test/integration/run.sh mariadb
sh test/integration/run.sh redis
sh test/integration/run.sh etcd
```

Each run starts one server on a free loopback port, waits for it to be
ready and removes its container and volumes on exit. MySQL and MariaDB
use the same suite. The runner loads `mysql.sql` before running any cases,
so the stored procedure tests can run on their own.

```sh
sh test/integration/run.sh mysql --case="^Test 41:"
sh test/integration/run.sh redis --case="^Test 8:"
sh test/integration/run.sh etcd --case="^Test 23:"
```

Each suite starts at Test 1. The regular tests keep their old numbers.
See the comments in `test/testmysql.lua` for the new MySQL case numbers.

**Use disposable servers only.** The SQL tests drop the `test` database,
create a user on MySQL and ask the server to disconnect a test session.
The Redis tests clear database 11, write a key in database 0 and disconnect
a test client. The etcd tests compact the cluster history.
