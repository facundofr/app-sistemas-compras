#!/usr/bin/env bash
# Levanta app-compras (Pedidos Sistemas) en ESTE servidor con todos los datos del paquete.
# Se corre en el servidor NUEVO, dentro de la carpeta del paquete descomprimido:
#
#   bash instalar.sh                      instala en /opt/pedidos-sistemas
#   bash instalar.sh /otra/carpeta        instala en otra carpeta
#   APP_PORT=3005 bash instalar.sh        fuerza el puerto local (si no, usa 3000 o el primero libre)
#
# Qué hace: copia el código, carga la imagen, crea la base, restaura los datos, verifica tabla por
# tabla que llegaron completos y recién ahí arranca la app. Solo levanta la base y la app: NO toca
# los puertos 80/443 ni el servidor web que ya existe. Se puede volver a correr si algo falla a mitad
# de camino; nunca pisa una instalación que ya tenga datos distintos.
set -euo pipefail

PAQ=$(cd "$(dirname "$0")" && pwd)
DIR=${1:-/opt/pedidos-sistemas}
PROYECTO=${PROYECTO:-pedidos-sistemas}
IMAGEN=pedidos-sistemas:latest
SELLO=$(basename "$PAQ")
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

paso()  { echo; echo "==> $*"; }
falla() { echo; echo "ERROR: $*" >&2; exit 1; }
# -p fijo en TODOS los comandos: nunca depender del nombre de la carpeta.
dc()  { (cd "$DIR" && docker compose -p "$PROYECTO" "$@"); }
sql() { dc exec -T db sh -c 'psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"'; }
huella_base()     { sql < "$PAQ/verificar.sql" | LC_ALL=C sort; }
lista_archivos()  { dc run --rm --no-deps -T app sh -c 'cd /app/uploads && find . -type f -exec md5sum {} +' | LC_ALL=C sort; }
puerto_libre() {
  if command -v ss >/dev/null 2>&1 && ss -Htln "sport = :$1" | grep -q .; then return 1; fi
  ! docker ps --format '{{.Ports}}' | grep -qE "[:.]$1->"
}

paso "1/9 Revisando el paquete"
(cd "$PAQ" && sha256sum --quiet -c SHA256SUMS) || falla "El paquete está incompleto o dañado. Copialo de nuevo."
sed 's/^/    /' "$PAQ/info.txt"

paso "2/9 Revisando Docker"
command -v docker >/dev/null 2>&1 || falla "Este servidor no tiene Docker. Ver LEEME.md, paso 0."
docker compose version >/dev/null 2>&1 || falla "Falta 'docker compose' (v2). Ver LEEME.md, paso 0."
docker info >/dev/null 2>&1 || falla "Este usuario no puede usar Docker. Corré:  sudo bash $0 $DIR"
echo "    $(docker compose version)"
if docker volume inspect "${PROYECTO}_pgdata" >/dev/null 2>&1 && [ "$(cat "$DIR/.migracion" 2>/dev/null)" != "$SELLO" ]; then
  falla "Ya hay una instalación de Pedidos Sistemas en este servidor (volumen ${PROYECTO}_pgdata) que no viene de este paquete. No la toco."
fi

paso "3/9 Copiando el código a $DIR"
mkdir -p "$DIR" 2>/dev/null && [ -w "$DIR" ] \
  || falla "No puedo escribir en $DIR. Creala con:  sudo mkdir -p $DIR && sudo chown $(id -un): $DIR"
if [ -n "$(ls -A "$DIR")" ] && [ "$(cat "$DIR/.migracion" 2>/dev/null)" != "$SELLO" ]; then
  falla "$DIR no está vacía. Elegí otra carpeta:  bash $0 /otra/carpeta"
fi
echo "$SELLO" > "$DIR/.migracion"
tar -xzf "$PAQ/codigo.tar.gz" -C "$DIR"
if [ -f "$DIR/.env" ]; then
  echo "    Ya hay un .env: lo dejo como está."
else
  install -m 600 "$PAQ/config.env" "$DIR/.env"
fi
# En este servidor los puertos 80/443 son del servidor web que ya existe: Caddy queda apagado
# aunque alguien corra "docker compose up -d" a secas.
cat > "$DIR/docker-compose.override.yml" <<'EOF'
# Agregado en la migración. Los puertos 80/443 de este servidor son del servidor web que ya
# existe, así que Caddy no arranca nunca con "docker compose up -d".
# Solo en un servidor sin ningún otro sitio:  docker compose --profile caddy up -d
services:
  caddy:
    profiles: ["caddy"]
EOF

PUERTO=$(grep -E '^APP_PORT=' "$DIR/.env" | tail -1 | cut -d= -f2- || true)
if [ -n "$PUERTO" ]; then
  echo "    Puerto local (ya elegido): $PUERTO"
else
  if [ -n "${APP_PORT:-}" ]; then
    puerto_libre "$APP_PORT" || falla "El puerto $APP_PORT está ocupado. Probá con otro:  APP_PORT=3005 bash $0 $DIR"
    PUERTO=$APP_PORT
  else
    for p in $(seq 3000 3099); do if puerto_libre "$p"; then PUERTO=$p; break; fi; done
    [ -n "$PUERTO" ] || falla "No encontré un puerto libre entre 3000 y 3099. Indicalo:  APP_PORT=NNNN bash $0 $DIR"
  fi
  [ -z "$(tail -c1 "$DIR/.env")" ] || echo >> "$DIR/.env"
  echo "APP_PORT=$PUERTO" >> "$DIR/.env"
  echo "    Puerto local: $PUERTO (solo escucha en 127.0.0.1)"
