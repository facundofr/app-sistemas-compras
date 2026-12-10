# Mudar app-compras (Pedidos Sistemas) al VPS nuevo

El paquete `paquete-app-compras-AAAA-MM-DD_HHMM.tar` trae todo lo necesario:

| Archivo | Qué es |
|---|---|
| `codigo.tar.gz` | El código, con su historial de git |
| `imagen-app.tar.gz` | La imagen Docker que corre hoy (no hace falta compilar nada) |
| `datos/base.dump` | La base de datos completa (`pg_dump`) |
| `datos/archivos.tar.gz` | Los archivos subidos (presupuestos, facturas, fotos) |
| `datos/conteos.txt`, `datos/archivos.txt` | La huella de los datos (filas y md5 por tabla, md5 por archivo), para comprobar que llegó todo |
| `config.env` | El `.env` actual: contraseñas incluidas |
| `instalar.sh` | Lo instala todo en el servidor nuevo |
| `info.txt` | Fecha, commit, cantidad de filas y última actividad registrada |

Los scripts están en el repo (`scripts/migracion/`). El paquete **no**: se genera en el servidor viejo, fuera del repo.

> **El paquete tiene contraseñas y datos de la empresa.** Copialo solo con `scp` o `sftp`. No lo subas a Drive, mail, GitHub ni nada parecido.

**Para no perder nada**, el orden es: apagar la app vieja → copiar → levantar la nueva. Así nada se carga en la vieja después de la copia. La app queda sin servicio unos 15 a 30 minutos.

---

## 0. Antes del día del traspaso: preparar el VPS nuevo

En el VPS nuevo:

```bash
docker compose version     # tiene que decir v2 o superior
df -h /                    # al menos 2 GB libres
```

Si no tiene Docker, instalalo con el script oficial. Es un servidor productivo: hacelo en un horario tranquilo.

```bash
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker "$USER"    # después cerrá la sesión SSH y volvé a entrar
```

La app no usa los puertos 80/443: escucha solo en `127.0.0.1` y el servidor web que ya tenés (el del frontend) le pasa las visitas.

## 1. En el VPS viejo: generar el paquete final

```bash
cd CARPETA-DE-LA-APP          # donde está el docker-compose.yml de la instalación actual
bash scripts/migracion/exportar.sh --congelar
```

- `--congelar` **apaga la app vieja** antes de copiar. La base y sus datos quedan intactos.
- Al final prueba el paquete: lo restaura en una base descartable y lo compara tabla por tabla con la base en uso. Si no coinciden, frena y no genera nada.
- Tarda alrededor de un minuto.
- Si cambiás de idea, la volvés a prender con: `docker compose start app` (en la carpeta de la app).

**Esperado:** termina en `Listo: ~/migracion-app-compras/paquetes/paquete-app-compras-....tar` (otra carpeta: `SALIDA=/ruta bash scripts/migracion/exportar.sh --congelar`).

> Sin `--congelar` hace una copia "en caliente" y la app sigue andando. Sirve para ensayar, pero lo que se cargue después no viaja.

## 2. Copiar el paquete al VPS nuevo

Si desde el VPS viejo podés entrar por SSH al nuevo:

```bash
cd ~/migracion-app-compras/paquetes
scp paquete-app-compras-XXXX.tar paquete-app-compras-XXXX.tar.sha256 USUARIO@IP-NUEVA:~/
```

Si no, pasalo por tu PC: con `scp USUARIO@IP-VIEJA:...` lo bajás y con `scp ... USUARIO@IP-NUEVA:~/` lo subís.

En el VPS nuevo, comprobá que llegó entero:

```bash
cd ~ && sha256sum -c paquete-app-compras-XXXX.tar.sha256
```

**Esperado:** `paquete-app-compras-XXXX.tar: OK`.

## 3. En el VPS nuevo: instalar

```bash
cd ~
tar -xf paquete-app-compras-XXXX.tar
cd paquete-app-compras-XXXX
bash instalar.sh
```

- Instala en `/opt/pedidos-sistemas`. Para otra carpeta: `bash instalar.sh /var/www/app-compras`.
- Si dice que no puede usar Docker o no puede crear la carpeta, corrélo con `sudo bash instalar.sh`.
- Usa el puerto local 3000, o el primero libre a partir de ahí. Para elegirlo vos: `APP_PORT=3005 bash instalar.sh`.

El script copia el código, carga la imagen, crea la base y restaura los datos. Antes de arrancar la app compara **cada tabla y cada archivo** con la huella del paquete. Si algo no coincide, frena y no arranca nada.

Se puede volver a correr si se corta a mitad de camino. Nunca pisa una instalación que ya tenga otros datos.

**Esperado:** los 9 pasos en orden, con `OK: N tablas, N filas, idénticas al servidor viejo`, y al final `Listo`.

