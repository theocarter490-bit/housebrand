#!/usr/bin/env bash
# Deploys the HouseBrand backend on the server. GitHub Actions runs it for every push to "main"
# (the production branch) once CI has passed. To run it by hand (in the background, then follow
# the log):
#   nohup bash /var/www/html/housebrand/backend/deploy.sh >/dev/null 2>&1 &
#   tail -f /var/log/housebrand/deploy-backend.log
#
# Steps: update the code, build the new image (the site keeps running on the old one), run the
# database migrations, swap the containers, check that /login answers. If the check fails it goes
# back to the previous image (migrations are not undone).
# Options: --no-pull (deploy the code as it is now), DEPLOY_BRANCH=<branch> (default: main),
#          DEPLOY_SHA=<commit> (deploy that commit of the branch; GitHub Actions passes the one
#          CI tested), HB_PULL_BASE_IMAGES=1 (also refresh the PHP/Node base images, e.g. for
#          security updates).
set -Eeuo pipefail

SCRIPT="$(readlink -f "$0")"
APP_DIR="$(dirname "$SCRIPT")"
BRANCH="${DEPLOY_BRANCH:-main}"
IMAGE="housebrand-backend"
LOG_DIR="/var/log/housebrand"
LOG_FILE="$LOG_DIR/deploy-backend.log"

log() { printf '\n[%s] %s\n' "$(date '+%F %T')" "$*"; }

main() {
    trap 'echo "ERROR: deploy stopped at line $LINENO: $BASH_COMMAND"' ERR
    cd "$APP_DIR"

    # One deploy at a time.
    exec 9>"$LOG_DIR/deploy-backend.lock"
    if ! flock -n 9; then
        echo "Another backend deploy is still running; try again when it has finished."
        return 1
    fi

    if [[ "${1:-}" != "--no-pull" ]]; then
        log "Updating the code to ${DEPLOY_SHA:-origin/$BRANCH}"
        git fetch --prune origin "$BRANCH"
        if [[ -n "${DEPLOY_SHA:-}" ]] && ! git merge-base --is-ancestor "$DEPLOY_SHA" "origin/$BRANCH"; then
            echo "ERROR: commit $DEPLOY_SHA is not on origin/$BRANCH; nothing was deployed."
            return 1
        fi
        git reset --hard "${DEPLOY_SHA:-origin/$BRANCH}"
        # Continue with the version of this script that was just pulled.
        exec bash "$SCRIPT" --no-pull
    fi

    log "Deploying $(git log -1 --format='%h  %s  (%an, %cr)')"

    if [[ ! -f .env ]]; then
        echo "ERROR: $APP_DIR/.env is missing."
        return 1
    fi
    [[ -f lang/en/keyword.php ]] || echo "WARNING: lang/en is missing; the admin will show raw translation keys."
    mkdir -p storage lang
    # The web server in the container runs as www-data (uid 33) and writes to these.
    find storage lang .env -not -uid 33 -exec chown 33:33 {} + 2>/dev/null || true

    if docker image inspect "$IMAGE:latest" >/dev/null 2>&1; then
        docker image tag "$IMAGE:latest" "$IMAGE:previous"
    fi

    log "Building the image (the site keeps running on the old one meanwhile)"
    docker compose build ${HB_PULL_BASE_IMAGES:+--pull} app

    log "Starting Redis if it is not running"
    docker compose up -d redis

    log "Running database migrations with the new image"
    docker compose run --rm -T --no-deps -u www-data app php artisan migrate --force

    log "Switching to the new containers"
    docker compose up -d --remove-orphans

    log "Clearing Laravel caches"
    docker compose exec -T -u www-data app php artisan optimize:clear \
        || echo "WARNING: optimize:clear failed (see storage/logs/laravel.log)."

    log "Checking that the site answers"
    local port host code=000
    port="$(docker compose port app 80 2>/dev/null | awk -F: 'NF { print $NF }')" || true
    host="$(awk '/^APP_URL=/ { sub(/^APP_URL=/, ""); print; exit }' .env | tr -d "\"'" | sed -E 's#^[a-z]+://##; s#[/:].*$##')" || true
    for _ in $(seq 1 30); do
        if [[ -n "$port" ]]; then
            code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
                -H "Host: ${host:-localhost}" -H 'X-Forwarded-Proto: https' \
                "http://127.0.0.1:$port/login" || true)"
            [[ "$code" == 200 ]] && break
        fi
        sleep 2
    done

    if [[ "$code" != 200 ]]; then
        echo "ERROR: /login answered HTTP $code instead of 200."
        docker compose logs --tail=60 app || true
        tail -n 30 storage/logs/laravel.log 2>/dev/null || true
        if docker image inspect "$IMAGE:previous" >/dev/null 2>&1; then
            log "Going back to the previous image (database migrations are not undone)"
            docker image tag "$IMAGE:previous" "$IMAGE:latest"
            docker compose up -d --no-build
        fi
        return 1
    fi
    echo "OK: /login answered 200 on 127.0.0.1:$port"

    log "Regenerating the sitemap (public/sitemap*.xml is inside the container)"
    docker compose exec -T -u www-data app php artisan sitemap:generate \
        || echo "WARNING: sitemap generation failed; it can be run again from the admin panel."

    log "Removing unused old images"
    docker image prune -f --filter "label=housebrand.app=backend" >/dev/null || true

    log "Deploy finished: $(git log -1 --format='%h %s')"
    docker compose ps
}

mkdir -p "$LOG_DIR"
if [[ -n "${HB_DEPLOY_LOGGING:-}" ]]; then
    main "$@"            # re-run after the pull: output already goes to the log
else
    export HB_DEPLOY_LOGGING=1
    main "$@" 2>&1 | tee -a "$LOG_FILE"
fi
