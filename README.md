# mediawiki-backup

Docker image to backup/restore MediaWiki instances

It backs up the two stateful parts of a MediaWiki: the MySQL/MariaDB database (via `mysqldump`) and the `images`
folder. You can run it on demand (`create`, `restore`) or as a long-running service that creates daily, weekly and
monthly backups on a configurable schedule. Backups can be written as a `.tar` file to a mounted folder, to a
[restic](https://restic.net/) repository (deduplicated, encrypted, with remote backends such as S3), or to both.
Retention is configured per schedule and storage target, so old backups are pruned automatically, and the service
skips backups when free disk space in the backup folder falls below a configurable threshold. `restore` brings back
the database and the images from the `.tar` file in a single command.

## Using with docker-compose

The most convenient way to use mediawiki-backup is in the context of a docker-compose setup.

```yml
# docker-compose.yml
services: 
  
  wiki:
    # ...
    volumes:
      # ...
      - <wiki-images volume or bind mount>:/var/www/html/images # [1]
      #...
    environment:
      # ...
      MYSQL_HOST: mysql                                         # [2]
      # ...

  mysql:
    # ...
    environment:
      # ...
      MYSQL_ROOT_PASSWORD: database                             # [3]
      # ...
  
  backup:
    image: ghcr.io/gesinn-it-pub/mediawiki-backup:latest
    volumes:
      # folder to hold the backup file
      - ./backup:/backup
      - <wiki-images volume or bind mount>:/var/www/html/images # as in [1]
    environment:
      MYSQL_HOST: mysql                                         # as in [2]
      MYSQL_ROOT_PASSWORD: database                             # as in [3]
      # the desired target owner of the backup folder
      OWNER: ${OWNER:-1000}
    profiles:
      - no-up # don't start on 'docker-compose up'
  # ...
```

### backup

The call
```shell
> docker-compose run --rm backup create
```
will 
* delete a possibly existing `./backup/mediawiki-backup.tar`,
* create a `./backup/mediawiki-backup.tar` containing
  * `./mysqldump.bz2`, a mysql db dump,
  * `./images`, the wiki images folder
* set the owner of the `./backup` folder to the `OWNER` passed as environment variable

### restore

The call
```shell
> docker-compose run --rm backup restore
```
will 
* delete all files within `/var/www/html/images`,
* restore `/var/www/html/images` and the mysql db according to the contents of `./backup/mediawiki-backup.tar`

To be sure, the restored wiki db contains all changes required by possible local extensions, execute 
```shell
> docker-compose exec wiki php maintenance/update.php --quick
```

As the Elasticsearch server database is not backed up, it has to be updated manually by
```shell
> docker-compose exec wiki php extensions/CirrusSearch/maintenance/ForceSearchIndex.php
```

### service

The call
```shell
> docker-compose run backup docker-mediawiki-backup
```

will start a running service, that automatically runs daily, weekly and monthly backups by invoking the create script. 

The service can be configured by mounting a config.json into the root of the container.

This is an example of a config.json:
```json
{
  "backups": {
    "daily": {
      "time": "02:00",
      "filesystem": {
        "retainCount": 2
      },
      "restic": {
        "retainCount": 7
      }
    },
    "weekly": {
      "time": "02:00",
      "dayOfWeek": "Sunday",
      "filesystem": {
        "retainCount": 4
      }
    },
    "monthly": {
      "time": "02:00",
      "dayOfMonth": 1,
      "restic": {
        "retainCount": 12
      }
    }
  },
  "backupDirectory": "/backup",
  "minStoragePercentage": 10
}
```

Omitting `filesystem` or `restic` from a schedule disables that storage target for the plan. The legacy `retainCount` directly on the schedule is still supported as a shorthand for filesystem-only.

#### Weekdays for daily and precedence of the tiers

Two optional settings (both backward compatible; without them everything behaves as before):

- `daysOfWeek` (on `daily` only): list of English weekday names (`"Monday"` … `"Sunday"`). If set, the daily backup runs only on these days. If unset, it runs every day. An unknown name makes the service fail at startup with a clear error.
- `exclusive` (top level, default `false`): if `true`, only the highest tier due on a given day runs: monthly before weekly before daily. "Due" is decided by weekday / day of month only, not by the time of day, so a weekly at 02:15 also replaces a daily at 01:15. Skipped runs are logged, e.g. `daily skipped: weekly is due today`.

A run at 01:15 backs up the state of the previous day. A matching scheme is therefore daily Tuesday to Friday (backs up Monday to Thursday), weekly on Saturday (backs up Friday) and monthly on the 1st with precedence. Nothing is needed on the weekend, as the content does not change then:
```json
{
  "exclusive": true,
  "backups": {
    "daily": {
      "time": "01:15",
      "daysOfWeek": ["Tuesday", "Wednesday", "Thursday", "Friday"],
      "filesystem": { "retainCount": 4 }
    },
    "weekly": {
      "time": "02:15",
      "dayOfWeek": "Saturday",
      "filesystem": { "retainCount": 4 }
    },
    "monthly": {
      "time": "03:15",
      "dayOfMonth": 1,
      "filesystem": { "retainCount": 12 }
    }
  }
}
```

#### Retry of failed runs

A failed filesystem or restic run is retried automatically. By default there are up to 3 additional attempts, spread evenly over 15 minutes after the scheduled time (here: after 5, 10 and 15 minutes). Retries do not block the service, so other tiers due in the meantime still run on time. Every attempt and the final outcome are logged. Skipped runs (existing backup, not enough free storage) are not failures and are not retried.

After every attempt the service records the outcome in `status.json` in the backup directory (`/backup/status.json`),
so you can see whether the backups work without reading the log. Print it with
```shell
> docker-compose exec backup-service docker-mediawiki-backup status
```
or read the file from the mounted backup folder. Example:
```json
{
  "version": "2.7.0",
  "started": "2026-11-01T02:00:00Z",
  "updated": "2026-11-01T03:00:41Z",
  "backups": {
    "daily": {
      "filesystem": {
        "result": "success", "scheduled": "2026-11-01T03:00:00Z", "lastAttempt": "2026-11-01T03:00:12Z",
        "attempts": 1, "lastSuccess": "2026-11-01T03:00:12Z"
      },
      "restic": {
        "result": "retrying", "detail": "restic backup error: exit status 1", "scheduled": "2026-11-01T03:00:00Z",
        "lastAttempt": "2026-11-01T03:00:41Z", "attempts": 1, "nextRetry": "2026-11-01T03:05:00Z",
        "lastSuccess": "2026-10-31T03:00:44Z", "lastSuccessRun": "run-20261031T030000Z"
      }
    }
  }
}
```
There is one entry per tier and storage target. `result` is one of `success`, `retrying` (the last attempt failed,
`nextRetry` is the next one), `failed` (no retry left, see `detail`) and `skipped` (not a failure, `detail` gives the
reason). `lastAttempt` is the time the last attempt finished, `lastSuccess` stays when later attempts fail, and for
restic `lastSuccessRun` is the run tag of the last success (`restore restic` uses it to pair the snapshots). `updated`
changes with every attempt, so it is not a heartbeat of the service. The file is replaced atomically and contains no
repository URL or credentials. Retries are kept in memory only: after a restart of the service a pending retry is
reported as `failed`.

```json
{
  "retry": { "attempts": 3, "windowMinutes": 15 }
}
```

- `attempts` (default `3`): number of additional attempts; `0` disables retries.
- `windowMinutes` (default `15`): time after the scheduled run within which all retries must have run. Retries missed after the window are dropped.

**Note:** The JSON parser ignores unknown fields. Image versions older than 2.3.0 therefore silently ignore `daysOfWeek` and `exclusive`: daily would run every day and all due tiers would run. Make sure the image version in use supports them.

For restic backups, configure the repository and credentials via environment variables:
```yml
environment:
  RESTIC_REPOSITORY: s3:https://fsn1.your-objectstorage.com/my-bucket
  RESTIC_PASSWORD: <your-encryption-password>
  AWS_ACCESS_KEY_ID: <your-access-key>
  AWS_SECRET_ACCESS_KEY: <your-secret-key>
```

The restic repository must exist already (`restic init`); the service does not create it. The image contains restic
0.19.1, taken from the official `restic/restic` image and kept current by Renovate. The entrypoint of the image is
empty, so restic can be called directly, for example to initialize the repository:
```shell
> docker run --rm --env-file restic.env --entrypoint restic <image> init
```
A repository created by restic 0.14 or newer (format v2, compressed) cannot be read by older restic versions, so the
image must not be downgraded below 0.14 for such a repository. `restic init` creates a v2 repository; set
`RESTIC_COMPRESSION` (`auto` is the default, `max` or `off` are possible) to change the compression. A missing
repository makes restic exit with code 10.

Each restic run writes two snapshots that are tagged with the tier (`daily`, `weekly`, `monthly`), a common
`run-<scheduled time>` tag and `version-<image version>`:

* the images folder (`/var/www/html/images`, tag `images`) and
* the database as an uncompressed SQL dump (`wiki.sql`, tag `db`; ordered by primary key),
  so that restic can deduplicate both. The dump snapshot gets the tag `complete` only after `mysqldump` has succeeded.

The dump is larger than a compressed one. Cache tables are not excluded.

To restore from restic, set the same `RESTIC_*` / `AWS_*` variables for the `restore` call:
```shell
> docker-compose run --rm backup restore restic                 # newest complete run of any tier
> docker-compose run --rm backup restore restic --tag weekly    # newest complete weekly run
> docker-compose run --rm backup restore restic <SNAPSHOT-ID>   # run of the given db snapshot
```
It restores the database and the images of the chosen run as a pair (like the tar based `restore`, it replaces
`/var/www/html/images` and the db contents; `RESTORE_OWNER` is honored). Only runs made by image version 2.4.0 or newer
can be restored this way.

To implement the service in your docker-compose stack, add a new / modify the existing implementation too look like this:
```yml
# docker-compose.yml
services: 
  
  wiki:
    # ...
    volumes:
      # ...
      - <wiki-images volume or bind mount>:/var/www/html/images # [1]
      #...
    environment:
      # ...
      MYSQL_HOST: mysql                                         # [2]
      # ...

  mysql:
    # ...
    environment:
      # ...
      MYSQL_ROOT_PASSWORD: database                             # [3]
      # ...
  
  backup:
    image: ghcr.io/gesinn-it-pub/mediawiki-backup:latest
    entrypoint: /usr/local/bin/docker-mediawiki-backup
    volumes:
      # folder to hold the backup file
      - ./backup:/backup
      - <wiki-images volume or bind mount>:/var/www/html/images # as in [1]
      - ./config.json:/config.json
    environment:
      MYSQL_HOST: mysql                                         # as in [2]
      MYSQL_ROOT_PASSWORD: database                             # as in [3]
      # the desired target owner of the backup folder
      OWNER: ${OWNER:-1000}
  # ...
```




#### Command line arguments
```
  gh-asset <REPOSITORY> <ASSET-NAME> [<VERSION>]
      download asset ASSET-NAME from GitHub REPOSITORY release VERSION (default: latest); be sure to pass an appropriate Github token
      to the docker-compose run command via -e GH_API_TOKEN=<your token>
```


## Database connection and TLS

The image is based on `mariadb:11.4`, whose client requires TLS with a verified server certificate by default. That
fails against wiki databases without TLS or with self-signed certificates (MySQL 8 creates one itself). To keep the
behaviour of earlier versions, the image configures the client without TLS (`skip-ssl`) in
`/etc/mysql/conf.d/backup-client.cnf`. The traffic to the database is then unencrypted, so use it only on a trusted
network. To require TLS with certificate verification, mount a client config file that is read after it, for example
`/etc/mysql/conf.d/zz-tls.cnf`:

```
[client]
ssl
ssl-verify-server-cert
ssl-ca=/path/to/ca.pem
```

## Releasing

Set the version in `ENV MEDIAWIKI_BACKUP_VERSION=...` in `Dockerfile`, commit and run `make release`.
