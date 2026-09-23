#!/usr/bin/env bash
# Sube el proyecto al VPS y (re)arranca el panel. Uso: ./scripts/deploy.sh [root@IP]
# No toca .env ni secrets/ del servidor.
set -euo pipefail
cd "$(dirname "$0")/.."
TARGET="${1:-root@161.97.67.178}"
DIR=/opt/panel

rsync -az --delete \
  --exclude .git --exclude .env --exclude 'secrets/' --exclude docs/ --exclude .DS_Store \
  ./ "$TARGET:$DIR/"

ssh "$TARGET" "cd $DIR && ./scripts/init-secrets.sh && docker compose -p panel up -d --remove-orphans && docker compose -p panel ps"
