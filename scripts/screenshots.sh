#!/usr/bin/env bash
# Regenera las capturas del README (docs/screenshots/) sin usar la cuenta de admin de Grafana:
# levanta en el VPS un Grafana temporal de solo lectura (anónimo, solo en 127.0.0.1) con el mismo
# dashboard y el mismo Prometheus, lo fotografía con Playwright/Chromium y lo borra todo al terminar.
#   Uso: [RANGE=6h] ./scripts/screenshots.sh [root@IP]   (RANGE = periodo que muestran las gráficas)
set -euo pipefail
cd "$(dirname "$0")/.."
TARGET="${1:-root@161.97.67.178}"
PLAYWRIGHT_IMAGE=mcr.microsoft.com/playwright/python:v1.63.0-noble
RANGE="${RANGE:-6h}"
GRAFANA_IMAGE=$(grep -m1 -oE 'grafana/grafana:[0-9.]+' docker-compose.yml)

ssh "$TARGET" "PLAYWRIGHT_IMAGE=$PLAYWRIGHT_IMAGE GRAFANA_IMAGE=$GRAFANA_IMAGE RANGE=$RANGE bash -s" <<'REMOTE'
set -euo pipefail
WORK=$(mktemp -d)
PW_VERSION=$(echo "$PLAYWRIGHT_IMAGE" | sed -E 's/.*:v([0-9.]+)-.*/\1/')   # el paquete de Python no viene en la imagen
cleanup() { docker rm -f panel-grafana-shot >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
docker rm -f panel-grafana-shot >/dev/null 2>&1 || true   # restos de una ejecución anterior

docker run -d --name panel-grafana-shot --network panel_edge \
  -e GF_AUTH_ANONYMOUS_ENABLED=true -e GF_AUTH_ANONYMOUS_ORG_ROLE=Viewer -e GF_AUTH_DISABLE_LOGIN_FORM=true \
  -e GF_SECURITY_ADMIN_PASSWORD="$(openssl rand -hex 16)" -e GF_USERS_DEFAULT_LANGUAGE=es-ES \
  -e GF_ANALYTICS_REPORTING_ENABLED=false -e GF_NEWS_NEWS_FEED_ENABLED=false -e TZ=Europe/Madrid \
  -v /opt/panel/grafana/provisioning/datasources:/etc/grafana/provisioning/datasources:ro \
  -v /opt/panel/grafana/provisioning/dashboards:/etc/grafana/provisioning/dashboards:ro \
  -v /opt/panel/grafana/dashboards:/var/lib/grafana/dashboards:ro \
  "$GRAFANA_IMAGE" >/dev/null
docker network connect panel_monitoring panel-grafana-shot

# Esperar a que Grafana no solo responda, sino que ya consulte a Prometheus (si no, los paneles salen en error)
IP=$(docker inspect -f '{{(index .NetworkSettings.Networks "panel_edge").IPAddress}}' panel-grafana-shot)
QUERY='{"queries":[{"refId":"A","datasource":{"type":"prometheus","uid":"prometheus"},"expr":"up","instant":true}],"from":"now-5m","to":"now"}'
for _ in $(seq 60); do
  curl -sf -X POST "http://$IP:3000/api/ds/query" -H 'Content-Type: application/json' -d "$QUERY" | grep -q '"status":200' && break
  sleep 2
done

cat > "$WORK/shot.py" <<'PY'
import asyncio
from playwright.async_api import async_playwright

URL = "http://panel-grafana-shot:3000/d/vps-overview/vps-roviradev?orgId=1&from=now-__RANGE__&to=now&kiosk&theme=dark"

async def main():
    async with async_playwright() as p:
        b = await p.chromium.launch()
        pg = await b.new_page(viewport={"width": 1600, "height": 2350}, locale="es-ES", timezone_id="Europe/Madrid")
        await pg.goto(URL, wait_until="networkidle")
        await pg.wait_for_timeout(6000)
        await pg.screenshot(path="/out/dashboard.png")

        async def top(text):
            box = await pg.get_by_text(text, exact=True).first.bounding_box()
            return box["y"] - 8
        width = pg.viewport_size["width"]
        s, k, c = await top("Servidor"), await top("Servicios (Uptime Kuma)"), await top("Contenedores")
        bottom = await pg.evaluate("Math.max(...[...document.querySelectorAll('.react-grid-item')].map(e => e.getBoundingClientRect().bottom))")
        await pg.screenshot(path="/out/servidor.png", clip={"x": 0, "y": s, "width": width, "height": k - s})
        await pg.screenshot(path="/out/servicios.png", clip={"x": 0, "y": k, "width": width, "height": c - k})
        await pg.screenshot(path="/out/contenedores.png", clip={"x": 0, "y": c, "width": width, "height": bottom - c + 8})
        await b.close()

asyncio.run(main())
PY

sed -i "s/__RANGE__/$RANGE/" "$WORK/shot.py"
docker run --rm --name panel-screenshot --network panel_edge -v "$WORK:/out" "$PLAYWRIGHT_IMAGE" \
  sh -c "pip install -q --root-user-action=ignore --break-system-packages playwright==$PW_VERSION && python /out/shot.py"
rm -f "$WORK/shot.py"
mkdir -p /root/panel-screenshots && mv "$WORK"/*.png /root/panel-screenshots/
REMOTE

mkdir -p docs/screenshots
scp -q "$TARGET:/root/panel-screenshots/*.png" docs/screenshots/
ssh "$TARGET" 'rm -rf /root/panel-screenshots'
ls -1 docs/screenshots
