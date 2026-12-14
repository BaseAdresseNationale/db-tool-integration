#!/bin/sh
set -eu

#----------------------------------------------------------------------------
# Vérification des variables (fournies par le CronJob, identiques sur chaque env)
#----------------------------------------------------------------------------
missing=""
for v in POSTGRES_URL POSTGRES_PORT POSTGRES_DB POSTGRES_ROOT_USER POSTGRES_ROOT_PASSWORD \
         S3_CONFIG_ACCESS_KEY_ID S3_CONFIG_SECRET_ACCESS_KEY S3_CONFIG_BUCKET \
         S3_ENDPOINT_URL S3_REGION; do
  eval "val=\${$v:-}"
  [ -z "$val" ] && missing="$missing $v"
done
if [ -n "$missing" ]; then
  echo "Erreur : variables manquantes :$missing" >&2
  exit 1
fi

#----------------------------------------------------------------------------
# Gestion des paramètres
#----------------------------------------------------------------------------

export PGHOST="$POSTGRES_URL"
export PGPORT="$POSTGRES_PORT"
export PGUSER="$POSTGRES_ROOT_USER"
export PGPASSWORD="$POSTGRES_ROOT_PASSWORD"
export POSTGRES_DB="$POSTGRES_DB"

BACKUP_DIR="${BACKUP_DIR:-/backups}"
S3_BACKUP_PREFIX="${S3_BACKUP_PREFIX:-backup-postgresIGN}"
BACKUP_NAME="${POSTGRES_DB}-postgres-$(date -u +%Y%m%dT%H%M%SZ).dump"
BACKUP_PATH="$BACKUP_DIR/$BACKUP_NAME"
S3_DEST="mys3:$S3_CONFIG_BUCKET/$S3_BACKUP_PREFIX/$BACKUP_NAME"

export RCLONE_CONFIG_MYS3_TYPE=s3
export RCLONE_CONFIG_MYS3_PROVIDER=Other
export RCLONE_CONFIG_MYS3_ENDPOINT="$S3_ENDPOINT_URL"
export RCLONE_CONFIG_MYS3_REGION="$S3_REGION"
export RCLONE_CONFIG_MYS3_FORCE_PATH_STYLE=true
export RCLONE_CONFIG_MYS3_NO_CHECK_BUCKET=true
export RCLONE_CONFIG_MYS3_ENV_AUTH=true
export AWS_ACCESS_KEY_ID="$S3_CONFIG_ACCESS_KEY_ID"
export AWS_SECRET_ACCESS_KEY="$S3_CONFIG_SECRET_ACCESS_KEY"

#----------------------------------------------------------------------------
# Log début traitement
#----------------------------------------------------------------------------
TIME_START=$(date +%s)
echo "$(date -Iseconds) - Début du dump de la base $POSTGRES_DB ($PGHOST:$PGPORT)"

#----------------------------------------------------------------------------
# Dump avec maintient de la connexion ouverte
#----------------------------------------------------------------------------
PG_CONN="dbname=$POSTGRES_DB keepalives=1 keepalives_idle=30 keepalives_interval=10 keepalives_count=6"

attempt=1
until pg_dump --dbname="$PG_CONN" --format=custom --compress=zstd:3 \
              --no-owner --no-acl --file="$BACKUP_PATH" --verbose; do
  if [ "$attempt" -ge 3 ]; then
    echo "Erreur : pg_dump a échoué 3 fois" >&2
    exit 1
  fi
  echo "$(date -Iseconds) - pg_dump interrompu (essai $attempt), nouvel essai dans 60 s" >&2
  rm -f "$BACKUP_PATH"
  attempt=$((attempt + 1))
  sleep 60
done

# Vérifie que le fichier est un dump lisible avant de l'envoyer
pg_restore --list "$BACKUP_PATH" > /dev/null
echo "$(date -Iseconds) - Dump OK : $BACKUP_PATH ($(du -h "$BACKUP_PATH" | cut -f1))"

#----------------------------------------------------------------------------
# Copie sur le S3
#----------------------------------------------------------------------------

echo "Téléversement du backup sur le S3"
echo "Copie de $BACKUP_PATH vers $S3_DEST"

rclone copyto "$BACKUP_PATH" "$S3_DEST" \
  --s3-chunk-size 64M --s3-upload-concurrency 8 \
  -vv --stats-one-line

rm -f "$BACKUP_PATH"

echo "Transfert terminé"

TIME_END=$(date +%s)
echo "$(date -Iseconds) - Sauvegarde terminée en $((TIME_END - TIME_START)) secondes"