fi

paso "4/9 Imagen de la app"
ID_PAQ=$(cat "$PAQ/imagen-id.txt")
if [ "$(docker image inspect -f '{{.Id}}' "$IMAGEN" 2>/dev/null)" = "$ID_PAQ" ]; then
  echo "    Ya estaba cargada."
elif [ "$(uname -m)" = x86_64 ]; then
  gunzip -c "$PAQ/imagen-app.tar.gz" | docker load
else
  echo "    Este servidor es $(uname -m) y la imagen es x86_64: la construyo desde el código (tarda varios minutos)."
  dc build app
fi

paso "5/9 Levantando la base de datos"
dc up -d db
for _ in $(seq 1 90); do dc exec -T db pg_isready -q -h 127.0.0.1 2>/dev/null && break; sleep 2; done
dc exec -T db pg_isready -q -h 127.0.0.1 || falla "La base no arrancó. Mirá:  cd $DIR && docker compose logs db"

YA_ARRANCO=0
[ -n "$(dc ps -a -q app 2>/dev/null)" ] && YA_ARRANCO=1

paso "6/9 Restaurando la base"
if [ "$YA_ARRANCO" = 1 ]; then
  # La app solo se crea después de verificar los datos, así que esto es un reintento de algo ya hecho.
  echo "    La app ya fue arrancada en una corrida anterior, con los datos ya verificados: no toco la base."
else
TABLAS=$(echo "SELECT count(*) FROM information_schema.tables WHERE table_schema NOT IN ('pg_catalog','information_schema');" | sql)
if [ "$TABLAS" = 0 ]; then
  dc exec -T db sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --no-acl --single-transaction --exit-on-error' \
    < "$PAQ/datos/base.dump" || falla "Falló la restauración (no quedó nada a medias). Revisá el error de arriba."
  echo "    Restaurada."
else
  echo "    La base ya tenía tablas: compruebo si son las del paquete (reintento)."
fi
huella_base > "$TMP/base.txt"
if ! cmp -s "$TMP/base.txt" "$PAQ/datos/conteos.txt"; then
  diff "$PAQ/datos/conteos.txt" "$TMP/base.txt" | head -40 >&2 || true
  falla "La base no coincide con el paquete (arriba, < paquete y > servidor). La app NO se arrancó."
fi
echo "    OK: $(grep -c '^tabla ' "$TMP/base.txt") tablas, $(awk '$1=="tabla"{s+=$3} END{print s+0}' "$TMP/base.txt") filas, idénticas al servidor viejo."
fi

paso "7/9 Restaurando los archivos subidos"
if [ "$YA_ARRANCO" = 1 ]; then
  echo "    Ya restaurados en la corrida anterior."
else
lista_archivos > "$TMP/archivos.txt"
if [ ! -s "$TMP/archivos.txt" ]; then
  dc run --rm --no-deps -T app sh -c 'tar -xzf - -C /app' < "$PAQ/datos/archivos.tar.gz"
  lista_archivos > "$TMP/archivos.txt"
fi
cmp -s "$TMP/archivos.txt" "$PAQ/datos/archivos.txt" \
  || falla "Los archivos subidos no coinciden con el paquete. La app NO se arrancó."
echo "    OK: $(grep -c . "$TMP/archivos.txt" || true) archivos, idénticos al servidor viejo."
fi

paso "8/9 Arrancando la app"
dc up -d app
OK=0
for _ in $(seq 1 60); do
  if dc exec -T app wget -qO- http://127.0.0.1:3000/asistente-sistemas/api/health 2>/dev/null | grep -q '"ok":true'; then OK=1; break; fi
  sleep 2
done
if [ "$OK" != 1 ]; then
  dc logs --tail 40 app >&2
  falla "La app no responde. Los datos están a salvo en la base; revisá los logs de arriba."
fi
if command -v curl >/dev/null 2>&1; then
  curl -fsS "http://127.0.0.1:$PUERTO/asistente-sistemas/api/health" >/dev/null \
    || falla "La app anda pero no responde en 127.0.0.1:$PUERTO desde el servidor."
fi
echo "    OK: responde en http://127.0.0.1:$PUERTO/asistente-sistemas"

paso "9/9 Configuración para el servidor web"
cat > "$DIR/nginx-asistente-sistemas.conf" <<EOF
# Pegá este bloque DENTRO del "server { ... }" con HTTPS (listen 443) del dominio donde va a vivir
# la app, al lado de los otros "location". La app queda en https://ESE-DOMINIO/asistente-sistemas
location /asistente-sistemas {
    proxy_pass http://127.0.0.1:$PUERTO;
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
    client_max_body_size 100M;
}
EOF
cat > "$DIR/caddy-asistente-sistemas.txt" <<EOF
# Si el servidor web es Caddy: agregá esto dentro del bloque del dominio.
handle /asistente-sistemas* {
	request_body {
		max_size 100MB
	}
	reverse_proxy 127.0.0.1:$PUERTO
}
EOF
echo "    $DIR/nginx-asistente-sistemas.conf"
echo "    $DIR/caddy-asistente-sistemas.txt"

echo
echo "Listo. La app ya corre con todos los datos en este servidor (puerto local $PUERTO)."
echo "Falta publicarla en el dominio: LEEME.md, paso 4."
