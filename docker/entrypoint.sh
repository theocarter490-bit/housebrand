#!/bin/sh
# Backend container start-up. storage/, lang/ and .env are mounted from the server folder, so make
# sure the folders Laravel writes to exist and belong to the web server user, then run the command.
set -e
cd /var/www/html

if [ "$(id -u)" = "0" ]; then
    mkdir -p storage/app/public storage/framework/cache/data storage/framework/sessions \
             storage/framework/testing storage/framework/views storage/logs bootstrap/cache
    # Only files with the wrong owner are changed, so start-up stays quick as uploads grow.
    find storage bootstrap/cache lang -not -user www-data -exec chown www-data:www-data {} + 2>/dev/null || true
    # The admin "General settings" page writes APP_TIMEZONE into .env.
    [ -f .env ] && chown www-data:www-data .env 2>/dev/null || true
fi

exec docker-php-entrypoint "$@"
