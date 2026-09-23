#!/usr/bin/env bash
# Crea los secretos en el servidor (una sola vez). No sobrescribe los que ya existan.
#   - secrets/grafana_admin_password : contraseña aleatoria del admin de Grafana
#   - secrets/kuma_api_key           : vacío; se rellena con la API key de Uptime Kuma (ver README)
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
mkdir -p secrets

if [ ! -s secrets/grafana_admin_password ]; then
  openssl rand -base64 24 | tr -d '\n' > secrets/grafana_admin_password
  echo "Creada secrets/grafana_admin_password"
fi
touch secrets/kuma_api_key

# Los contenedores no corren como root: Grafana es el uid 472 y Prometheus el 65534 (nobody)
chown 472:472       secrets/grafana_admin_password
chown 65534:65534   secrets/kuma_api_key
chmod 400 secrets/grafana_admin_password secrets/kuma_api_key

[ -f .env ] || { cp .env.example .env; echo "Creado .env a partir de .env.example"; }
