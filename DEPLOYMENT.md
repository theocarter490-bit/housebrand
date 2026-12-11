# Deployment (Docker)

The backend (this repo) and the frontend (`housebrand-frontend`) run in Docker on the Contabo
server. The host's Apache still terminates HTTPS for Cloudflare and proxies to the containers.

```
visitor ─ Cloudflare ─ Apache on the host (80/443)
                         ├─ staging.housebrands.com    → 127.0.0.1:3001  frontend container (Next.js)
                         └─ hq-staging.housebrands.com → 127.0.0.1:8081  backend "app" container
backend project (docker-compose.yml): app (Apache + PHP 8.3), redis (cache); optional, turned on
                                      with COMPOSE_PROFILES: scheduler (event reminders), queue (worker)
MariaDB stays on the host; the containers use its socket (/run/mysqld, mounted read-only).
```

## Server layout

| Path | What |
| --- | --- |
| `/var/www/html/housebrand/backend` | git checkout of this repo (branch `main`) |
| `…/backend/.env` | Laravel settings. Not in git. Also read by `docker compose` (`HB_BACKEND_PORT`, `COMPOSE_PROFILES`, `REDIS_PASSWORD`) and lent to the image build (`MIX_*` values). |
| `…/backend/storage/` | uploads (`storage/app/public/uploads`, served at `/storage`), logs, sessions, the GA4 key (`storage/app/analytics`) |
| `…/backend/lang/` | translations; the admin edits them, so they live outside the image |
| `/var/www/html/housebrand/frontend` | git checkout of `housebrand-frontend` + its `.env` |
| `/var/log/housebrand/` | deploy logs |

Everything else (code, `vendor/`, built admin assets) is inside the image, so `git pull` alone
changes nothing: a deploy rebuilds the image.

## Deploying

**Automatic:** push (or merge) to `main`, which is the production branch. "CI backend" runs
first; when it passes, "Deploy backend" connects with the `PROD_REMOTE_HOST`,
`PROD_REMOTE_USERNAME` and `PROD_REMOTE_SSH_PRIVATE_KEY` secrets and runs `deploy.sh` on the
server for exactly the commit CI tested. If CI fails, nothing is deployed. The run log is in the
Actions tab and in `/var/log/housebrand/deploy-backend.log`. "Run workflow" on "Deploy backend"
deploys the latest `main` without waiting for CI.

`deploy.sh`:
1. resets the checkout to the commit CI tested (when run by hand: the latest `origin/main`);
2. builds the new image (the site keeps running on the old one);
3. runs `php artisan migrate --force` with the new image (if it fails, nothing is switched);
4. swaps the containers and runs `php artisan optimize:clear`;
5. checks that `/login` answers 200; if not, it switches back to the previous image
   (migrations are not undone);
6. regenerates the sitemap (`public/sitemap*.xml` lives inside the container).

**By hand** (in the background, then follow the log):

```bash
nohup bash /var/www/html/housebrand/backend/deploy.sh >/dev/null 2>&1 &
tail -f /var/log/housebrand/deploy-backend.log
```

Options: `--no-pull` deploys the checkout as it is; `DEPLOY_BRANCH=<branch>` deploys another
branch and `DEPLOY_SHA=<commit>` a given commit of it; `HB_PULL_BASE_IMAGES=1` also refreshes the
PHP/Node base images (security updates).

**Rollback** to the image that ran before the last deploy:

```bash
cd /var/www/html/housebrand/backend
docker image tag housebrand-backend:previous housebrand-backend:latest
docker compose up -d --no-build
```

For anything older, revert the commit on `main` and let the deploy run.

## CI

`.github/workflows/ci.yml` runs on pull requests and pushes to `main`: it builds the image the
same way the server does, checks every PHP file for syntax errors and makes sure Laravel boots.
A successful run for a push to `main` starts the deploy (`production.yml`).

## Everyday commands

Run them in `/var/www/html/housebrand/backend`.

| Task | Command |
| --- | --- |
| Status | `docker compose ps` |
| Web server log | `docker compose logs -f --tail=100 app` |
| Laravel log | `tail -f storage/logs/laravel.log` |
| Scheduler log (when turned on) | `docker compose logs -f --tail=50 scheduler` |
| Artisan | `docker compose exec -u www-data app php artisan <command>` |
| Shell in the container | `docker compose exec -u www-data app bash` |
| After editing `.env` | `docker compose up -d --force-recreate` (`MIX_*` changes need a deploy) |
| Restart everything | `docker compose restart` |

