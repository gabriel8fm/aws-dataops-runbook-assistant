#!/usr/bin/env bash
# Level 3b: apply the real Terraform configuration to an AWS API emulator
# (moto in Docker, over TLS), verify the resources through the AWS APIs, run the
# S3 loader and the Athena assistant path with boto3, then destroy everything.
# No AWS account or credentials are used: every endpoint points at the emulator.
#
# Emulator limits (documented in the README):
# - Moto does not set the aws:SecureTransport and s3:TlsVersion condition keys,
#   so it denies every request under the TLS-only bucket policies. An override
#   file turns off only those two statements for this run.
# - Moto does not execute SQL. Athena results for the assistant are seeded from
#   the local demo warehouse; dbt does not run here.
# - Moto does not return the bucket tags that AWS provider 6.x reads through
#   S3 Control, so the drift check ignores tag-only changes on S3 buckets.
#
# Requires Docker, Terraform 1.7+ and a Python with requirements-aws.txt.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
PYTHON="${PYTHON:-$ROOT/.venv/bin/python}"
MOTO_IMAGE="${MOTO_IMAGE:-motoserver/moto:5.2.7}"
MOTO_PORT="${MOTO_PORT:-5055}"
ACCOUNT_ID=123456789012   # Moto's default account
CONTAINER="runbook-assistant-moto-$$"
WORK="$(mktemp -d)"

