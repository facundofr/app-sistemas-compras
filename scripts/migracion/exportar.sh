#!/usr/bin/env bash
# Arma el paquete para mudar app-compras (Pedidos Sistemas) a otro servidor.
# Se corre en el servidor VIEJO, desde la carpeta de la app:
#
#   bash scripts/migracion/exportar.sh              copia en caliente: la app sigue andando
#   bash scripts/migracion/exportar.sh --congelar   el día del traspaso: apaga la app antes de
#                                                   copiar, así nada cargado después queda afuera
#
# Deja un único archivo:  ~/migracion-app-compras/paquetes/paquete-app-compras-AAAA-MM-DD_HHMM.tar
# (otra carpeta: SALIDA=/ruta bash scripts/migracion/exportar.sh), con el código, la imagen Docker,
# la base completa, los archivos subidos y el .env. Queda FUERA del repo: tiene contraseñas y datos.
# No borra ni modifica datos. Con --congelar solo detiene el contenedor de la app (la base sigue prendida).
set -euo pipefail

KIT=$(cd "$(dirname "$0")" && pwd)
APP_DIR=$(cd "$KIT/../.." && pwd)
SALIDA=${SALIDA:-$HOME/migracion-app-compras/paquetes}
PROY=pedidos-sistemas
IMAGEN=pedidos-sistemas:latest

CONGELAR=0
case "${1:-}" in
  "") ;;
  --congelar) CONGELAR=1 ;;
  *) echo "Uso: bash $0 [--congelar]" >&2; exit 1 ;;
esac

STAMP=$(date +%F_%H%M)
NOMBRE=paquete-app-compras-$STAMP
OUT=$SALIDA/$NOMBRE
VERIF=verif-pedidos-$$

paso()  { echo; echo "==> $*"; }
aviso() { echo "    AVISO: $*"; }
falla() { echo; echo "ERROR: $*" >&2; exit 1; }
# -p fijo: nunca depender de la carpeta desde la que se corre.
dc()  { (cd "$APP_DIR" && docker compose -p "$PROY" "$@"); }
sql() { dc exec -T db sh -c 'psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"'; }

limpiar() { docker rm -f "$VERIF" >/dev/null 2>&1 || true; }
trap limpiar EXIT

umask 077
[ -e "$OUT" ] && falla "Ya existe $OUT. Esperá un minuto y volvé a correrlo."
mkdir -p "$OUT/datos"

paso "1/7 Revisando el servidor actual"
[ -f "$APP_DIR/.env" ] || falla "No encuentro $APP_DIR/.env"
[ -n "$(dc ps -q --status running db)" ] || falla "La base está apagada. Prendela con:  cd $APP_DIR && docker compose start db"
DB_IMG=$(docker inspect -f '{{.Image}}' "$PROY-db-1")
APP_IMG=$(docker inspect -f '{{.Image}}' "$PROY-app-1")
TAG_IMG=$(docker image inspect -f '{{.Id}}' "$IMAGEN")
[ "$APP_IMG" = "$TAG_IMG" ] || falla "El contenedor de la app corre una imagen distinta de $IMAGEN. Revisalo antes de migrar."
echo "    Base: $(dc exec -T db postgres --version)"
mkdir -p "$SALIDA"
echo "    Espacio libre: $(df -h "$SALIDA" | awk 'NR==2{print $4}')"

if [ "$CONGELAR" = 1 ]; then
  paso "2/7 Congelando: apago la app para que nadie cargue nada más acá"
  dc stop app
  echo "    La app queda APAGADA en este servidor (la base y sus datos siguen intactos)."
  echo "    Para volver a prenderla:  cd $APP_DIR && docker compose start app"
else
  paso "2/7 Copia en caliente (la app sigue andando)"
  echo "    Lo que se cargue después de este momento NO va en el paquete."
  echo "    Para el traspaso definitivo usá:  bash $0 --congelar"
fi

paso "3/7 Código (rama $(git -C "$APP_DIR" branch --show-current), commit $(git -C "$APP_DIR" rev-parse --short HEAD))"
[ -z "$(git -C "$APP_DIR" status --porcelain)" ] || aviso "hay cambios sin commitear: van en el paquete tal cual están en disco."
tar -czf "$OUT/codigo.tar.gz" -C "$APP_DIR" \
  --exclude=./node_modules --exclude=./.next --exclude=./.env --exclude=./.env.local \
  --exclude=./uploads --exclude=./backups --exclude=./docker-compose.override.yml .
install -m 600 "$APP_DIR/.env" "$OUT/config.env"
echo "    codigo.tar.gz $(du -h "$OUT/codigo.tar.gz" | cut -f1), config.env (el .env actual, con las contraseñas)"

paso "4/7 Imagen Docker de la app (la misma que corre hoy, no hace falta compilar)"
docker save "$IMAGEN" | gzip -1 > "$OUT/imagen-app.tar.gz"
echo "$TAG_IMG" > "$OUT/imagen-id.txt"
echo "    imagen-app.tar.gz $(du -h "$OUT/imagen-app.tar.gz" | cut -f1)"