Run artisan as `-u www-data`: files created as root in `storage/` break the site.

## Settings that matter for Docker (`.env`)

| Key | Value in Docker | Why |
| --- | --- | --- |
| `DB_HOST` | `localhost` | with `DB_SOCKET` set, Laravel connects through MariaDB's socket, exactly as without Docker |
| `DB_SOCKET` | `/run/mysqld/mysqld.sock` | MariaDB's socket on the host, mounted read-only into the containers, so the database user needs no extra grant. (TCP with `DB_HOST=host.docker.internal` works only if the user accepts connections from `172.%`.) |
| `REDIS_HOST` | `redis` | the `redis` container of this project |
| `CACHE_DRIVER` | `redis` | the app uses cache tags: `file` and `database` fail, `array` keeps nothing between requests, `phpredis` is not a store name |
| `APP_TIMEZONE` | e.g. `UTC` | must be set: the event reminder job, which the scheduler runs every minute, fails without it |
| `FILESYSTEM_DISK` | `public` | uploads stay on the server in `storage/app/public`; `s3` stores them in the `AWS_BUCKET` bucket instead |
| `HB_BACKEND_PORT` | `8081` (default) | port on 127.0.0.1 that Apache proxies to |
| `COMPOSE_PROFILES` | empty, `scheduler`, `queue`, or `scheduler,queue` | `scheduler` runs the scheduled jobs, today only the event reminders: real emails to each event's owner and audience. `queue` is only needed if `QUEUE_CONNECTION` is not `sync`. Taking a profile out again does not stop its running container: `docker compose rm -sf scheduler` (or `queue`). |

**MariaDB restarts.** The containers keep seeing the socket as long as the host does not delete
and recreate `/run/mysqld`. Check once with `systemctl cat mariadb | grep -i RuntimeDirectory`.
If it shows `RuntimeDirectory=mysqld` without `RuntimeDirectoryPreserve=yes`, systemd removes the
folder whenever MariaDB stops (updates included), and the site loses its database until
`docker compose restart`. Keep the folder with:

```bash
mkdir -p /etc/systemd/system/mariadb.service.d
printf '[Service]\nRuntimeDirectoryPreserve=yes\n' > /etc/systemd/system/mariadb.service.d/keep-socket-dir.conf
systemctl daemon-reload
```

PHP limits (upload size, memory, `max_input_vars`) are in `docker/php/php.ini`; the Apache site
inside the container is `docker/apache/vhost.conf`.

---

## One-time move from `/var/www/house-brand` (December 2026)

Old setup: backend served by the host's Apache from `/var/www/house-brand/public`, frontend by
PM2 on port 3000 from `/var/www/housebrand-frontend`, uploads in the S3 bucket. The old folders
stay untouched until the end, so going back is always possible (restore the Apache vhost files
from their backups, reload Apache, `pm2 resurrect`).

Long jobs run in the background and write a log; follow it with `tail -f` or `docker logs -f`
(Ctrl+C stops following, not the job).

### 0. Check the server (read-only, a few seconds)

Every line is short on purpose: long lines get split when copied from some terminals.

```bash
cd /var/www/house-brand
docker version --format '{{.Server.Version}}'; docker compose version
ss -ltn | grep -E ':(8081|3001)\s' || echo "ports 8081 and 3001 free"
df -h /var/www | tail -n 1
for k in APP_ENV APP_DEBUG APP_URL APP_TIMEZONE; do grep "^$k=" .env || echo "$k unset"; done
for k in DB_HOST DB_PORT DB_USERNAME CACHE_DRIVER; do grep "^$k=" .env || echo "$k unset"; done
for k in REDIS_CLIENT SESSION_DRIVER QUEUE_CONNECTION; do grep "^$k=" .env || echo "$k unset"; done
for k in FILESYSTEM_DISK MAIL_MAILER MAIL_HOST; do grep "^$k=" .env || echo "$k unset"; done
grep -E '=(127\.0\.0\.1|localhost)' .env | cut -d= -f1
ls -la /var/www/housebrand-frontend | grep -E ' \.env'
readlink -f public/storage
ss -ltn | grep ':3306'; ls -la /run/mysqld
systemctl cat mariadb 2>/dev/null | grep -i runtimedirectory || echo "no RuntimeDirectory"
crontab -l; crontab -u www-data -l; pm2 ls
php artisan migrate:status 2>&1 | grep -iE 'pending|error'
cd /etc/apache2/sites-enabled
for f in *staging.housebrands.com*.conf; do echo "== $f"; grep -vE '^\s*(#|$)' "$f"; done
cd /var/www/house-brand
```