cleanup() {
  if [[ -n "${KEEP_EMULATOR:-}" ]]; then
    echo "KEEP_EMULATOR is set: container $CONTAINER and $WORK were left for debugging." >&2
    return
  fi
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

step() { printf '\n== %s\n' "$*"; }

# The AWS provider calls S3 Control at <account-id>.<endpoint host>.
if [[ "${CI:-}" == "true" ]] && ! grep -q "$ACCOUNT_ID.localhost" /etc/hosts; then
  echo "127.0.0.1 $ACCOUNT_ID.localhost" | sudo tee -a /etc/hosts >/dev/null
fi
if ! "$PYTHON" -c "import socket; socket.gethostbyname('$ACCOUNT_ID.localhost')" 2>/dev/null; then
  echo "$ACCOUNT_ID.localhost does not resolve. Add '127.0.0.1 $ACCOUNT_ID.localhost' to /etc/hosts." >&2
  exit 1
fi

step "Start $MOTO_IMAGE with a throwaway TLS certificate"
mkdir -p "$WORK/tls"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,DNS:$ACCOUNT_ID.localhost,IP:127.0.0.1" \
  -keyout "$WORK/tls/key.pem" -out "$WORK/tls/cert.pem" 2>/dev/null
chmod 644 "$WORK/tls/"*.pem
docker run -d --rm --name "$CONTAINER" -p "127.0.0.1:$MOTO_PORT:5000" -v "$WORK/tls:/tls:ro" \
  "$MOTO_IMAGE" -H 0.0.0.0 -p 5000 -c /tls/cert.pem -k /tls/key.pem >/dev/null
ENDPOINT="https://localhost:$MOTO_PORT"
for _ in $(seq 1 30); do
  curl -sf --cacert "$WORK/tls/cert.pem" "$ENDPOINT/moto-api/" >/dev/null && break
  sleep 1
done

# Only the emulator: dummy keys, no profile, no instance metadata.
unset AWS_PROFILE AWS_SESSION_TOKEN AWS_DEFAULT_PROFILE
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1
export AWS_ENDPOINT_URL="$ENDPOINT" AWS_CA_BUNDLE="$WORK/tls/cert.pem" AWS_EC2_METADATA_DISABLED=true

step "Copy infra/ and add the emulator override"
mkdir -p "$WORK/infra"
tar -C infra --exclude='./.terraform' --exclude='*.tfstate*' --exclude='terraform.tfvars' -cf - . \
  | tar -C "$WORK/infra" -xf -
cp -R schema "$WORK/schema"
cat >"$WORK/infra/emulator_override.tf" <<EOF
provider "aws" {
  access_key                  = "test"
  secret_key                  = "test"
  custom_ca_bundle            = "$WORK/tls/cert.pem"
  s3_use_path_style           = true
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  max_retries                 = 2

  endpoints {
    athena    = "$ENDPOINT"
    glue      = "$ENDPOINT"
    iam       = "$ENDPOINT"
    s3        = "$ENDPOINT"
    s3control = "$ENDPOINT"
    sts       = "$ENDPOINT"
  }
}

# Moto cannot evaluate the TLS condition keys; see the header of this script.
module "data_bucket" {
  attach_deny_insecure_transport_policy = false
  attach_require_latest_tls_policy      = false
}

module "athena_results_bucket" {
  attach_deny_insecure_transport_policy = false
  attach_require_latest_tls_policy      = false
}
EOF

step "terraform init and apply"
cd "$WORK/infra"
terraform init -input=false -no-color >/dev/null
terraform apply -auto-approve -input=false -no-color | grep -E '^(Apply complete|Error)'
terraform output -json >"$WORK/outputs.json"

step "Second plan: no changes (bucket tags excepted, see above)"
terraform plan -input=false -no-color -out="$WORK/replan.tfplan" >/dev/null
terraform show -json "$WORK/replan.tfplan" >"$WORK/replan.json"
"$PYTHON" - "$WORK/replan.json" <<'EOF'
import json, sys

plan = json.load(open(sys.argv[1]))
unexpected = []
for change in plan.get("resource_changes", []):
    actions = change["change"]["actions"]
    if actions == ["no-op"] or actions == ["read"]:
        continue
    before, after = change["change"]["before"] or {}, change["change"]["after"] or {}
    changed = {key for key in set(before) | set(after) if before.get(key) != after.get(key)}
    if change["type"] == "aws_s3_bucket" and actions == ["update"] and changed <= {"tags", "tags_all"}:
        continue
    unexpected.append(f"{change['address']}: {actions} {sorted(changed)}")
print("\n".join(unexpected) or "ok   no drift after apply")
sys.exit(1 if unexpected else 0)
EOF
cd "$ROOT"

step "Build the local demo warehouse (seed data for Athena results) and landing files"
"$PYTHON" pipeline.py demo >/dev/null
"$PYTHON" pipeline.py generate --landing "$WORK/landing" --start 2026-11-03 --end 2026-11-16 >/dev/null

step "Checks through the AWS APIs"
"$PYTHON" scripts/emulator_checks.py "$WORK/outputs.json" "$WORK/landing"

step "terraform destroy"
# Moto bug: once Terraform suspends versioning, deleting a key that has a
# delete marker fails with HTTP 500 (FakeDeleteMarker has no dispose). Remove
# delete markers, and the versions under them, while versioning is still on.
# force_destroy still empties every partition object and its old versions.
"$PYTHON" - "$WORK/outputs.json" <<'EOF'
import boto3, json, sys

s3, bucket = boto3.client("s3"), json.load(open(sys.argv[1]))["data_bucket"]["value"]
listing = s3.list_object_versions(Bucket=bucket)
marked = {item["Key"] for item in listing.get("DeleteMarkers", [])}
doomed = [{"Key": item["Key"], "VersionId": item["VersionId"]}
          for item in listing.get("Versions", []) + listing.get("DeleteMarkers", []) if item["Key"] in marked]
if doomed:
    s3.delete_objects(Bucket=bucket, Delete={"Objects": doomed, "Quiet": True})
EOF
cd "$WORK/infra"
terraform destroy -auto-approve -input=false -no-color | grep -E '^(Destroy complete|Error)'
left="$(terraform state list)"
if [[ -n "$left" ]]; then
  echo "FAIL resources left in state: $left" >&2
  exit 1
fi
"$PYTHON" - <<'EOF'
import boto3, sys

session = boto3.Session()
buckets = [item["Name"] for item in session.client("s3").list_buckets()["Buckets"]]
databases = [item["Name"] for item in session.client("glue").get_databases()["DatabaseList"]]
roles = [item["RoleName"] for item in session.client("iam").list_roles()["Roles"]
         if item["RoleName"].startswith("incident-")]
left = [name for name in buckets if name.startswith("runbook-assistant-")] + \
       [name for name in databases if name.startswith("incident_")] + roles
print("\n".join(f"FAIL left after destroy: {name}" for name in left) or "ok   destroy removed everything")
sys.exit(1 if left else 0)
EOF

step "Emulator test passed"
