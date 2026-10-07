# Endurecimiento del VPS y del repositorio — diseño

Fecha: 2026-10-07 · Rama: `endurecimiento` · Estado: pendiente de revisión

## 1. Contexto

El panel (Nginx + Grafana + Prometheus + node-exporter + cAdvisor + Uptime Kuma) funciona detrás del
Caddy del host. Una auditoría de solo lectura del servidor encontró:

- SSH: ya no acepta contraseñas; `root` entra con clave (`PermitRootLogin prohibit-password`),
  `MaxAuthTries 6`, `X11Forwarding yes`. Los drop-ins de `sshd_config.d/` (`50-…`, `60-…`) solo fijan
  `PasswordAuthentication no`. sshd se activa por socket (`ssh.socket`).
- El usuario `ubuntu` (uid 1000) tiene `NOPASSWD:ALL` vía `/etc/sudoers.d/90-cloud-init-users`. Es el
  mismo uid con el que corre un contenedor de otro proyecto: escapar de él daría root sin contraseña.
- fail2ban no está instalado; unattended-upgrades sí y está activo.
- Todos los puertos publicados por Docker (de este y de otros proyectos) están en `127.0.0.1`.
  `DOCKER-USER` está vacía. Docker 29 con backend iptables; IPv6 público en la interfaz externa.
- `docker-socket-proxy` (con `CONTAINERS=1`) solo lo usa Uptime Kuma, que nunca se ha configurado
  (sin base de datos ni monitores) y no ha hecho ninguna petición al proxy.
- cAdvisor corre con `privileged: true` y monta `/var/run` (socket de Docker y de containerd).
  `kernel.dmesg_restrict = 1`; cgroup v2.
- Caddy 2.11 como servicio systemd (`--environ`, sin `EnvironmentFile`). El Caddyfile del host sirve
  también sitios de otros proyectos.
- El repositorio público contiene la IP del VPS, `root@`, el dominio real y un mapa de los servicios.

## 2. Objetivos

1. Reducir el acceso del panel a la API de Docker al mínimo imprescindible.
2. cAdvisor sin `privileged`.
3. Una capa de autenticación en Caddy delante de `panel.*` y `status.*`, y cabeceras de seguridad.
4. `read_only`, `no-new-privileges`, límites y versiones fijas en todos los contenedores donde sea viable.
5. Ningún dato real de la infraestructura (IP, dominio, usuarios, proveedor, servicios ajenos) en el repo.
6. SSH endurecido sin riesgo de quedarse fuera: usuario no-root con sudo (con contraseña), sin root,
   fail2ban y parches automáticos.
7. Una red de seguridad en `DOCKER-USER` para que un puerto publicado por error no quede expuesto.
8. Documentar cómo rotar a una clave ed25519 con passphrase.

No objetivos: desplegar, modificar el servidor, tocar `.env`/secretos, reescribir el historial de git,
cambiar `main`.

## 3. Decisiones (aprobadas)

| Tema | Decisión |
|---|---|
| Organización | Un solo diseño, un plan y una rama (`endurecimiento`) |
| sudo | Con contraseña. La pone el administrador con `passwd`; ningún script la conoce |
| Tests | Locales (shellcheck, bats, tests de política) + GitHub Actions en Ubuntu 24.04 desechable |
| Capa previa en Caddy | `basic_auth` con hash bcrypt desde variables de entorno |
| Vigilancia de contenedores | Quitar `docker-socket-proxy`; usar cAdvisor en Grafana |
| Anti-bloqueo SSH | Dos fases + vuelta atrás automática a los 10 min salvo `confirm` |
| Docker / UFW | Regla de seguridad opcional en `DOCKER-USER` + auditoría + test de política |
| `ubuntu` | Retirar su `NOPASSWD` con un fichero de sudoers posterior |

## 4. Diseño por componentes

### 4.1 `docker-compose.yml`

- Se eliminan el servicio `docker-socket-proxy` y la red `docker-api`. Uptime Kuma queda para
  comprobaciones HTTP. Comentario en el compose: por qué no se le da la API de Docker
  (`CONTAINERS=1` permite `inspect`, que expone las variables de entorno de todos los contenedores).
