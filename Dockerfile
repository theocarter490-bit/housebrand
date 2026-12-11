# syntax=docker/dockerfile:1

# HouseBrand backend (Laravel 10): PHP + Apache with the code and the built admin assets inside.
# docker-compose.yml mounts the server's .env, storage/ (uploads, logs, sessions) and lang/.

ARG PHP_VERSION=8.3
ARG NODE_VERSION=18

# ---------- PHP + Apache with the extensions the app needs ----------
FROM php:${PHP_VERSION}-apache AS base

COPY --from=mlocati/php-extension-installer:2 /usr/bin/install-php-extensions /usr/local/bin/
RUN install-php-extensions bcmath exif gd intl opcache pcntl pdo_mysql redis zip

RUN mv "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini" \
 && a2enmod rewrite remoteip
COPY docker/php/php.ini "$PHP_INI_DIR/conf.d/zz-housebrand.ini"
COPY docker/apache/vhost.conf /etc/apache2/sites-available/000-default.conf
COPY --from=composer:2 /usr/bin/composer /usr/bin/composer

WORKDIR /var/www/html

# ---------- Admin panel assets (laravel-mix, Node 18 as in .nvmrc) ----------
FROM node:${NODE_VERSION}-bookworm-slim AS assets

# git: package.json pulls bootstrap-select straight from GitHub.
RUN apt-get update \
 && apt-get install -y --no-install-recommends git ca-certificates \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
ENV HUSKY=0
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci --no-audit --no-fund

# artisan: laravel-mix only uses public/ as its output folder when it finds this file.
COPY artisan webpack.mix.js ./
COPY resources ./resources
COPY public ./public
# Mix reads MIX_* values (Pusher keys for the chat) from .env, so the server's .env is lent to
# this step as a build secret. It is not stored in the image.
RUN --mount=type=secret,id=laravel_env,target=/app/.env npm run prod

# ---------- Final image ----------
FROM base AS app

LABEL housebrand.app="backend"
ENV COMPOSER_ALLOW_SUPERUSER=1 \
    COMPOSER_CACHE_DIR=/tmp/composer-cache

COPY composer.json composer.lock ./
RUN --mount=type=cache,target=/tmp/composer-cache \
    composer install --no-dev --no-scripts --no-autoloader --prefer-dist --no-interaction --no-progress

COPY . .
COPY --from=assets /app/public ./public

# public/ belongs to www-data so "Generate sitemap" can write public/sitemap*.xml;
# /var/www/.config and .local let "php artisan tinker" run as www-data.
RUN mkdir -p storage/app/public storage/framework/cache/data storage/framework/sessions \
             storage/framework/testing storage/framework/views storage/logs bootstrap/cache lang \
 && composer dump-autoload --no-dev --optimize --no-interaction \
 && ln -sfn ../storage/app/public public/storage \
 && chown -R www-data:www-data storage bootstrap/cache lang \
 && chown www-data:www-data public \
 && mkdir -p /var/www/.config /var/www/.local/share \
 && chown -R www-data:www-data /var/www/.config /var/www/.local

COPY --chmod=755 docker/entrypoint.sh /usr/local/bin/housebrand-entrypoint

EXPOSE 80
ENTRYPOINT ["housebrand-entrypoint"]
CMD ["apache2-foreground"]