paso "5/7 Base de datos y archivos subidos"
dc exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --format=custom' > "$OUT/datos/base.dump"
sql < "$KIT/verificar.sql" | LC_ALL=C sort > "$OUT/vivo.tmp"
ULTIMA=$(sql <<'SQL'
SET TimeZone = 'America/Argentina/Buenos_Aires';
SELECT coalesce(to_char(greatest(
  (SELECT max(updated_at) FROM pedidos), (SELECT max(created_at) FROM historial),
  (SELECT max(ultimo_ingreso) FROM usuarios), (SELECT max(updated_at) FROM equipos)
), 'YYYY-MM-DD HH24:MI'), 'nunca');
SQL
)
docker run --rm -v "${PROY}_uploads:/app/uploads:ro" "$IMAGEN" sh -c 'tar -czf - -C /app uploads' > "$OUT/datos/archivos.tar.gz"
echo "    base.dump $(du -h "$OUT/datos/base.dump" | cut -f1), archivos.tar.gz $(du -h "$OUT/datos/archivos.tar.gz" | cut -f1)"
echo "    Última actividad registrada en la app: $ULTIMA"

paso "6/7 Prueba: restauro el paquete en una base descartable y comparo"
docker run -d --rm --name "$VERIF" --network none \
  -e POSTGRES_USER=pedidos -e POSTGRES_PASSWORD=verificacion -e POSTGRES_DB=pedidos "$DB_IMG" >/dev/null
# Por TCP: durante la inicialización Postgres solo escucha por socket, así no se confunde con "listo".
for _ in $(seq 1 60); do docker exec "$VERIF" pg_isready -q -h 127.0.0.1 && break; sleep 1; done
docker exec "$VERIF" pg_isready -q -h 127.0.0.1 || falla "La base de prueba no arrancó."
docker exec -i "$VERIF" pg_restore -U pedidos -d pedidos --no-owner --no-acl --single-transaction --exit-on-error < "$OUT/datos/base.dump" \
  || falla "El backup de la base no se pudo restaurar en la prueba. No uses este paquete."
docker exec -i "$VERIF" psql -X -q -At -v ON_ERROR_STOP=1 -U pedidos -d pedidos < "$KIT/verificar.sql" | LC_ALL=C sort > "$OUT/datos/conteos.txt"
docker run --rm -i "$IMAGEN" sh -c 'mkdir -p /tmp/v && tar -xzf - -C /tmp/v && cd /tmp/v/uploads && find . -type f -exec md5sum {} +' \
  < "$OUT/datos/archivos.tar.gz" | LC_ALL=C sort > "$OUT/datos/archivos.txt"
limpiar

TABLAS=$(grep -c '^tabla ' "$OUT/datos/conteos.txt")
FILAS=$(awk '$1=="tabla"{s+=$3} END{print s+0}' "$OUT/datos/conteos.txt")
if cmp -s "$OUT/vivo.tmp" "$OUT/datos/conteos.txt"; then
  echo "    OK: el paquete tiene exactamente lo mismo que la base en uso ($TABLAS tablas, $FILAS filas)."
elif [ "$CONGELAR" = 1 ]; then
  diff "$OUT/vivo.tmp" "$OUT/datos/conteos.txt" >&2 || true
  falla "Con la app apagada, la copia debería ser idéntica a la base y no lo es. No uses este paquete."
else
  aviso "la base cambió mientras se copiaba (la app sigue andando). Tablas distintas:"
  { diff "$OUT/vivo.tmp" "$OUT/datos/conteos.txt" || true; } | awk '/^[<>] tabla/{print "      " $3}' | sort -u
fi
rm -f "$OUT/vivo.tmp"
echo "    Archivos subidos en el paquete: $(grep -c . "$OUT/datos/archivos.txt" || true)"

paso "7/7 Empaquetando"
cp "$KIT/instalar.sh" "$KIT/verificar.sql" "$KIT/LEEME.md" "$OUT/"
cat > "$OUT/info.txt" <<EOF
Paquete de migración de app-compras (Pedidos Sistemas)
Creado:              $(date '+%F %T %z') en $(hostname)
Modo:                $([ "$CONGELAR" = 1 ] && echo "CONGELADO (app apagada antes de copiar)" || echo "en caliente (la app seguía andando)")
Código:              rama $(git -C "$APP_DIR" branch --show-current), commit $(git -C "$APP_DIR" rev-parse HEAD)
Imagen de la app:    $TAG_IMG
Base:                $(dc exec -T db postgres --version)
Tablas / filas:      $TABLAS / $FILAS
Archivos subidos:    $(grep -c . "$OUT/datos/archivos.txt" || true)
Última actividad:    $ULTIMA
EOF
(cd "$OUT" && find . -type f ! -name SHA256SUMS -print0 | LC_ALL=C sort -z | xargs -0 sha256sum > SHA256SUMS)
tar -cf "$SALIDA/$NOMBRE.tar" -C "$SALIDA" "$NOMBRE"
rm -rf "$OUT"
(cd "$SALIDA" && sha256sum "$NOMBRE.tar" > "$NOMBRE.tar.sha256")

echo
echo "Listo: $SALIDA/$NOMBRE.tar ($(du -h "$SALIDA/$NOMBRE.tar" | cut -f1))"
echo "Tiene contraseñas y datos de la empresa: copialo solo por scp/sftp y no lo subas a ningún lado."
echo "Siguiente paso: LEEME.md, paso 2 (copiarlo al servidor nuevo)."
