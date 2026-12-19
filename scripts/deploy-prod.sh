#!/usr/bin/env bash
# Deploy/refresh production (prod.cita.org.nz). Runs ON the production EC2 as
# root, through SSM (CI/CD or an administrator), from the repo checkout.
# Usage: scripts/deploy-prod.sh
#
# Settings come from Parameter Store under PARAM_PATH (default /citanz/prod/website/citanz-prod);
# the instance role (infra/prod-ec2-role.yml) can read only that path.
#   required: SS_DATABASE_PASSWORD, OAUTH_ENCRYPTION_KEY, Stripe
#   optional: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_ACCESS_KEY_ID_FE,
#             AWS_SECRET_ACCESS_KEY_FE, AWS_BUCKET_NAME, AWS_REGION (CV uploads)
#   S3_WEBSITE_BACKUP_BUCKET: backup bucket supplied by the EC2 host environment
#   BACKUP_BUCKET in Parameter Store is a fallback for older hosts.
# A nonprod trial of infra/prod.yml can run this with
#   PARAM_PATH=/citanz/trial SITE_DOMAIN=... APEX_DOMAIN=... MAIL_FROM=... scripts/deploy-prod.sh
set -euo pipefail
cd "$(dirname "$0")/.."
# SSM Run Command and other non-login shells do not load /etc/profile.d.
# Read the root-owned, non-secret host configuration without overriding values
# explicitly provided by the caller.
host_setting() {
  local name=$1
  [[ -r /etc/citanz/website.env ]] || return 0
  ( set +u; source /etc/citanz/website.env; printf '%s' "${!name:-}" )
}
PARAM_PATH=${PARAM_PATH:-$(host_setting PARAM_PATH)}
PARAM_PATH=${PARAM_PATH:-/citanz/prod/website/citanz-prod}
S3_WEBSITE_STORAGE_BUCKET=${S3_WEBSITE_STORAGE_BUCKET:-$(host_setting S3_WEBSITE_STORAGE_BUCKET)}
S3_WEBSITE_BACKUP_BUCKET=${S3_WEBSITE_BACKUP_BUCKET:-$(host_setting S3_WEBSITE_BACKUP_BUCKET)}
DOMAIN=${SITE_DOMAIN:-prod.cita.org.nz}
APEX=${APEX_DOMAIN:-}
MAIL_FROM=${MAIL_FROM:-noreply@cita.org.nz}
REGION=ap-southeast-2
C="docker compose -f docker-compose.yml -f docker-compose.prod.yml"
ORIGIN_CERT_MODE=${ORIGIN_CERT_MODE:-automatic}
[[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { echo 'Invalid SITE_DOMAIN' >&2; exit 1; }
[[ -z "$APEX" || "$APEX" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { echo 'Invalid APEX_DOMAIN' >&2; exit 1; }
[[ -z "$APEX" || "$APEX" != "$DOMAIN" ]] || { echo 'APEX_DOMAIN must differ from SITE_DOMAIN' >&2; exit 1; }
[[ "$PARAM_PATH" =~ ^(/[a-zA-Z0-9_.-]+)+$ ]] || { echo 'Invalid PARAM_PATH' >&2; exit 1; }

param(){ aws ssm get-parameter --region $REGION --with-decryption --name "$PARAM_PATH/$1" --query Parameter.Value --output text; }
# Optional parameter: empty if it does not exist; any other error stops the deploy.
param_opt(){
  local out
  if out=$(param "$1" 2>&1); then printf '%s' "$out"
  elif [[ $out == *ParameterNotFound* ]]; then :
  else echo "$out" >&2; return 1; fi
}
# Values go into .env inside double quotes; refuse characters that would break that.
check_value(){
  case $2 in *\"*|*\\*|*\$*|*\`*|*$'\n'*) echo "refusing to deploy: $PARAM_PATH/$1 contains a quote, backslash, \$, backtick or newline" >&2; exit 1 ;; esac
}

echo "== .env from Parameter Store ($PARAM_PATH)"
umask 077
DBPW=$(param SS_DATABASE_PASSWORD); check_value SS_DATABASE_PASSWORD "$DBPW"
OAUTH=$(param OAUTH_ENCRYPTION_KEY); check_value OAUTH_ENCRYPTION_KEY "$OAUTH"
# Stripe: JSON {"public":"pk_...","apiKey":"sk_..."}, read by the site as env "Stripe".
STRIPE=$(param Stripe)
case $STRIPE in *\'*) echo "refusing to deploy: $PARAM_PATH/Stripe contains a single quote" >&2; exit 1 ;; esac
if [[ "$PARAM_PATH" = /citanz/prod || "$PARAM_PATH" = /citanz/prod/website/citanz-prod ]]; then
  case $STRIPE in
    *sk_live_*) ;;
    *) echo "refusing to deploy: $PARAM_PATH/Stripe is not a live key" >&2; exit 1 ;;
  esac
fi
BACKUP_BUCKET=${S3_WEBSITE_BACKUP_BUCKET:-$(param BACKUP_BUCKET)}
check_value BACKUP_BUCKET "$BACKUP_BUCKET"

cat > .env <<ENV
SS_DATABASE_CLASS="MySQLDatabase"
SS_DATABASE_SERVER="database"
SS_DATABASE_USERNAME="root"
SS_DATABASE_PASSWORD="$DBPW"
SS_DATABASE_NAME="citanz"
SS_ERROR_LOG="silverstripe.log"
SS_ENVIRONMENT_TYPE="live"
SS_BASE_URL="https://$DOMAIN/"
SS_TRUSTED_PROXY_IPS="*"
OAUTH_ENCRYPTION_KEY="$OAUTH"
Stripe='$STRIPE'
# Mail through the SES API with the instance role (app/_config/email.yml).
SS_SES_REGION="$REGION"
# The server role may only send from @cita.org.nz. Most mail already comes
# from noreply@cita.org.nz; activation and password-recovery mail would use
# the old default sender (admin_email) and be rejected. This sets the sender
# of every mail; recipients are not changed.
SS_SEND_ALL_EMAILS_FROM="$MAIL_FROM"
ENV
# Expose the new storage bucket independently of AWS_BUCKET_NAME, which is
# still used to read legacy member documents with separate credentials.
if [ -n "$S3_WEBSITE_STORAGE_BUCKET" ]; then
  check_value S3_WEBSITE_STORAGE_BUCKET "$S3_WEBSITE_STORAGE_BUCKET"
  printf 'S3_WEBSITE_STORAGE_BUCKET="%s"\n' "$S3_WEBSITE_STORAGE_BUCKET" >> .env
fi
# CV uploads (Leo's existing bucket and keys, unchanged for the 1:1 move).
# The SES client ignores these and uses the instance role (SesClientFactory).
for k in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ACCESS_KEY_ID_FE AWS_SECRET_ACCESS_KEY_FE AWS_BUCKET_NAME AWS_REGION; do
  v=$(param_opt $k)
  if [ -n "$v" ]; then check_value $k "$v"; echo "$k=\"$v\"" >> .env; else echo "note: $PARAM_PATH/$k not set"; fi
done
# root + www-data (gid 33 in the web container) only
chown 0:33 .env && chmod 640 .env
mkdir -p .local
if [ "$ORIGIN_CERT_MODE" = route53 ]; then
  : "${CERTBOT_EMAIL:?CERTBOT_EMAIL is required for Route 53 certificates}"
  certbot_names=(-d "$DOMAIN")
  [ "$DOMAIN" = prod.cita.org.nz ] || certbot_names+=(-d prod.cita.org.nz)
  docker run --rm --network host -v /etc/letsencrypt:/etc/letsencrypt \
    certbot/dns-route53:v3.2.0 certonly --dns-route53 --non-interactive --agree-tos \
    --email "$CERTBOT_EMAIL" --cert-name citanz-website --keep-until-expiring "${certbot_names[@]}"
  tls_directive='tls /etc/letsencrypt/live/citanz-website/fullchain.pem /etc/letsencrypt/live/citanz-website/privkey.pem'
elif [ "$ORIGIN_CERT_MODE" = automatic ]; then
  tls_directive=''
else
  echo 'Invalid ORIGIN_CERT_MODE' >&2; exit 1
fi
sed -e "s|__DOMAIN__|$DOMAIN|" -e "s|__TLS__|$tls_directive|" docker/Caddyfile.prod.template > .local/Caddyfile
if [ "$ORIGIN_CERT_MODE" = route53 ] && [ "$DOMAIN" != prod.cita.org.nz ]; then
  printf '\nprod.cita.org.nz {\n\t%s\n\treverse_proxy web:80\n}\n' "$tls_directive" >> .local/Caddyfile
fi
if [ -n "$APEX" ]; then
  printf '\n%s {\n\tredir https://%s{uri} permanent\n}\n' "$APEX" "$DOMAIN" >> .local/Caddyfile
fi
umask 022

echo "== metadata guard"
# Same as scripts/deploy-dev.sh: the instance allows 2 hops to the EC2
# metadata service so the web container can use the instance role; this rule
# blocks every other container. systemd re-adds it whenever Docker starts.
WEB_IP=172.30.0.10
RULE="DOCKER-USER -d 169.254.169.254/32 ! -s $WEB_IP/32 -j REJECT"
cat > /etc/systemd/system/citanz-imds-guard.service <<UNIT
[Unit]
Description=Let only the CITANZ web container reach the EC2 metadata service
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'iptables -C $RULE 2>/dev/null || iptables -I $RULE'

[Install]
WantedBy=docker.service
UNIT
systemctl daemon-reload
systemctl enable citanz-imds-guard.service >/dev/null
systemctl restart citanz-imds-guard.service

# 2 GB RAM is tight for webpack + MySQL; add 2 GB swap once
if ! swapon --show | grep -q /swapfile; then
  [ -f /swapfile ] || { fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null; }
  swapon /swapfile; grep -q /swapfile /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

echo "== build + start"
# The site's log file (SS_ERROR_LOG). The web server runs as www-data (33) and
# cannot create files in the checkout; without this file every logged warning
# or error turns into a fatal error (HTTP 500). root (sake, daily tasks) can
# still write to it.
touch silverstripe.log && chown 33:33 silverstripe.log && chmod 640 silverstripe.log
$C build web
$C up -d --wait database
if [ -n "${INIT_DB_ARCHIVE:-}" ]; then
  test -f "$INIT_DB_ARCHIVE"
  table_count=$($C exec -T database sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -N "$MYSQL_DATABASE" -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema=DATABASE()"')
  [ "$table_count" = 0 ] || { echo 'Refusing initial database import: database is not empty.' >&2; exit 1; }
  tar -xOzf "$INIT_DB_ARCHIVE" db.sql | $C exec -T database sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot --default-character-set=utf8mb4 "$MYSQL_DATABASE"'
fi
if [ -n "${INIT_ASSETS_ARCHIVE:-}" ]; then
  test -f "$INIT_ASSETS_ARCHIVE"
  tar -xzf "$INIT_ASSETS_ARCHIVE" -C public --no-same-owner --no-same-permissions
  chown -R 33:33 public/assets
fi
$C up -d web
$C exec -T web sh docker/composer-seed/seed.sh
$C exec -T web composer install --no-interaction --no-progress --no-dev 2>&1 | tail -2

echo "== OAuth (member login)"
# Signing keys for SS_ENVIRONMENT_TYPE=live; made once, stay on the box (git-ignored).
# Copy them from SiteHost at cutover so existing member sessions stay valid.
# (Single quotes on purpose in the next two commands: they expand inside the containers.)
# shellcheck disable=SC2016
$C exec -T web sh -c 'd=app/certs/live; mkdir -p $d; [ -f $d/private.key ] || { openssl genrsa -out $d/private.key 2048 2>/dev/null && openssl rsa -in $d/private.key -pubout -out $d/public.key 2>/dev/null; }; chown www-data $d/*.key; chmod 600 $d/*.key'
# shellcheck disable=SC2016
CLIENT_ID=$($C exec -T database sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -N "$MYSQL_DATABASE" -e "SELECT GUID FROM OAuth_Client WHERE Revoked=0 ORDER BY ID LIMIT 1"' 2>/dev/null || true)
printf 'VUE_APP_OAUTH_CLIENT_ID=%s\nVUE_APP_OAUTH_CLIENT_SECRET=\n' "$CLIENT_ID" > .env.local
[ -n "$CLIENT_ID" ] || echo "WARNING: no OAuth client in the DB yet; member login will not work until the data is loaded"

echo "== frontend"
$C run --rm --user 0:0 node
$C exec -T web composer vendor-expose 2>&1 | tail -1
$C exec -T web vendor/bin/sake dev/build flush=all >/dev/null
$C up -d --force-recreate caddy

if [ "$ORIGIN_CERT_MODE" = route53 ]; then
  cat > /usr/local/sbin/citanz-renew-certificate <<'RENEW'
#!/usr/bin/env bash
set -euo pipefail
docker run --rm --network host -v /etc/letsencrypt:/etc/letsencrypt \
  certbot/dns-route53:v3.2.0 renew --quiet
cd /srv/citanz
docker compose -f docker-compose.yml -f docker-compose.prod.yml exec -T caddy caddy reload --config /etc/caddy/Caddyfile
RENEW
  chmod 700 /usr/local/sbin/citanz-renew-certificate
  cat > /etc/systemd/system/citanz-certificate-renew.service <<'UNIT'
[Unit]
Description=Renew CITANZ website origin certificate
After=docker.service
Requires=docker.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/citanz-renew-certificate
UNIT
  cat > /etc/systemd/system/citanz-certificate-renew.timer <<'UNIT'
[Unit]
Description=Check CITANZ website origin certificate renewal daily
[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload
  systemctl enable --now citanz-certificate-renew.timer >/dev/null
fi

echo "== nightly backup (systemd timer)"
scripts/install-backup.sh "$BACKUP_BUCKET" "-f docker-compose.yml -f docker-compose.prod.yml"

# The daily tasks email members, so a deploy never turns them on. Turn them on
# once, when the site is ready; later deploys keep them as they are.
if ! systemctl is-enabled --quiet citanz-expiry-reminder.timer 2>/dev/null; then
  echo "note: daily tasks are off. To turn them on: scripts/install-cron.sh \"-f docker-compose.yml -f docker-compose.prod.yml\""
fi
echo "done -> https://$DOMAIN"
