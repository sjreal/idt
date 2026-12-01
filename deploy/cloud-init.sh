#!/usr/bin/env bash
# First-boot bootstrap for the single-EC2 demo.
# Rendered by scripts/provision_aws.sh: __AWS_REGION__, __APP_HOSTNAME__, __REPO_URL__.
set -euo pipefail

exec > >(tee -a /var/log/idt-bootstrap.log | logger -t idt-bootstrap) 2>&1

REGION="__AWS_REGION__"
APP_HOSTNAME="__APP_HOSTNAME__"
REPO_URL="__REPO_URL__"

dnf update -y
dnf install -y docker git jq unzip amazon-ssm-agent || true
dnf install -y awscli-2 || true
if ! command -v aws >/dev/null 2>&1; then
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o /tmp/awscliv2.zip
  unzip -q /tmp/awscliv2.zip -d /tmp
  /tmp/aws/install
fi
systemctl enable --now amazon-ssm-agent || true

# The data volume is attached immediately after RunInstances. Wait for the
# Nitro device name, then keep Docker's data-root (images, named volumes,
# evaluation results, traces) on that EBS volume so restarts and instance
# replacement keep the runs.
DATA_DEVICE=""
for _ in $(seq 1 450); do
  for candidate in /dev/nvme1n1 /dev/xvdf /dev/sdf; do
    if [ -b "$candidate" ]; then
      DATA_DEVICE="$candidate"
      break 2
    fi
  done
  sleep 2
done
if [ -z "$DATA_DEVICE" ]; then
  echo "ERROR: data EBS volume did not appear" >&2
  exit 1
fi

if ! blkid "$DATA_DEVICE" >/dev/null 2>&1; then
  mkfs.ext4 -F "$DATA_DEVICE"
fi
mkdir -p /srv/idt
if ! mountpoint -q /srv/idt; then
  mount "$DATA_DEVICE" /srv/idt
fi
if ! grep -q " /srv/idt " /etc/fstab; then
  echo "UUID=$(blkid -s UUID -o value "$DATA_DEVICE") /srv/idt ext4 defaults,nofail 0 2" >> /etc/fstab
fi

mkdir -p /srv/idt/docker
systemctl stop docker || true
mkdir -p /etc/systemd/system/docker.service.d
cat >/etc/systemd/system/docker.service.d/10-idt-data.conf <<'EOF'
[Unit]
RequiresMountsFor=/srv/idt
After=local-fs.target
EOF
systemctl daemon-reload

cat >/etc/docker/daemon.json <<'JSON'
{
  "data-root": "/srv/idt/docker",
  "log-driver": "json-file",
  "log-opts": {"max-size": "10m", "max-file": "3"}
}
JSON

# Docker Compose v2 plugin. Amazon Linux 2023 does not ship it by default.
mkdir -p /usr/libexec/docker/cli-plugins
curl -fsSL "https://github.com/docker/compose/releases/download/v2.29.7/docker-compose-linux-x86_64" \
  -o /usr/libexec/docker/cli-plugins/docker-compose
chmod +x /usr/libexec/docker/cli-plugins/docker-compose

systemctl enable --now docker
systemctl restart docker
usermod -aG docker ec2-user || true

if [ -d /opt/idt/.git ]; then
  cd /opt/idt
  git fetch --depth=1 origin main
  git reset --hard origin/main
else
  git clone --depth=1 "$REPO_URL" /opt/idt
fi

get_param() {
  aws ssm get-parameter \
    --region "$REGION" \
    --name "$1" \
    --with-decryption \
    --query Parameter.Value \
    --output text
}

OPENCODE_GO_API_KEY="$(get_param /idt/OPENCODE_GO_API_KEY)"
CLOUDFLARE_ACCOUNT_ID="$(get_param /idt/CLOUDFLARE_ACCOUNT_ID)"
CLOUDFLARE_API_TOKEN="$(get_param /idt/CLOUDFLARE_API_TOKEN)"
BASIC_AUTH_USER="$(get_param /idt/BASIC_AUTH_USER)"
BASIC_AUTH_HASH="$(get_param /idt/BASIC_AUTH_HASH)"
GRAFANA_ADMIN_PASSWORD="$(get_param /idt/GRAFANA_ADMIN_PASSWORD)"

