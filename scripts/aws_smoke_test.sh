#!/usr/bin/env bash
# End-to-end run against a real AWS account: normal run, idempotent rerun,
# quality failure, and reprocess. Creates S3 objects and runs Athena queries
# (billable, but demo-sized). Run `terraform apply` in infra/ first.
#
# Required: two AWS CLI profiles that assume the roles Terraform created, e.g.
#   [profile incident-pipeline]
#   role_arn = <terraform output -raw pipeline_role_arn>
#   source_profile = <your profile>
#   [profile incident-assistant]
#   role_arn = <terraform output -raw assistant_role_arn>
#   source_profile = <your profile>
set -euo pipefail

cd "$(dirname "$0")/.."
PIPELINE_PROFILE="${PIPELINE_PROFILE:-incident-pipeline}"
ASSISTANT_PROFILE="${ASSISTANT_PROFILE:-incident-assistant}"
PYTHON="${PYTHON:-$PWD/.venv/bin/python}"
PATH="$(dirname "$PYTHON"):$PATH"   # dbt from the same virtual environment
export PATH

eval "$(terraform -chdir=infra output -raw env_exports)"
DAY="$("$PYTHON" -c 'import datetime as d; print(d.datetime.now(d.timezone.utc).date() - d.timedelta(days=1))')"
FAULTY=.warehouse/aws-faulty

step() { printf '\n== %s\n' "$*"; }
mkdir -p .warehouse

step "1. Generate 14 days ending $DAY, load them, and run dbt build (pipeline role)"
AWS_PROFILE="$PIPELINE_PROFILE" "$PYTHON" pipeline.py run --backend aws --run-dbt | tee .warehouse/aws-run.json

step "2. Ask the demo question (assistant role, read-only)"
AWS_PROFILE="$ASSISTANT_PROFILE" "$PYTHON" runbook.py incidents --warehouse athena

step "3. Rerun $DAY: partition counts must not change"
AWS_PROFILE="$PIPELINE_PROFILE" "$PYTHON" pipeline.py load --backend aws --start "$DAY" --end "$DAY"

step "4. Load a faulty copy of $DAY: dbt build must fail and skip incidents_validated"
"$PYTHON" pipeline.py generate --inject-faults --landing "$FAULTY" --start "$DAY" --end "$DAY" >/dev/null
if AWS_PROFILE="$PIPELINE_PROFILE" "$PYTHON" pipeline.py load --backend aws --landing "$FAULTY" \
    --start "$DAY" --end "$DAY" --run-dbt; then
  echo "Expected dbt build to fail on the faulty batch" >&2
  exit 1
fi
echo "dbt build failed as expected; the assistant still answers from the last good snapshot:"
AWS_PROFILE="$ASSISTANT_PROFILE" "$PYTHON" runbook.py incidents --warehouse athena

step "5. Reprocess $DAY from clean data and rebuild"
AWS_PROFILE="$PIPELINE_PROFILE" "$PYTHON" pipeline.py reprocess --backend aws --start "$DAY" --end "$DAY" --run-dbt

step "Done. Failing rows from step 4 are kept in the incident_assertions database."
echo "Remove everything with: terraform -chdir=infra destroy"