Then check that a container can log in to MariaDB through its socket, as the app will (the
password is read from `.env` and never printed):

```bash
docker pull -q mariadb:11
U=$(grep '^DB_USERNAME=' .env | cut -d= -f2- | tr -d "\"'")
P=$(grep '^DB_PASSWORD=' .env | cut -d= -f2- | tr -d "\"'")
A="--rm -u 33 -v /run/mysqld:/run/mysqld:ro -e MYSQL_PWD"
MYSQL_PWD="$P" docker run $A mariadb:11 mariadb --skip-ssl -S /run/mysqld/mysqld.sock -u "$U" -NBe "SELECT CURRENT_USER()"
unset U P A; docker image rm mariadb:11 >/dev/null 2>&1
```

It should print `<user>@localhost`. The `.env`, Apache and scheduler decisions below depend on
this output.

### 1. Copy the S3 uploads to the server (background, ~1–2 minutes)

The bucket holds ~318 MB in ~1,633 files; the app only uses `uploads/`. The copy changes nothing
for the running site. If the old `.env` already has `FILESYSTEM_DISK=public` (step 0 shows it),
images start being served from the local copies; otherwise they keep coming from S3 until step 4.

The copy runs in a detached container, so it carries on if the SSH session drops; `docker wait`
only waits for it.

```bash
cd /var/www/house-brand
B=$(grep '^AWS_BUCKET=' .env | cut -d= -f2- | tr -d "\"'")
grep -E '^AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY|DEFAULT_REGION)=' .env | tr -d "\"'" > /root/hb-aws.env
V=/var/www/house-brand/storage/app/public:/target
C="aws s3 ls s3://$B/ >/dev/null && aws s3 sync s3://$B/uploads /target/uploads --no-progress"
docker run -d --name hb-s3-copy --env-file /root/hb-aws.env -v $V --entrypoint sh amazon/aws-cli -c "$C"
rm /root/hb-aws.env
docker wait hb-s3-copy
docker logs --tail 3 hb-s3-copy
docker rm hb-s3-copy
chown -R www-data:www-data storage/app/public/uploads
find storage/app/public/uploads -type f | wc -l
curl -s -o /dev/null -w '%{http_code}\n' https://hq-staging.housebrands.com/storage/uploads/products/342/6ac6b8d32b29a.webp
```

`docker wait` prints `0` when the copy worked, the file count should be about 1,633 and the last
line `200`.

Leave the admin **File System** setting on S3 for now. Set to Local, the old code saves uploads
to the default disk. That disk is `storage/app`, which the web cannot reach, unless the old `.env`
has `FILESYSTEM_DISK=public`. Uploads made before the switch-over stay on S3, and the S3 sync in
step 4 copies them.

### 2. Prepare the new folders

The Docker files must be on GitHub first: push this work to `main` (that does not deploy). The
commands use absolute paths, so nothing can edit the old folder by mistake, and end with one
line to check.

```bash
B=/var/www/html/housebrand/backend
F=/var/www/html/housebrand/frontend
mkdir -p /var/www/html/housebrand /var/log/housebrand
rsync -a --exclude node_modules --exclude vendor /var/www/house-brand/ $B/
rsync -a --exclude node_modules --exclude .next /var/www/housebrand-frontend/ $F/
# Code belongs to root (git refuses other owners); what the app writes to www-data (uid 33).
chown -R root:root /var/www/html/housebrand
chown -R 33:33 $B/storage $B/lang $B/.env
# FETCH_HEAD works even in a clone that tracks a single branch.
git -C $B fetch -q origin main && git -C $B reset -q --hard FETCH_HEAD
git -C $F fetch -q origin main && git -C $F reset -q --hard FETCH_HEAD
# Backend .env for Docker (the old folder keeps its own .env).
E=$B/.env
cp -p $E $B/.env.before-docker
sed -i -e '$a\' $E
sed -i -E 's/^REDIS_HOST=.*/REDIS_HOST=redis/; s/^DB_HOST=.*/DB_HOST=localhost/' $E
sed -i '/^DB_SOCKET=/d' $E; echo 'DB_SOCKET=/run/mysqld/mysqld.sock' >> $E
sed -i '/^FILESYSTEM_DISK=/d' $E; echo 'FILESYSTEM_DISK=public' >> $E
grep -q '^APP_TIMEZONE=' $E || echo 'APP_TIMEZONE=UTC' >> $E
# The frontend reads a single .env (PM2 used .env.production).
[ -f $F/.env ] || cp -p $F/.env.production $F/.env
K='^(DB_HOST|DB_SOCKET|REDIS_HOST|FILESYSTEM_DISK|APP_TIMEZONE|CACHE_DRIVER)='
V=$(grep -E "$K" $E | paste -sd' ')
C=$(git -C $B log -1 --format=%h)/$(git -C $F log -1 --format=%h)
R=$(git -C $B config remote.origin.fetch)/$(git -C $F config remote.origin.fetch)
O1=$(git -c safe.directory='*' -C /var/www/house-brand diff --name-only | paste -sd' ')
O2=$(git -c safe.directory='*' -C /var/www/housebrand-frontend diff --name-only | paste -sd' ')
echo "commits=$C fetch=$R fe-env=$(test -f $F/.env && echo ok) | $V | old-edits: $O1 / $O2"
```

