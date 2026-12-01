#!/usr/bin/env bash
# Provision the cheapest public demo: one t3.medium EC2 instance running the
# Compose stack, Caddy for HTTPS + basic auth, and an EBS data volume that keeps
# Docker's data-root (images, volumes, results, traces) across restarts.
#
# Prerequisites:
#   - AWS SSO session: aws sso login --profile redliner-deploy
#   - .env with OPENCODE_GO_API_KEY, CLOUDFLARE_ACCOUNT_ID, CLOUDFLARE_API_TOKEN
#   - The provisioning policy in deploy/aws/provisioning-policy.json attached to
#     the RedlinerDeploy permission set (or an equivalent admin role).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

AWS_PROFILE="${AWS_PROFILE:-redliner-deploy}"
AWS_REGION="${AWS_REGION:-us-east-1}"
PROJECT="${PROJECT:-idt-guardrail-lab}"
INSTANCE_TYPE="${INSTANCE_TYPE:-t3.medium}"
DATA_VOLUME_GB="${DATA_VOLUME_GB:-30}"
ROOT_VOLUME_GB="${ROOT_VOLUME_GB:-30}"
REPO_URL="${REPO_URL:-https://github.com/sjreal/idt.git}"
BASIC_AUTH_USER="${BASIC_AUTH_USER:-demo}"
WAIT_FOR_HEALTH="${WAIT_FOR_HEALTH:-true}"
CREDENTIALS_FILE="$ROOT/deploy/credentials.txt"

export AWS_PROFILE AWS_REGION

