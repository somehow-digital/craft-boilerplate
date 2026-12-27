#!/bin/bash

exec docker-php-entrypoint --config /Caddyfile --adapter caddyfile 2>&1