## 4. Publicarla en el dominio

`instalar.sh` deja la configuración lista, con el puerto correcto, en la carpeta de instalación.

### Si el servidor web es Nginx

Pegá el contenido de `/opt/pedidos-sistemas/nginx-asistente-sistemas.conf` **dentro** del bloque `server { ... }` con `listen 443` del dominio del frontend, al lado de los otros `location`. Después:

```bash
sudo nginx -t && sudo systemctl reload nginx
```

La app queda en `https://DOMINIO-DEL-FRONTEND/asistente-sistemas`. No toca el resto del sitio: solo se lleva las rutas que empiezan con `/asistente-sistemas`.

**Si preferís un subdominio** (por ejemplo `compras.tudominio.com`):

1. Creá el registro DNS A apuntando a la IP nueva.
2. Creá un sitio nuevo en Nginx con `server_name compras.tudominio.com;`, el mismo `location` y además `location = / { return 302 /asistente-sistemas; }`.
3. Corré `sudo certbot --nginx -d compras.tudominio.com`.

### Si el servidor web es Caddy

Usá `/opt/pedidos-sistemas/caddy-asistente-sistemas.txt` dentro del bloque del dominio, y después `sudo systemctl reload caddy`.

### Si el servidor web corre dentro de Docker

`127.0.0.1` dentro de un contenedor no es el servidor: en `proxy_pass` / `reverse_proxy` usá `host.docker.internal:PUERTO` (agregando `extra_hosts: ["host.docker.internal:host-gateway"]` a ese contenedor), o conectalo a la red `pedidos-sistemas_default` y apuntá a `app:3000`.

## 5. Verificar

```bash
curl -s -o /dev/null -w "%{http_code}\n" https://DOMINIO/asistente-sistemas/login   # 200
curl -s -o /dev/null -w "%{http_code}\n" https://DOMINIO/                           # el frontend, igual que antes
```

Después, en el navegador:

1. Entrá con un usuario de siempre. Las contraseñas son las mismas, pero la sesión hay que iniciarla de nuevo porque cambia la dirección.
2. Revisá que estén los pedidos, el inventario y las listas de opciones.
3. Cargá un pedido de prueba con un adjunto y cancelalo.

## 6. Después del traspaso

**Avisale al equipo** la dirección nueva. Si la vieja tiene que seguir funcionando, hacé que su servidor web redirija (`return 301 https://DOMINIO-NUEVO$request_uri;`).

**Backup automático** en el VPS nuevo, todas las noches a las 3, conservando 14 días:

```bash
mkdir -p /opt/pedidos-sistemas/backups
(crontab -l 2>/dev/null; echo "0 3 * * * cd /opt/pedidos-sistemas && bash scripts/backup.sh >> backups/backup.log 2>&1") | crontab -
cd /opt/pedidos-sistemas && bash scripts/backup.sh     # uno a mano para probar
```

**Borrá el `.tar` y la carpeta descomprimida** del home del VPS nuevo: los datos ya viven en Docker.

**Dejá la app vieja apagada pero con sus datos** al menos dos semanas, como respaldo. No borres sus volúmenes hasta estar seguro de que la nueva anda bien: es irreversible.

## Volver atrás

Si algo sale mal en el nuevo, en el VPS viejo:

```bash
cd CARPETA-DE-LA-APP && docker compose start app
```

Vuelve exactamente como estaba al congelarla. Ojo: lo que se haya cargado en la nueva mientras tanto no está en la vieja.

## Problemas frecuentes

| Síntoma | Qué hacer |
|---|---|
| 502 Bad Gateway | La app no está corriendo: `cd /opt/pedidos-sistemas && docker compose ps`, y para levantarla `docker compose up -d db app` |
| Error 413 al subir archivos | Falta `client_max_body_size 100M;` en el `location` de Nginx |
| Entra y vuelve al login | Se está entrando por `http://`: usá `https://` |
| Al guardar falla, y en `docker compose logs app` dice `Invalid Server Actions request` | Falta `proxy_set_header Host $host;` en Nginx |
| Alguien olvidó la contraseña | `cd /opt/pedidos-sistemas && docker compose exec app node scripts/usuario.mjs EMAIL CLAVE-NUEVA` |

## Reglas para el servidor nuevo

- **Nunca** `docker compose down -v` ni `docker volume rm`: borran la base y los archivos.
- No cambies `POSTGRES_PASSWORD` en el `.env`: la base dejaría de aceptar a la app.
- Para los avisos por email, agregá `APP_URL=https://DOMINIO/asistente-sistemas` al `.env` (los links de los mails la usan) y corré `docker compose up -d app`.
- El `DOMAIN` del `.env` solo lo usa Caddy, que en este servidor queda apagado: no hace falta tocarlo.