die() { echo "ERROR: $*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }

get_env() {
  local key="$1" value
  value="$(grep -E "^${key}=" .env 2>/dev/null | head -n1 | cut -d= -f2- || true)"
  value="${value%\"}"; value="${value#\"}"
  value="${value%\'}"; value="${value#\'}"
  printf '%s' "$value"
}

log "Checking AWS identity"
aws sts get-caller-identity --query '[Account,Arn]' --output text
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
if [ -n "${EXPECTED_ACCOUNT_ID:-}" ] && [ "$ACCOUNT_ID" != "$EXPECTED_ACCOUNT_ID" ]; then
  die "Expected AWS account $EXPECTED_ACCOUNT_ID, got $ACCOUNT_ID"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
render_policy() {
  sed -e "s|__ACCOUNT_ID__|$ACCOUNT_ID|g" \
      -e "s|__REGION__|$AWS_REGION|g" \
      "$1" > "$TMP_DIR/$(basename "$1")"
}
for policy in deploy/aws/*.json; do
  render_policy "$policy"
done

[ -f .env ] || die ".env not found; copy .env.example and fill in the provider keys"
OPENCODE_GO_API_KEY="$(get_env OPENCODE_GO_API_KEY)"
CLOUDFLARE_ACCOUNT_ID="$(get_env CLOUDFLARE_ACCOUNT_ID)"
CLOUDFLARE_API_TOKEN="$(get_env CLOUDFLARE_API_TOKEN)"
[ -n "$OPENCODE_GO_API_KEY" ] || die "OPENCODE_GO_API_KEY is empty in .env"
[ -n "$CLOUDFLARE_ACCOUNT_ID" ] || die "CLOUDFLARE_ACCOUNT_ID is empty in .env"
[ -n "$CLOUDFLARE_API_TOKEN" ] || die "CLOUDFLARE_API_TOKEN is empty in .env"

# Preserve the basic-auth password across re-runs; never commit this file.
umask 077
if [ -f "$CREDENTIALS_FILE" ]; then
  BASIC_AUTH_USER="$(sed -n 's/^username=//p' "$CREDENTIALS_FILE" | head -n1)"
  BASIC_AUTH_PASSWORD="$(sed -n 's/^password=//p' "$CREDENTIALS_FILE" | head -n1)"
fi
if [ -z "${BASIC_AUTH_PASSWORD:-}" ]; then
  BASIC_AUTH_PASSWORD="$(python3 -c 'import secrets; print(secrets.token_urlsafe(18))')"
  printf 'username=%s\npassword=%s\n' "$BASIC_AUTH_USER" "$BASIC_AUTH_PASSWORD" > "$CREDENTIALS_FILE"
fi
BASIC_AUTH_HASH="$(htpasswd -nbB "$BASIC_AUTH_USER" "$BASIC_AUTH_PASSWORD" | cut -d: -f2 | sed 's/^\$2y\$/\$2b\$/')"
[ -n "$BASIC_AUTH_HASH" ] || die "Could not generate a basic-auth hash"

GRAFANA_ADMIN_PASSWORD="$(sed -n 's/^grafana_password=//p' "$CREDENTIALS_FILE" | head -n1)"
if [ -z "${GRAFANA_ADMIN_PASSWORD:-}" ]; then
  GRAFANA_ADMIN_PASSWORD="$(python3 -c 'import secrets; print(secrets.token_urlsafe(18))')"
  printf 'grafana_user=admin\ngrafana_password=%s\n' "$GRAFANA_ADMIN_PASSWORD" >> "$CREDENTIALS_FILE"
fi

log "Storing deployment parameters in SSM"
put_parameter() {
  aws ssm put-parameter --name "$1" --type "$3" --value "$2" --overwrite >/dev/null
}
put_parameter /idt/OPENCODE_GO_API_KEY "$OPENCODE_GO_API_KEY" SecureString
put_parameter /idt/CLOUDFLARE_ACCOUNT_ID "$CLOUDFLARE_ACCOUNT_ID" SecureString
put_parameter /idt/CLOUDFLARE_API_TOKEN "$CLOUDFLARE_API_TOKEN" SecureString
put_parameter /idt/BASIC_AUTH_USER "$BASIC_AUTH_USER" String
put_parameter /idt/BASIC_AUTH_HASH "$BASIC_AUTH_HASH" SecureString
put_parameter /idt/GRAFANA_ADMIN_PASSWORD "$GRAFANA_ADMIN_PASSWORD" SecureString

log "Ensuring IAM instance role and GitHub deploy role"
if ! aws iam get-role --role-name idt-instance-role >/dev/null 2>&1; then
  aws iam create-role \
    --role-name idt-instance-role \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' \
    >/dev/null
fi
aws iam attach-role-policy \
  --role-name idt-instance-role \
  --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore >/dev/null
aws iam put-role-policy \
  --role-name idt-instance-role \
  --policy-name idt-instance-secrets \
  --policy-document "file://$TMP_DIR/instance-policy.json"

if ! aws iam get-instance-profile --instance-profile-name idt-instance-profile >/dev/null 2>&1; then
  aws iam create-instance-profile --instance-profile-name idt-instance-profile >/dev/null
fi
aws iam add-role-to-instance-profile \
  --instance-profile-name idt-instance-profile \
  --role-name idt-instance-role >/dev/null 2>&1 || true

OIDC_ARN="$(aws iam list-open-id-connect-providers \
  --query "OpenIDConnectProviderList[?contains(Arn, 'token.actions.githubusercontent.com')].Arn | [0]" \
  --output text 2>/dev/null || true)"
if [ -z "$OIDC_ARN" ] || [ "$OIDC_ARN" = "None" ]; then
  OIDC_ARN="$(aws iam create-open-id-connect-provider \
    --url https://token.actions.githubusercontent.com \
    --client-id-list sts.amazonaws.com \
    --thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1 \
    --query OpenIDConnectProviderArn --output text)"
fi

if ! aws iam get-role --role-name idt-github-deploy >/dev/null 2>&1; then
  aws iam create-role \
    --role-name idt-github-deploy \
    --assume-role-policy-document "file://$TMP_DIR/github-trust-policy.json" \
    >/dev/null
fi
aws iam put-role-policy \
  --role-name idt-github-deploy \
  --policy-name idt-github-deploy \
  --policy-document "file://$TMP_DIR/github-deploy-policy.json"
GITHUB_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/idt-github-deploy"

log "Discovering the default VPC"
VPC_ID="$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)"
[ -n "$VPC_ID" ] && [ "$VPC_ID" != "None" ] || die "No default VPC found; create one or adjust the script for a custom VPC"
SUBNET_ID="$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" Name=default-for-az,Values=true --query 'Subnets[0].SubnetId' --output text)"
[ -n "$SUBNET_ID" ] && [ "$SUBNET_ID" != "None" ] || die "No default subnet found in $VPC_ID"
AZ="$(aws ec2 describe-subnets --subnet-ids "$SUBNET_ID" --query 'Subnets[0].AvailabilityZone' --output text)"

log "Ensuring security group (80/443 only; no SSH)"
SG_ID="$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" Name=group-name,Values=idt-guardrail-lab --query 'SecurityGroups[0].GroupId' --output text)"
if [ -z "$SG_ID" ] || [ "$SG_ID" = "None" ]; then
  SG_ID="$(aws ec2 create-security-group \
    --group-name idt-guardrail-lab \
    --description "LLM Guardrail Lab demo (HTTP/HTTPS only)" \
    --vpc-id "$VPC_ID" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=Project,Value=$PROJECT}]" \
    --query GroupId --output text)"
fi
aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --protocol tcp --port 80 --cidr 0.0.0.0/0 >/dev/null 2>&1 || true
aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --protocol tcp --port 443 --cidr 0.0.0.0/0 >/dev/null 2>&1 || true

log "Ensuring stable public address"
ALLOC_ID="$(aws ec2 describe-addresses --filters "Name=tag:Project,Values=$PROJECT" --query 'Addresses[0].AllocationId' --output text)"
if [ -z "$ALLOC_ID" ] || [ "$ALLOC_ID" = "None" ]; then
  ALLOC_ID="$(aws ec2 allocate-address --domain vpc --query AllocationId --output text)"
  aws ec2 create-tags --resources "$ALLOC_ID" --tags "Key=Project,Value=$PROJECT" >/dev/null
fi
PUBLIC_IP="$(aws ec2 describe-addresses --allocation-ids "$ALLOC_ID" --query 'Addresses[0].PublicIp' --output text)"
APP_HOSTNAME="${PUBLIC_IP}.sslip.io"

log "Ensuring persistent data volume"
VOLUME_ID="$(aws ec2 describe-volumes \
  --filters "Name=tag:Project,Values=$PROJECT" Name=tag:Role,Values=data Name=availability-zone,Values="$AZ" \
  --query 'Volumes[0].VolumeId' --output text)"
if [ -z "$VOLUME_ID" ] || [ "$VOLUME_ID" = "None" ]; then
  VOLUME_ID="$(aws ec2 create-volume \
    --availability-zone "$AZ" \
    --size "$DATA_VOLUME_GB" \
    --volume-type gp3 \
    --encrypted \
    --tag-specifications "ResourceType=volume,Tags=[{Key=Project,Value=$PROJECT},{Key=Role,Value=data},{Key=Name,Value=idt-guardrail-lab-data}]" \
    --query VolumeId --output text)"
  aws ec2 wait volume-available --volume-ids "$VOLUME_ID"
fi

log "Ensuring the EC2 instance"
AMI_ID="$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 --query Parameter.Value --output text)"
INSTANCE_ID="$(aws ec2 describe-instances \
  --filters "Name=tag:Project,Values=$PROJECT" Name=tag:Role,Values=app Name=instance-state-name,Values=pending,running,stopped \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)"
if [ -z "$INSTANCE_ID" ] || [ "$INSTANCE_ID" = "None" ]; then
  sed -e "s|__AWS_REGION__|$AWS_REGION|g" \
      -e "s|__APP_HOSTNAME__|$APP_HOSTNAME|g" \
      -e "s|__REPO_URL__|$REPO_URL|g" \
      deploy/cloud-init.sh > /tmp/idt-cloud-init.sh
  INSTANCE_ID="$(aws ec2 run-instances \
    --image-id "$AMI_ID" \
    --instance-type "$INSTANCE_TYPE" \
    --iam-instance-profile Name=idt-instance-profile \
    --security-group-ids "$SG_ID" \
    --subnet-id "$SUBNET_ID" \
    --metadata-options 'HttpTokens=required,HttpEndpoint=enabled' \
    --block-device-mappings "DeviceName=/dev/xvda,Ebs={VolumeSize=$ROOT_VOLUME_GB,VolumeType=gp3,DeleteOnTermination=true,Encrypted=true}" \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=idt-guardrail-lab},{Key=Project,Value=$PROJECT},{Key=Role,Value=app}]" \
    --user-data "file:///tmp/idt-cloud-init.sh" \
    --query 'Instances[0].InstanceId' --output text)"
else
  STATE="$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" --query 'Reservations[0].Instances[0].State.Name' --output text)"
  if [ "$STATE" = "stopped" ]; then
    aws ec2 start-instances --instance-ids "$INSTANCE_ID" >/dev/null
  fi
fi
# Attach the data volume as early as possible: cloud-init waits for it, and
# waiting for the instance to reach "running" first can delay the attach past
# the bootstrap window on a busy free-tier account.
for _ in $(seq 1 120); do
  VOLUME_STATE="$(aws ec2 describe-volumes --volume-ids "$VOLUME_ID" --query 'Volumes[0].State' --output text)"
  if [ "$VOLUME_STATE" = "in-use" ]; then
    ATTACHED_TO="$(aws ec2 describe-volumes --volume-ids "$VOLUME_ID" --query 'Volumes[0].Attachments[0].InstanceId' --output text)"
    [ "$ATTACHED_TO" = "$INSTANCE_ID" ] && break
  fi
  if [ "$VOLUME_STATE" = "available" ]; then
    aws ec2 attach-volume --volume-id "$VOLUME_ID" --instance-id "$INSTANCE_ID" --device /dev/sdf >/dev/null 2>&1 && break
  fi
  sleep 5
done
aws ec2 wait volume-in-use --volume-ids "$VOLUME_ID"
aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"

ASSOCIATED="$(aws ec2 describe-addresses --allocation-ids "$ALLOC_ID" --query 'Addresses[0].InstanceId' --output text)"
if [ "$ASSOCIATED" != "$INSTANCE_ID" ]; then
  aws ec2 associate-address --instance-id "$INSTANCE_ID" --allocation-id "$ALLOC_ID" >/dev/null
fi

log "Waiting for SSM to see the instance"
for _ in $(seq 1 60); do
  PING="$(aws ssm describe-instance-information \
    --filters "Key=InstanceIds,Values=$INSTANCE_ID" \
    --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null || true)"
  [ "$PING" = "Online" ] && break
  sleep 10
done
[ "${PING:-}" = "Online" ] || die "Instance did not register with SSM; check the instance profile and outbound network"

if [ "$WAIT_FOR_HEALTH" = "true" ]; then
  log "Waiting for the first build and HTTPS (up to 30 minutes)"
  for _ in $(seq 1 120); do
    if curl -fsS --max-time 10 -u "$BASIC_AUTH_USER:$BASIC_AUTH_PASSWORD" "https://$APP_HOSTNAME/health" >/dev/null 2>&1; then
      HEALTH_OK=1
      break
    fi
    sleep 15
  done
  [ "${HEALTH_OK:-0}" = "1" ] && log "Health check passed" || log "Health check not ready yet; inspect /var/log/idt-bootstrap.log on the instance"
fi

cat <<EOF

Provisioning complete.

  URL:        https://$APP_HOSTNAME
  Username:   $BASIC_AUTH_USER
  Password:   stored in $CREDENTIALS_FILE (not printed)
  Instance:   $INSTANCE_ID
  EIP:        $PUBLIC_IP
  Data EBS:   $VOLUME_ID (Docker data-root; survives restarts)
  Region:     $AWS_REGION

GitHub repository configuration:

  Settings -> Secrets and variables -> Actions -> Secrets:
    AWS_DEPLOY_ROLE_ARN = $GITHUB_ROLE_ARN
    EC2_INSTANCE_ID     = $INSTANCE_ID

  Settings -> Secrets and variables -> Actions -> Variables:
    DEPLOY_ENABLED      = true

After that, a successful CI run on main triggers .github/workflows/deploy.yml,
which runs deploy/update.sh over SSM.

EOF