cat > /opt/idt/.env <<EOF
APP_ENV=production
LLM_BACKEND=opencode-go
COMPOSE_PROFILES=
OPENCODE_GO_MODEL=iceman-contributor-free
OPENCODE_GO_API_KEY='$OPENCODE_GO_API_KEY'
OPENCODE_GO_FALLBACK_MODELS=
CLOUDFLARE_ACCOUNT_ID='$CLOUDFLARE_ACCOUNT_ID'
CLOUDFLARE_API_TOKEN='$CLOUDFLARE_API_TOKEN'
CLOUDFLARE_LLAMA_GUARD_MODEL=@cf/meta/llama-guard-3-8b
LLAMA_GUARD_BACKEND=cloudflare
LLAMA_GUARD_TIMEOUT_SECONDS=90
PROMPT_INJECTION_THRESHOLD=0.92
GUARDRAIL_LEVEL=off
LLM_TIMEOUT_SECONDS=120
CORS_ORIGINS=https://$APP_HOSTNAME
TRUSTED_HOSTS=$APP_HOSTNAME,127.0.0.1,localhost,api,api:8000
API_AUTH_TOKEN=
RATE_LIMIT_PER_MINUTE=60
MAX_BODY_BYTES=1000000
LOG_PROMPTS=false
GENERATION_CONCURRENCY=1
ADAPTIVE_ENABLED=true
PREFILTER_BLOCK_THRESHOLD=0.80
PREFILTER_ALLOW_THRESHOLD=0.20
EVALUATION_DEFAULT_MAX_REQUESTS=60
EVALUATION_HARD_MAX_REQUESTS=300
OTEL_EXPORTER_OTLP_ENDPOINT=
OTEL_SERVICE_NAME=llm-guardrail-lab
OTEL_CAPTURE_CONTENT=false
TRACE_CAPTURE_CONTENT=false
TRACE_DIR=/app/traces
TRACE_RETENTION_DAYS=7
TRACE_MAX_BYTES=50000000

# Observability plane, exposed through Caddy on dashboard subdomains.
OTEL_EXPORTER_OTLP_ENDPOINT=http://phoenix:6006
PHOENIX_UI_URL=https://phoenix.$APP_HOSTNAME
PROMETHEUS_URL=https://prometheus.$APP_HOSTNAME
GRAFANA_URL=https://grafana.$APP_HOSTNAME
GRAFANA_ADMIN_USER=admin
GRAFANA_ADMIN_PASSWORD='$GRAFANA_ADMIN_PASSWORD'
GRAFANA_ROOT_URL=https://grafana.$APP_HOSTNAME/
GRAFANA_DOMAIN=grafana.$APP_HOSTNAME
GITHUB_REPOSITORY=sjreal/idt
GITHUB_ACTIONS_WORKFLOW_FILE=ci.yml
GITHUB_ACTIONS_BRANCH=main
GITHUB_ACTIONS_POLL_SECONDS=300
EOF
chmod 600 /opt/idt/.env

cat > /opt/idt/.env.caddy <<EOF
APP_HOSTNAME=$APP_HOSTNAME
BASIC_AUTH_USER=$BASIC_AUTH_USER
BASIC_AUTH_HASH='$BASIC_AUTH_HASH'
EOF
chmod 600 /opt/idt/.env.caddy

cd /opt/idt
docker compose \
  -f docker-compose.yml \
  -f docker-compose.observability.yml \
  -f deploy/docker-compose.deploy.yml \
  --profile observability \
  up -d --build --remove-orphans

# Record the first health response in the bootstrap log.
sleep 10
curl -fsS --max-time 10 http://127.0.0.1:8000/health || true
