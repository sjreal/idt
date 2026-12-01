# Single-EC2 demo deployment

This is the cheapest public deployment: one `t3.medium` EC2 instance, Docker
Compose, Caddy for HTTPS and basic auth, and an EBS data volume that holds
Docker's data-root. Evaluation results and traces therefore survive container
restarts, instance stop/start, and instance replacement (reattach the volume).

It is a demo, not a production service. There is one instance, no autoscaling,
no HA, and no SLA.

## What gets created

| Resource | Purpose |
| --- | --- |
| EC2 `t3.medium` (or a free-tier-eligible type) | Runs the API and frontend containers |
| EBS gp3 30 GB data volume | Docker data-root: images, named volumes, results, traces |
| Elastic IP | Stable public address; hostname is `<eip>.sslip.io` |
| Security group | Inbound 80/443 from anywhere; no SSH |
| IAM instance role | SSM agent and read access to `/idt/*` parameters |
| IAM GitHub role | OIDC role for `workflow_run` deploys over SSM |
| SSM parameters | Provider keys and basic-auth hash |
| Caddy | Let's Encrypt TLS, basic auth, security headers |

No ECR, ALB, NAT gateway, RDS, or CloudWatch agent is used.

On an AWS **FREE-plan** account, use an eligible type. For example:

```sh
INSTANCE_TYPE=c7i-flex.large ./scripts/provision_aws.sh
```

`c7i-flex.large` is 2 vCPU / 4 GB and was free-tier eligible at the time of
writing. `t3.small` (2 GB) is also eligible but tighter for the scanner stack;
add swap if you use it. The current demo runs on `c7i-flex.large`.

## Approximate cost

`us-east-1`, on-demand, 24/7, excluding tax and excluding OpenCode Go /
Cloudflare usage:

| Item | Monthly |
| --- | ---: |
| `t3.medium` | ~$30.37 |
| 30 GB root gp3 | ~$2.40 |
| 30 GB data gp3 | ~$2.40 |
| Public IPv4 (Elastic IP) | ~$3.65 |
| SSM parameters | $0 |
| **Total** | **~$39** |

On a FREE-plan account with a free-tier-eligible instance type, the instance
charge is covered by the plan; EBS and the public IPv4 still bill (roughly
$8–10/month), and the account's credits cover that for a while. Check
`aws freetier get-account-plan-state` for the remaining credits and expiry.

The provider costs are separate. `iceman-contributor-free` has published
zero rates; Cloudflare Workers AI has a daily free neuron allowance. A full
42-case × 3-arm run consumes provider quota, not additional AWS spend beyond
the running instance.

## Prerequisites

1. AWS SSO login for the target account/profile:

   ```sh
   aws sso login --profile <your-profile>
   ```

2. `.env` filled in with:

   ```dotenv
   OPENCODE_GO_API_KEY=...
   CLOUDFLARE_ACCOUNT_ID=...
   CLOUDFLARE_API_TOKEN=...
   ```

3. The target role must allow the actions in
   [`aws/provisioning-policy.json`](aws/provisioning-policy.json). The policy
   contains `__ACCOUNT_ID__` and `__REGION__` placeholders; render it for the
   account before attaching it:

   ```sh
   ACCOUNT_ID="$(aws sts get-caller-identity --profile <your-profile> --query Account --output text)"
   sed -e "s/__ACCOUNT_ID__/$ACCOUNT_ID/g" -e "s/__REGION__/us-east-1/g" \
     deploy/aws/provisioning-policy.json
   ```

   Attach the rendered policy in IAM Identity Center, or run provisioning with
   an equivalent admin role.

## Provision

```sh
AWS_PROFILE=redliner-deploy ./scripts/provision_aws.sh
```

The script:

1. Stores the provider keys and basic-auth hash in SSM.
2. Creates the instance role, instance profile, GitHub OIDC role, security
   group, Elastic IP, data volume, and instance.
3. Renders `cloud-init.sh` with the stable `<eip>.sslip.io` hostname.
4. Waits for SSM and, by default, for the first HTTPS health check.

Generated basic-auth credentials are written to `deploy/credentials.txt`
(gitignored, mode 600). The password is not printed.