- cAdvisor es el único servicio con acceso a la API de Docker (la necesita para nombrar contenedores):
  - sin `privileged`; `cap_drop: [ALL]` y solo las capabilities que demuestren ser necesarias en CI
    (punto de partida: `SYSLOG` para `/dev/kmsg` con `dmesg_restrict=1`);
  - montajes de solo lectura de la documentación de cAdvisor; `devices: /dev/kmsg`;
  - se intentará que use un proxy de solo lectura (`CONTAINERS=1`, `INFO=1`, sin POST) en una red
    interna dedicada solo a cAdvisor. Si su conector de Docker exige además el socket de containerd
    (equivalente a root), el proxy no aporta y se mantiene el montaje de `/var/run` en solo lectura;
  - en cualquier caso: red interna sin salida a Internet, sin puertos, `read_only`, y un comentario
    con el riesgo residual (comprometer cAdvisor ≈ controlar Docker);
  - criterio de aceptación: métricas de CPU, memoria y red por contenedor con nombre. Si la red por
    contenedor solo funciona con `SYS_ADMIN`, se para y se consulta.
- Todos los servicios: `read_only: true` con `tmpfs` solo donde la imagen escriba
  (Nginx: `/var/cache/nginx`, `/var/run`, `/etc/nginx/conf.d`; Grafana y Kuma: `/tmp`);
  `no-new-privileges` (ya está); `cap_drop: [ALL]` en los que corren sin root (Grafana, Prometheus,
  node-exporter); `mem_limit` y `cpus` (ya están). Kuma pasa a usuario `node` si las pruebas lo
  confirman. Imágenes con versión fija (ya lo están; prohibido `latest`).
- La unión de Kuma a redes de otros proyectos sale del compose base a
  `docker-compose.override.example.yml` (genérico). El override real solo existe en el servidor;
  `deploy.sh` no lo sube ni lo borra.
- Grafana: nuevo panel «Contenedores en marcha» (línea temporal por contenedor a partir de
  `container_last_seen` de cAdvisor; un hueco = contenedor parado).

### 4.2 Caddy

- `caddy/Caddyfile.snippet` sin dominios reales: `{$PANEL_DOMAIN}, {$STATUS_DOMAIN} { … }` con
  `basic_auth { {$PANEL_AUTH_USER} {$PANEL_AUTH_HASH} }`, `request_header -Authorization` (para que
  Grafana no intente usar esas credenciales) y `reverse_proxy 127.0.0.1:8080`.
- Cabeceras con `header { defer … }`: HSTS (`max-age=31536000`), `X-Content-Type-Options: nosniff`,
  `X-Frame-Options: DENY`, `Referrer-Policy: strict-origin-when-cross-origin`, sin `Server`. `defer`
  sustituye las de Grafana/Kuma (sin duplicados). Esas cabeceras se quitan de Nginx.
- `scripts/set-panel-auth.sh` (root, en el servidor, interactivo; modo no interactivo solo para CI vía
  variables `PANEL_AUTH_*`): pide usuario y contraseña dos veces sin eco → `caddy hash-password` →
  escribe `/etc/caddy/panel.env` (root, 600) con dominios, usuario y hash → drop-in
  `/etc/systemd/system/caddy.service.d/panel-env.conf` con `EnvironmentFile=` → `daemon-reload` →
  `caddy validate` como usuario `caddy` con esas variables → aviso de corte breve → `systemctl restart
  caddy`. Si la validación falla, restaura los ficheros anteriores y no reinicia.
- Riesgo a verificar en CI: los `$` del hash bcrypt al pasar por `EnvironmentFile`. Plan B: guardar
  el hash en base64, que Caddy también acepta.
- Con la capa previa, `status.*` puede publicarse antes de crear la cuenta de admin de Kuma.

### 4.3 `scripts/harden-ssh.sh` (root, en el servidor, idempotente)

- `setup <usuario>`: crea el usuario (grupo `sudo`) si no existe; copia `/root/.ssh/authorized_keys`
  sin duplicados (700/600, dueño correcto); si no tiene contraseña, lanza `passwd <usuario>`
  (interactivo) y, sin TTY, se detiene con instrucciones; instala fail2ban con
  `/etc/fail2ban/jail.d/sshd-hardening.local` (`backend = systemd`, `maxretry = 5`, `findtime = 10m`,
  `bantime = 1h`, `bantime.increment = true`); asegura unattended-upgrades
  (`20auto-upgrades` + `52-hardening`: solo seguridad, sin reinicio automático); si `ubuntu` tiene
  `NOPASSWD` y no es el usuario elegido, añade `/etc/sudoers.d/99-hardening` que exige contraseña
  (validado con `visudo -c`; sin tocar el fichero de cloud-init).
