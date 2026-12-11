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
| `/var/www/html/housebrand/backend` | git checkout of this repo (branch `production`) |
| `…/backend/.env` | Laravel settings. Not in git. Also read by `docker compose` (`HB_BACKEND_PORT`, `COMPOSE_PROFILES`, `REDIS_PASSWORD`) and lent to the image build (`MIX_*` values). |
| `…/backend/storage/` | uploads (`storage/app/public/uploads`, served at `/storage`), logs, sessions, the GA4 key (`storage/app/analytics`) |
| `…/backend/lang/` | translations; the admin edits them, so they live outside the image |
| `/var/www/html/housebrand/frontend` | git checkout of `housebrand-frontend` + its `.env` |
| `/var/log/housebrand/` | deploy logs |

Everything else (code, `vendor/`, built admin assets) is inside the image, so `git pull` alone
changes nothing: a deploy rebuilds the image.

## Deploying

**Automatic:** push (or merge) to `production`. GitHub Actions ("Deploy backend") connects with the
existing `PROD_REMOTE_HOST`, `PROD_REMOTE_USERNAME` and `PROD_REMOTE_SSH_PRIVATE_KEY` secrets and
runs `deploy.sh` on the server. The run log is in the Actions tab and in
`/var/log/housebrand/deploy-backend.log`.

`deploy.sh`:
1. resets the checkout to `origin/production`;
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

Options: `--no-pull` deploys the checkout as it is; `DEPLOY_BRANCH=main` deploys another branch;
`HB_PULL_BASE_IMAGES=1` also refreshes the PHP/Node base images (security updates).

**Rollback** to the image that ran before the last deploy:

```bash
cd /var/www/html/housebrand/backend
docker image tag housebrand-backend:previous housebrand-backend:latest
docker compose up -d --no-build
```

For anything older, revert the commit on `production` and let the deploy run.

## CI

`.github/workflows/ci.yml` runs on pull requests and pushes to `main`: it builds the image the
same way the server does, checks every PHP file for syntax errors and makes sure Laravel boots.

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

The Docker files must be on GitHub first: push this work to `main` (that does not deploy).

```bash
mkdir -p /var/www/html/housebrand /var/log/housebrand
rsync -a --exclude node_modules --exclude vendor /var/www/house-brand/ /var/www/html/housebrand/backend/
rsync -a --exclude node_modules --exclude .next  /var/www/housebrand-frontend/ /var/www/html/housebrand/frontend/

# Code owned by root (git refuses folders owned by another user); what the web server writes by www-data (uid 33).
chown -R root:root /var/www/html/housebrand
chown -R 33:33 /var/www/html/housebrand/backend/storage /var/www/html/housebrand/backend/lang /var/www/html/housebrand/backend/.env

cd /var/www/html/housebrand/backend  && git fetch origin main && git reset --hard origin/main
cd /var/www/html/housebrand/frontend && git fetch origin main && git reset --hard origin/main
```

Backend `.env` for Docker (the old folder keeps its own `.env`):

```bash
cd /var/www/html/housebrand/backend
cp -p .env .env.before-docker
sed -i -e '$a\' .env      # make sure the last line ends with a newline before appending
sed -i -E 's/^REDIS_HOST=.*/REDIS_HOST=redis/; s/^DB_HOST=.*/DB_HOST=localhost/' .env
sed -i '/^DB_SOCKET=/d' .env; echo 'DB_SOCKET=/run/mysqld/mysqld.sock' >> .env
sed -i '/^FILESYSTEM_DISK=/d' .env; echo 'FILESYSTEM_DISK=public' >> .env
grep -q '^APP_TIMEZONE=' .env || echo 'APP_TIMEZONE=UTC' >> .env    # UTC is the app's default
grep -E '^(DB_HOST|DB_SOCKET|REDIS_HOST|FILESYSTEM_DISK|APP_TIMEZONE|CACHE_DRIVER)=' .env
```

Any other key that points at `127.0.0.1` or `localhost` (step 0 lists them) must become
`host.docker.internal`, except `DB_HOST`, which the socket makes irrelevant, and
`MEMCACHED_HOST`, which is unused with `CACHE_DRIVER=redis`.

The frontend reads a single `.env` (it was `.env.production` under PM2; merge `.env.local` into it
if that exists too):

```bash
cd /var/www/html/housebrand/frontend
[ -f .env ] || cp -p .env.production .env
```

### 3. Build and start the new containers on the spare ports (background builds)

The old site keeps serving everything during this step.

```bash
cd /var/www/html/housebrand/backend
nohup sh -c 'docker compose build && echo BUILD-OK' > /var/log/housebrand/first-build-backend.log 2>&1 &
tail -f /var/log/housebrand/first-build-backend.log        # ends with BUILD-OK (5–10 min)

cd /var/www/html/housebrand/frontend
nohup sh -c 'docker compose build && echo BUILD-OK' > /var/log/housebrand/first-build-frontend.log 2>&1 &
tail -f /var/log/housebrand/first-build-frontend.log       # ends with BUILD-OK (5–10 min)
```

Start them (the scheduler stays off unless `COMPOSE_PROFILES` turns it on):