## Enable the CD pipeline

Set these in GitHub → Settings → Secrets and variables → Actions:

**Secrets**

| Name | Value |
| --- | --- |
| `AWS_DEPLOY_ROLE_ARN` | printed by the provisioning script |
| `EC2_INSTANCE_ID` | printed by the provisioning script |

**Variables**

| Name | Value |
| --- | --- |
| `DEPLOY_ENABLED` | `true` |

Then push to `main`. When the `CI` workflow succeeds,
[`.github/workflows/deploy.yml`](../.github/workflows/deploy.yml) assumes the
OIDC role, runs `bash /opt/idt/deploy/update.sh` over SSM, and waits for the
result. The script does:

```sh
cd /opt/idt
git fetch --depth=1 origin main
git reset --hard origin/main
docker compose -f docker-compose.yml -f deploy/docker-compose.deploy.yml up -d --build
```

The first build on the instance takes several minutes. Subsequent builds reuse
Docker layers.

## Dashboards

The deploy includes the observability plane on the same instance:

| Surface | URL |
| --- | --- |
| Grafana | `https://grafana.<eip>.sslip.io` |
| Prometheus | `https://prometheus.<eip>.sslip.io` |
| Phoenix | `https://phoenix.<eip>.sslip.io` |

Caddy puts the same basic auth in front of each dashboard, and Grafana has its
own admin login as a second layer. The Grafana admin password is generated at
provisioning and stored in `deploy/credentials.txt` as `grafana_password`.

The app's Traces page reads these public URLs from `/api/observability/config`.
OTLP export points at `http://phoenix:6006` on the Compose network, so spans
flow to Phoenix without exposing the collector.

Observability increases memory use on the instance but adds no AWS services or
charges beyond the existing instance and EBS volume.

## Operations

| Task | Command |
| --- | --- |
| View bootstrap log | SSM → Run Command: `tail -n 200 /var/log/idt-bootstrap.log` |
| View container status | SSM: `cd /opt/idt && docker compose -f docker-compose.yml -f deploy/docker-compose.deploy.yml ps` |
| View API logs | SSM: `cd /opt/idt && docker compose logs --tail=200 api` |
| Restart the stack | SSM: `cd /opt/idt && docker compose -f docker-compose.yml -f deploy/docker-compose.deploy.yml restart` |
| Update manually | SSM: `bash /opt/idt/deploy/update.sh` |
| Stop the instance | `aws ec2 stop-instances --instance-ids <id>` |
| Destroy everything | Terminate the instance, then delete the EIP, data volume, security group, IAM roles, and `/idt/*` parameters |

The instance has no SSH port. Use SSM Session Manager or Run Command.

## Security notes

- Caddy enforces HTTPS and basic auth on every request.
- The API's `API_AUTH_TOKEN` is empty because the SPA does not send it; the edge
  basic auth is the access control. Do not expose port 8000.
- `TRUSTED_HOSTS` is set to the public hostname. `CORS_ORIGINS` is the same
  origin.
- The frontend nginx now forwards `X-Forwarded-For` and `X-Forwarded-Proto`;
  uvicorn runs with `--proxy-headers`, so rate limiting sees the real client IP.
- Provider keys live in SSM SecureString and are fetched at boot into
  `/opt/idt/.env` (mode 600), not committed.
- Keep the observability stack off this instance, or run it privately and
  access it over SSM port forwarding.
- `sslip.io` provides the public DNS name and Let's Encrypt certificate. If
  certificate issuance fails, check that security group ports 80 and 443 are
  open and that `APP_HOSTNAME` resolves to the EIP.

## Limitations

- Single instance: stopping it takes the demo offline.
- Basic auth is one shared credential; there is no per-user account or audit.
- Evaluation results are stored on EBS, not S3. Back up the volume or export
  CSV/JSON reports if they matter.
- The data volume is `DeleteOnTermination=false`; terminating the instance
  leaves it behind. Reattach it to a replacement instance to keep runs.
- No Prometheus/Grafana/Phoenix in this deployment. The local JSONL trace
  buffer and `/api/traces` still work.