- `lock <usuario>`: precondiciones (usuario en `sudo`, contraseña fijada, claves válidas con
  `ssh-keygen -l`, permisos) → escribe `/etc/ssh/sshd_config.d/99-hardening.conf` con
  `PermitRootLogin no`, `PasswordAuthentication no`, `KbdInteractiveAuthentication no`,
  `PubkeyAuthentication yes`, `MaxAuthTries 3`, `AllowUsers <usuario>`, `X11Forwarding no` →
  `sshd -t` → `sshd -T` debe dar exactamente esos valores (si un drop-in anterior los pisa: deshace y
  explica) → programa la vuelta atrás (`systemd-run`, 10 min, configurable) → recarga sshd sin cerrar
  sesiones → aviso: probar en otra terminal (`ssh`, `sudo -v`) y ejecutar `confirm`.
- `confirm`: cancela la vuelta atrás. `status`: solo lectura.
- Fallos: cualquier error antes de recargar deja la configuración como estaba.

### 4.4 Docker y UFW

- `scripts/audit-docker-ports.sh` (solo lectura): puertos publicados de todos los contenedores,
  marca los que no estén en loopback, y estado de `DOCKER-USER`.
- `scripts/docker-firewall-guard.sh install|uninstall|status`: instala un aplicador de reglas y una
  unidad systemd `After=docker.service`/`PartOf=docker.service`. Reglas en `DOCKER-USER` (iptables e
  ip6tables), marcadas con comentario, idempotentes: desde la interfaz pública (autodetectada,
  sobrescribible), `ESTABLISHED,RELATED → RETURN`, puertos permitidos opcionales → `RETURN`,
  conexiones nuevas → `DROP`. No afecta a la salida de los contenedores ni al tráfico de Caddy hacia
  `127.0.0.1`.

### 4.5 Repositorio y documentación

- `deploy.sh` y `screenshots.sh`: `DEPLOY_HOST`/`DEPLOY_USER` desde el entorno o un `.env` local
  (ignorado por git); sin valores por defecto. Despliegue: `rsync` a una carpeta del usuario (sin
  sudo) → una orden `ssh -t` con una sola contraseña de sudo que copia a `/opt/panel` (excluye `.env`,
  `secrets/`, el override) y hace `compose up`.
- Valores genéricos en README, `.env.example` (sección de despliegue local), snippet de Caddy,
  dashboard (título, enlace) y etiqueta `instance_name` de Prometheus. El README pierde el mapa real
  (dominios, proveedor, servicios ajenos, puertos y redes reales).
- README: sección «Seguridad» (capas, orden de aplicación en el servidor) y «Rotar a una clave
  ed25519 con passphrase» (generar con `-a 100`, llavero de macOS, añadir, probar en otra sesión,
  retirar la vieja y comprobar el rechazo), con `<usuario>`/`<servidor>`.
- Capturas existentes: muestran nombres de contenedores; rehacerlas exige arrancar contenedores en el
  servidor, así que se mantienen y se señala.
- Historial: la IP y el dominio están en los commits publicados. Recomendación en el resumen final;
  no se reescribe sin aprobación explícita.

## 5. Pruebas

Locales (`tests/run.sh`):
- shellcheck de todos los scripts;
- bats con comandos simulados y raíz falsa para la lógica de `harden-ssh.sh`,
  `docker-firewall-guard.sh` y `set-panel-auth.sh`;
- política del compose (Python + PyYAML): puertos solo en `127.0.0.1`, sin `privileged`, sin `latest`
  ni imágenes sin versión, límites en todos, `no-new-privileges`, `read_only` salvo excepciones
  listadas con motivo, socket de Docker solo en cAdvisor;
- limpieza: falla si aparece una IPv4 pública, `root@` o el dominio real.

GitHub Actions (`ubuntu-24.04`):
- stack: `compose up` sin override; todo sano con `read_only`; cAdvisor sin `privileged` expone
  CPU, memoria y red por contenedor con nombre;
- Caddy: sin credenciales 401; con credenciales llega a Grafana; cabeceras presentes una sola vez;
  el hash sobrevive a `EnvironmentFile`;
- SSH: `setup` + `lock` reales; entra el usuario con su clave; `root` y contraseña rechazados;
  `sshd -T` correcto; la vuelta atrás restaura; `confirm` la cancela; segunda ejecución sin cambios;
  fail2ban activo con la jaula `sshd`;
- guard de Docker: un contenedor publicado en `0.0.0.0` es accesible desde un *network namespace*
  externo antes de instalar la regla y deja de serlo después; la salida del contenedor sigue funcionando.

## 6. Riesgos y puntos abiertos

- Capabilities exactas de cAdvisor: se determinan en CI con el criterio de aceptación de 4.1.
- `$` del hash bcrypt en `EnvironmentFile`: plan B en 4.2.
- Reiniciar Caddy corta un instante todos los sitios del host: el script lo avisa.
- El aplicador de reglas depende del nombre de la interfaz pública; se autodetecta por la ruta por
  defecto y puede fijarse a mano.
