#!/bin/bash

# The default script lacks exec, so the server never receives SIGTERM.
exec docker-php-entrypoint --config /Caddyfile --adapter caddyfile 2>&1