```bash
cd /var/www/html/housebrand/backend  && docker compose up -d app redis && docker compose ps
cd /var/www/html/housebrand/frontend && docker compose up -d && docker compose ps

curl -s -o /dev/null -w 'backend  %{http_code}\n' -H 'Host: hq-staging.housebrands.com' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8081/login
curl -s -o /dev/null -w 'image    %{http_code}\n' -H 'Host: hq-staging.housebrands.com' http://127.0.0.1:8081/storage/uploads/products/342/6ac6b8d32b29a.webp
curl -s -o /dev/null -w 'frontend %{http_code}\n' -H 'Host: 127.0.0.1:3000' http://127.0.0.1:3001/product
cd /var/www/html/housebrand/frontend && docker compose logs --tail=50 web | grep -c 'API Fetch Error'   # 0
```

All three should print 200, and the last line 0. If not: `docker compose logs --tail=80 app` (or `web`) and
`tail -n 50 storage/logs/laravel.log`. (Frontend pages load their data from the site's own
`/api/bff` address, taken from the request's host. Apache sends the visitor's host;
`Host: 127.0.0.1:3000` makes the container call itself, since it listens on 3000 inside.)

Back up the database, then run the migrations the old deploys never ran (they called
`php artisan migrate` without `--force`, which Laravel refuses in production). The old site runs
the same code and needs them too:

```bash
cd /var/www/html/housebrand/backend
U=$(grep '^DB_USERNAME=' .env | cut -d= -f2- | tr -d "\"'")
P=$(grep '^DB_PASSWORD=' .env | cut -d= -f2- | tr -d "\"'")
D=$(grep '^DB_DATABASE=' .env | cut -d= -f2- | tr -d "\"'")
MYSQL_PWD="$P" mysqldump --single-transaction --no-tablespaces -u "$U" "$D" | gzip > /root/hb-db-$(date +%F).sql.gz
unset U P D; ls -lh /root/hb-db-*.sql.gz
docker compose run --rm -T --no-deps -u www-data app php artisan migrate --force
```

### 4. Switch over

1. Copy what changed on the old site since step 2 (uploads, translations, sessions). The S3 sync
   only fetches files that are new in the bucket, so it takes seconds:

   ```bash
   cd /var/www/house-brand
   B=$(grep '^AWS_BUCKET=' .env | cut -d= -f2- | tr -d "\"'")
   grep -E '^AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY|DEFAULT_REGION)=' .env | tr -d "\"'" > /root/hb-aws.env
   V=/var/www/house-brand/storage/app/public:/target
   docker run --rm --env-file /root/hb-aws.env -v $V amazon/aws-cli s3 sync s3://$B/uploads /target/uploads --no-progress
   rm /root/hb-aws.env
   rsync -a --ignore-existing /var/www/house-brand/storage/app/ /var/www/html/housebrand/backend/storage/app/
   rsync -a /var/www/house-brand/lang/ /var/www/html/housebrand/backend/lang/
   rsync -a /var/www/house-brand/storage/framework/sessions/ /var/www/html/housebrand/backend/storage/framework/sessions/
   chown -R 33:33 /var/www/html/housebrand/backend/storage /var/www/html/housebrand/backend/lang
   ```

2. Apache (back up the vhost files first, `cp file file.bak-$(date +%F)`):
   - `hq-staging.housebrands.com`: replace the `DocumentRoot /var/www/house-brand/public` part with
     ```apache
     ProxyPreserveHost On
     RequestHeader set X-Forwarded-Proto "https"
     ProxyPass / http://127.0.0.1:8081/
     ProxyPassReverse / http://127.0.0.1:8081/
     ProxyTimeout 300
     ```
   - `staging.housebrands.com`: change `127.0.0.1:3000` to `127.0.0.1:3001`.
   - `a2enmod headers proxy proxy_http && apachectl configtest && systemctl reload apache2`

3. Stop the old frontend: `pm2 delete hbrand-frontend && pm2 save` (if `pm2 ls` is then empty:
   `systemctl disable --now pm2-root`).

4. Event reminders: the old setup never ran the scheduler (step 0 found no cron line or other
   job), so none are sent today. To turn them on, add `COMPOSE_PROFILES=scheduler` to the backend
   `.env`, then `cd /var/www/html/housebrand/backend && docker compose up -d`. They are real
   emails to each event's owner and audience.

5. Check in a browser: staging home page, product images (URLs under
   `hq-staging.housebrands.com/storage/...`), admin login, upload a test image (it must appear in
   `storage/app/public/uploads`).

### 5. Turn on the automatic deploys

Merge `main` into `production` in both repos. The "Deploy backend" / "Deploy frontend" workflows
run `deploy.sh` in the new folders; follow them in the Actions tab or with
`tail -f /var/log/housebrand/deploy-*.log`.

### 6. Clean up (after a few quiet days)

- Remove `NEXT_PUBLIC_BUCKETHOSTNAME` from the frontend `.env` and redeploy the frontend.
- Look for S3 links stored in the database (for example images inside blog posts):
  `mysqldump --no-create-info <db> | grep -c 'housebrandp.s3'`.
- Archive and remove `/var/www/house-brand` and `/var/www/housebrand-frontend`.
- Deactivate the AWS access key; keep the bucket as a backup for a while, then delete it.
- Remove the AWS CLI image used for the copy: `docker image rm amazon/aws-cli`.
