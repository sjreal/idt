#!/usr/bin/env bash
# Pull the exact CI-tested commit and rebuild, including the observability plane.
# Invoked by GitHub Actions over SSM.
set -euo pipefail

TARGET="${1:-origin/main}"
cd /opt/idt

if [[ "$TARGET" =~ ^[0-9a-f]{40}$ ]]; then
  git fetch --depth=1 origin "$TARGET"
  git reset --hard FETCH_HEAD
else
  git fetch --depth=1 origin main
  git reset --hard origin/main
fi

docker compose \
  -f docker-compose.yml \
  -f docker-compose.observability.yml \
  -f deploy/docker-compose.deploy.yml \
  --profile observability \
  up -d --build --remove-orphans

docker image prune -f >/dev/null
