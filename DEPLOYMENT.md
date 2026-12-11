# Deployment (Docker)

The backend (this repo) and the frontend (`housebrand-frontend`) run in Docker on the Contabo
server. The host's Apache still terminates HTTPS for Cloudflare and proxies to the containers.

```
visitor ─ Cloudflare ─ Apache on the host (80/443)
                         ├─ staging.housebrands.com    → 127.0.0.1:3001  frontend container (Next.js)
                         └─ hq-staging.housebrands.com → 127.0.0.1:8081  backend "app" container
backend project (docker-compose.yml): app (Apache + PHP 8.3), scheduler (schedule:work), redis (cache),
                                      queue (optional worker)
MariaDB stays on the host; containers reach it as host.docker.internal (= 172.17.0.1).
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
| Scheduler log | `docker compose logs -f --tail=50 scheduler` |
| Artisan | `docker compose exec -u www-data app php artisan <command>` |
| Shell in the container | `docker compose exec -u www-data app bash` |
| After editing `.env` | `docker compose up -d --force-recreate app scheduler` (`MIX_*` changes need a deploy) |
| Restart everything | `docker compose restart` |

Run artisan as `-u www-data`: files created as root in `storage/` break the site.

## Settings that matter for Docker (`.env`)

| Key | Value in Docker | Why |
| --- | --- | --- |
| `DB_HOST` | `host.docker.internal` | MariaDB runs on the host. Its user must accept connections from `172.%`. |
| `REDIS_HOST` | `redis` | the `redis` container of this project |
| `CACHE_DRIVER` | `redis` | the app uses cache tags: `file` and `database` fail, `array` keeps nothing between requests, `phpredis` is not a store name |
| `APP_TIMEZONE` | e.g. `UTC` | must be set: the event reminder job, which the scheduler runs every minute, fails without it |
| `FILESYSTEM_DISK` | `public` | uploads stay on the server in `storage/app/public`; `s3` stores them in the `AWS_BUCKET` bucket instead |
| `HB_BACKEND_PORT` | `8081` (default) | port on 127.0.0.1 that Apache proxies to |
| `COMPOSE_PROFILES` | `queue` | only if `QUEUE_CONNECTION` is not `sync`: starts the queue worker |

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

```bash
{
echo "== docker"; docker version --format '{{.Server.Version}}'; docker compose version
echo "== ports 8081/3001"; ss -ltn | grep -E ':(8081|3001)\s' || echo "both free"
echo "== disk"; df -h /var/www | tail -n 1
echo "== backend .env"; grep -E '^(APP_ENV|APP_DEBUG|APP_URL|APP_HTTPS|APP_TIMEZONE|DB_HOST|DB_PORT|DB_USERNAME|REDIS_HOST|REDIS_CLIENT|CACHE_DRIVER|SESSION_DRIVER|QUEUE_CONNECTION|FILESYSTEM_DISK|MAIL_MAILER|MAIL_HOST|BROADCAST_DRIVER|AWS_DEFAULT_REGION|AWS_BUCKET)=' /var/www/house-brand/.env
echo "== keys pointing at this machine"; grep -E '=(127\.0\.0\.1|localhost)' /var/www/house-brand/.env | cut -d= -f1
echo "== frontend env files"; ls -la /var/www/housebrand-frontend | grep -E ' \.env'
echo "== frontend URL keys"; cat /var/www/housebrand-frontend/.env* 2>/dev/null | grep -E '^(NODE_ENV|BASE_URL|NEXTAUTH_URL|NEXT_PUBLIC_(PROTOCOL|HOSTNAME|BUCKETHOSTNAME|BACKEND_URL|BASE_URL))='
echo "== cron"; crontab -l 2>/dev/null | grep -v '^#'; ls /etc/cron.d
echo "== php"; php -v | head -n 1; grep -hE '^(upload_max_filesize|post_max_size|memory_limit|max_execution_time|max_input_vars)' /etc/php/*/apache2/php.ini 2>/dev/null
echo "== db users"; mysql -NBe "SELECT user, host FROM mysql.user"
echo "== firewall"; ufw status 2>/dev/null | head -n 8
echo "== pm2"; pm2 ls
echo "== git"; git -C /var/www/house-brand log -1 --format='%h %s'; git -C /var/www/housebrand-frontend log -1 --format='%h %s'
echo "== sizes"; du -sh /var/www/house-brand/storage /var/www/house-brand/lang
echo "== apache vhosts"; grep -lE 'hq-staging|staging\.housebrands' /etc/apache2/sites-enabled/*
echo "== pending migrations"; cd /var/www/house-brand && php artisan migrate:status 2>&1 | grep -iE 'pending|error' | head
} 2>&1 | tee /tmp/hb-precheck.txt
```

Send the output to Claude: the DB grant, `.env` and Apache edits below depend on it.

### 1. Copy the S3 uploads to the server (background, ~1–2 minutes)

The bucket holds ~318 MB in ~1,633 files; the app only uses `uploads/`. The copy changes nothing
for the running site. If the old `.env` already has `FILESYSTEM_DISK=public` (step 0 shows it),
images start being served from the local copies; otherwise they keep coming from S3 until step 4.

```bash
cd /var/www/house-brand
BUCKET="$(grep -E '^AWS_BUCKET=' .env | cut -d= -f2- | tr -d '"')"
docker run -d --name hb-s3-copy --entrypoint sh \
  --env-file <(grep -E '^AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY|DEFAULT_REGION)=' .env | tr -d '"') \
  -v /var/www/house-brand/storage/app/public:/target \
  amazon/aws-cli -c "aws s3 ls s3://$BUCKET/ && aws s3 sync s3://$BUCKET/uploads /target/uploads --no-progress && echo COPY-DONE"
docker logs -f hb-s3-copy
```

When the log ends with `COPY-DONE`:

```bash
docker rm hb-s3-copy
chown -R www-data:www-data /var/www/house-brand/storage/app/public/uploads
find /var/www/house-brand/storage/app/public/uploads -type f | wc -l     # ≈ 1,633
curl -s -o /dev/null -w '%{http_code}\n' https://hq-staging.housebrands.com/storage/uploads/products/342/6ac6b8d32b29a.webp   # 200
```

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
sed -i -E 's/^DB_HOST=.*/DB_HOST=host.docker.internal/; s/^REDIS_HOST=.*/REDIS_HOST=redis/' .env
if grep -q '^FILESYSTEM_DISK=' .env; then sed -i -E 's/^FILESYSTEM_DISK=.*/FILESYSTEM_DISK=public/' .env; else echo 'FILESYSTEM_DISK=public' >> .env; fi
grep -q '^APP_TIMEZONE=' .env || echo 'APP_TIMEZONE=UTC' >> .env    # UTC is the app's default anyway
grep -E '^(DB_HOST|REDIS_HOST|FILESYSTEM_DISK|APP_TIMEZONE|CACHE_DRIVER)=' .env
```

Also from step 0's output: the DB user needs a grant for `172.%` if it only exists for
`localhost`, any other key pointing at `127.0.0.1`/`localhost` (for example `MAIL_HOST`) becomes
`host.docker.internal`, and the frontend needs a single `.env` (merge `.env.production` /
`.env.local` into it if those are what it uses).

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

Start them (backend without the scheduler for now, so scheduled jobs do not run twice):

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

### 4. Switch over

1. Copy what changed on the old site since step 2 (uploads, translations, sessions). The S3 sync
   only fetches files that are new in the bucket, so it takes seconds:

   ```bash
   cd /var/www/house-brand
   BUCKET="$(grep -E '^AWS_BUCKET=' .env | cut -d= -f2- | tr -d '"')"
   docker run --rm --entrypoint sh \
     --env-file <(grep -E '^AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY|DEFAULT_REGION)=' .env | tr -d '"') \
     -v /var/www/house-brand/storage/app/public:/target \
     amazon/aws-cli -c "aws s3 sync s3://$BUCKET/uploads /target/uploads --no-progress"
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

4. Remove the old `schedule:run` cron line if step 0 showed one, then start the scheduler:
   `cd /var/www/html/housebrand/backend && docker compose up -d`.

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
