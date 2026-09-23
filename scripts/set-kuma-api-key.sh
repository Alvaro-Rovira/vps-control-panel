#!/usr/bin/env bash
# Guarda la API key de Uptime Kuma para que Prometheus pueda leer sus métricas.
# Ejecútalo EN EL SERVIDOR: pide la clave sin mostrarla en pantalla ni guardarla en el historial.
set -euo pipefail
cd "$(dirname "$0")/.."
read -rsp "API key de Uptime Kuma (empieza por uk): " KEY; echo
[ -n "$KEY" ] || { echo "Vacía, no cambio nada"; exit 1; }
chmod 600 secrets/kuma_api_key
printf '%s' "$KEY" > secrets/kuma_api_key
chown 65534:65534 secrets/kuma_api_key && chmod 400 secrets/kuma_api_key
docker compose -p panel restart prometheus >/dev/null
echo "Guardada. En ~30 s el estado de los servicios aparecerá en Grafana."
