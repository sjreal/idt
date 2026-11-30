#!/usr/bin/env bash
# Pull the latest main and rebuild. Invoked by GitHub Actions over SSM.
set -euo pipefail

cd /opt/idt
git fetch --depth=1 origin main
git reset --hard origin/main

docker compose \
  -f docker-compose.yml \
  -f deploy/docker-compose.deploy.yml \
  up -d --build --remove-orphans

docker image prune -f >/dev/null