Check in that line: `commits=` shows the current `main` of both repos; `fetch=` is
`+refs/heads/*:refs/remotes/origin/*` for both (`deploy.sh` fetches `origin/main`); the
`.env` values are as above; `old-edits` lists code changed on the server without a commit, which
the new images would not have (only `storage/logs/laravel.log` on 2026-12-11, which is harmless).

Any other key that points at `127.0.0.1` or `localhost` (step 0 lists them) must become
`host.docker.internal`, except `DB_HOST`, which the socket makes irrelevant, and
`MEMCACHED_HOST`, which is unused with `CACHE_DRIVER=redis`.

### 3. Build and start the new containers on the spare ports (background build)

The old site keeps serving everything during this step. Both images build one after the other in
one background job, 15–20 minutes the first time (the frontend's `npm install` is the slow part):

```bash
B=/var/www/html/housebrand/backend
F=/var/www/html/housebrand/frontend
L=/var/log/housebrand/first-build.log
S="cd $B && docker compose build && cd $F && docker compose build && echo BUILD-OK"
nohup sh -c "$S" > $L 2>&1 &
tail -f $L
```

Press Ctrl+C once the log ends with `BUILD-OK` (that only stops following the log). If the
frontend fails with `Cannot read properties of null (reading '1')`, next/font got an odd answer
from Google Fonts: build it again with `cd $F && docker compose build`.

Start the containers and check them (the scheduler stays off unless `COMPOSE_PROFILES` turns it
on):

```bash
B=/var/www/html/housebrand/backend
F=/var/www/html/housebrand/frontend
cd $B && docker compose up -d --wait app redis
cd $F && docker compose up -d --wait
hc() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
H1='Host: hq-staging.housebrands.com'
I2=/storage/uploads/products/342/6ac6b8d32b29a.webp
A=$(hc -H "$H1" -H 'X-Forwarded-Proto: https' http://127.0.0.1:8081/login)
M=$(hc -H "$H1" http://127.0.0.1:8081$I2)
W=$(hc -H 'Host: 127.0.0.1:3000' http://127.0.0.1:3001/product)
cd $F; N=$(docker compose logs --tail=50 web | grep -c 'API Fetch Error')
cd $B; MO=$(docker compose exec -T -u www-data app php artisan migrate:status 2>&1)
MP=$(echo "$MO" | grep -ci pending)
ME=$(echo "$MO" | grep -m1 -iE 'SQLSTATE|error' | cut -c1-150)
PS=$(docker compose ps --format '{{.Service}}={{.Status}}' | paste -sd' ')
echo "login=$A image=$M frontend=$W api-errors=$N pending=$MP $PS err=$ME"
```

Expected: `login=200 image=200 frontend=200 api-errors=0`, `pending=` the number of migrations
not run yet, `app` and `redis` up, and nothing after `err=` (`migrate:status` going through the
socket proves the database login). If not: `docker compose logs --tail=80 app` (or `web`) and
`tail -n 50 storage/logs/laravel.log`. (Frontend pages load their data from the site's own
`/api/bff` address, taken from the request's host. Apache sends the visitor's host;
`Host: 127.0.0.1:3000` makes the container call itself, since it listens on 3000 inside.)

Back up the database, then run the migrations the old deploys never ran (they called
`php artisan migrate` without `--force`, which Laravel refuses in production). The old site runs
the same code and needs them too. The migrations only run if the backup is complete:

```bash
B=/var/www/html/housebrand/backend
U=$(grep '^DB_USERNAME=' $B/.env | cut -d= -f2- | tr -d "\"'")
P=$(grep '^DB_PASSWORD=' $B/.env | cut -d= -f2- | tr -d "\"'")
D=$(grep '^DB_DATABASE=' $B/.env | cut -d= -f2- | tr -d "\"'")
Z=/root/hb-db-$(date +%F).sql.gz
MYSQL_PWD="$P" mariadb-dump --single-transaction --no-tablespaces -u "$U" "$D" | gzip > $Z
SV=$(MYSQL_PWD="$P" mariadb -u "$U" -NBe 'SELECT VERSION()')
unset U P D
cd $B
zgrep -q 'Dump completed' $Z && docker compose exec -T -u www-data app php artisan migrate --force
MP=$(docker compose exec -T -u www-data app php artisan migrate:status 2>&1 | grep -ci pending)
echo "db=$SV backup=$(du -h $Z | cut -f1) complete=$(zgrep -c 'Dump completed' $Z) pending=$MP"
```

Expected: a backup of some MB, `complete=1` and `pending=0`. To restore it:
`gunzip -c <file> | MYSQL_PWD=... mariadb -u <user> <database>`.

On 2026-12-11 the first migration failed with `Table 'product_clippers' already exists`: the
table had been created outside the migrations, empty, without the unique `slug` index and without
the columns of the two later migrations. Since it held no rows, it was dropped (only if still
empty) and the three migrations recreated it:

```bash
export MYSQL_PWD="$P"   # with U, P, D read from .env as above
N=$(mariadb -u "$U" "$D" -NBe "SELECT COUNT(*) FROM product_clippers")
[ "$N" = "0" ] && mariadb -u "$U" "$D" -e "DROP TABLE product_clippers"
docker compose exec -T -u www-data app php artisan migrate --force
unset MYSQL_PWD
```

`deploy.sh` runs the migrations on every deploy and stops at the first failure, so the
migrations must be clean before step 5.

### 4. Switch over

One block does the whole switch:

- copies what changed on the old site since step 2: new S3 uploads, translations and sessions
  (so logged-in admins stay logged in);
- backs up the three Apache site files to `/root/hb-apache-backup/`;
- points `hq-staging` at the backend container (8081) and `staging` at the frontend container
  (3001);
- reloads Apache only if `apachectl configtest` passes, and only then stops the old PM2 frontend
  (`stop`, not `delete`, so going back stays easy);
- checks both sites through this server's Apache (`--resolve`, so Cloudflare is not involved).

```bash
B=/var/www/html/housebrand/backend
O=/var/www/house-brand
cd $B
A=$(grep '^AWS_BUCKET=' .env | cut -d= -f2- | tr -d "\"'")
K='^AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY|DEFAULT_REGION)='
grep -E "$K" .env | tr -d "\"'" > /root/hb-aws.env
Q="s3 sync s3://$A/uploads /target/uploads --no-progress"
V=$B/storage/app/public:/target
NS=$(docker run --rm --env-file /root/hb-aws.env -v $V amazon/aws-cli $Q | wc -l)
rm /root/hb-aws.env
rsync -a --ignore-existing $O/storage/app/ $B/storage/app/
rsync -a $O/lang/ $B/lang/
rsync -a $O/storage/framework/sessions/ $B/storage/framework/sessions/
chown -R 33:33 $B/storage $B/lang
mkdir -p /root/hb-apache-backup
H=$(readlink -f /etc/apache2/sites-enabled/hq-staging.housebrands.com-le-ssl.conf)
S=$(readlink -f /etc/apache2/sites-enabled/staging.housebrands.com-le-ssl.conf)
S80=$(readlink -f /etc/apache2/sites-enabled/staging.housebrands.com.conf)
cp -p $H $S $S80 /root/hb-apache-backup/
M='/DocumentRoot \/var\/www\/house-brand\/public/,/<\/FilesMatch>/d'
grep -q '</FilesMatch>' $H && sed -i "$M" $H
sed -i '/ServerName hq-staging/a\    ProxyTimeout 300' $H
sed -i '/ServerName hq-staging/a\    ProxyPassReverse / http://127.0.0.1:8081/' $H
sed -i '/ServerName hq-staging/a\    ProxyPass / http://127.0.0.1:8081/' $H
sed -i '/ServerName hq-staging/a\    RequestHeader set X-Forwarded-Proto "https"' $H
sed -i '/ServerName hq-staging/a\    ProxyPreserveHost On' $H
sed -i 's#127\.0\.0\.1:3000/#127.0.0.1:3001/#g' $S $S80
sed -i '/ProxyPreserveHost On/a\    RequestHeader set X-Forwarded-Proto "https"' $S
a2enmod -q headers proxy proxy_http
T=$(apachectl configtest 2>&1 | tail -n 1)
[ "$T" = "Syntax OK" ] && systemctl reload apache2 && pm2 stop hbrand-frontend > /dev/null
sleep 3
hc() { curl -sk -o /dev/null -w '%{http_code}' "$@"; }
R1='--resolve hq-staging.housebrands.com:443:127.0.0.1'
R2='--resolve staging.housebrands.com:443:127.0.0.1'
U=https://hq-staging.housebrands.com; F=https://staging.housebrands.com
L1=$(hc $R1 $U/login); I1=$(hc $R1 $U/storage/uploads/products/342/6ac6b8d32b29a.webp)
F1=$(hc $R2 $F/); F2=$(hc $R2 $F/product)
C1=$(docker compose logs --since 30s app | grep -c 'GET /login')
P1=$(ss -ltn | grep -c ':3000 ')
echo "conf=$T login=$L1 img=$I1 home=$F1 product=$F2 hits=$C1 port3000=$P1 s3=$NS dir=${H%/*}"
```

Expected: `conf=Syntax OK login=200 img=200 home=200 product=200`, `hits=1` (the login request
reached the new container), `port3000=0` (PM2 is stopped, so the `200`s came from the
containers) and `s3=` the number of new uploads copied (`0` is normal).

In the `hq-staging` 443 file the block removes the PHP-FPM part (`DocumentRoot` through
`</FilesMatch>`) and adds after `ServerName`:

```apache
ProxyPreserveHost On
RequestHeader set X-Forwarded-Proto "https"
ProxyPass / http://127.0.0.1:8081/
ProxyPassReverse / http://127.0.0.1:8081/
ProxyTimeout 300
```

The `staging` files only change `127.0.0.1:3000` to `3001`, and the 443 one gets the same
`RequestHeader` line. The port-80 files of both sites only redirect to HTTPS and stay as they are.

**Going back** to the old site (the check line's `dir=` is the folder of the site files):

```bash
cp -p /root/hb-apache-backup/*.conf /etc/apache2/sites-available/
systemctl reload apache2
pm2 start hbrand-frontend
```

Event reminders: the old setup never ran the scheduler (step 0 found no cron line or other job),
so none are sent today. To turn them on, add `COMPOSE_PROFILES=scheduler` to the backend `.env`,
then `cd /var/www/html/housebrand/backend && docker compose up -d`. They are real emails to each
event's owner and audience.

Check in a browser: staging home page, product images (URLs under
`hq-staging.housebrands.com/storage/...`), admin login, and upload a test image (it must appear
in `storage/app/public/uploads`).

### 5. Turn on the automatic deploys

`main` is the production branch (decided on 2026-12-11; the old workflows used a `production`
branch, which no longer existed on GitHub). Once the workflows that deploy after CI are on `main`,
every push to `main` deploys: "CI backend" / "CI frontend", then "Deploy backend" / "Deploy
frontend" run `deploy.sh` in the new folders, which rebuilds, migrates, swaps the containers
(a few seconds of restart, none if the image did not change) and checks them. Follow it in the
Actions tab or with `tail -f /var/log/housebrand/deploy-*.log`.

### 6. Clean up (after a few quiet days)

- Remove the old PM2 process: `pm2 delete hbrand-frontend && pm2 save` (if `pm2 ls` is then
  empty: `systemctl disable --now pm2-root`).
- The `hq-staging` port-80 site file still names `/var/www/house-brand/public`. It only redirects
  to HTTPS, but remove its `DocumentRoot`, `<Directory>` and `<FilesMatch>` lines before deleting
  the old folder, or Apache warns about a missing folder.
- PHP-FPM (`php8.3-fpm`) served only the old backend. If no other site uses it:
  `systemctl disable --now php8.3-fpm`.
- Remove `NEXT_PUBLIC_BUCKETHOSTNAME` from the frontend `.env` and redeploy the frontend.
- Look for S3 links stored in the database (for example images inside blog posts):
  `mysqldump --no-create-info <db> | grep -c 'housebrandp.s3'`.
- Archive and remove `/var/www/house-brand` and `/var/www/housebrand-frontend`.
- Deactivate the AWS access key; keep the bucket as a backup for a while, then delete it.
- Remove the AWS CLI image used for the copy: `docker image rm amazon/aws-cli`.
