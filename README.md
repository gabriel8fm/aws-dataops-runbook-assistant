# AWS DataOps Runbook Assistant

A portfolio project that builds and operates a small, reliable incident-data
pipeline on Amazon S3, the AWS Glue Data Catalog and Amazon Athena, and uses the
validated data to answer incident questions with cited runbooks. It is the AWS
counterpart of
[gcp-dataops-runbook-assistant](https://github.com/gabriel8fm/gcp-dataops-runbook-assistant).
Both share the generator, the local warehouse and the assistant.

- **Ingestion.** A deterministic generator produces synthetic incident events.
  Each batch overwrites one S3 partition (`batch_date=YYYY-MM-DD`), so loads are
  idempotent, late events are absorbed, and any date range can be replayed.
- **Transformation and quality.** dbt (`dbt-athena`) builds a validated incident
  table. Eight quality tests guard keys, required fields, accepted values,
  timestamps and freshness. `dbt build` skips the table when any of them fails.
- **Assistant.** A read-only, parameterized Athena query over the validated table
  is combined with offline runbook retrieval. Answers cite the data source and
  the runbook ID, and the assistant abstains when evidence is missing.
- **Infrastructure and CI.** Terraform defines the AWS resources with
  `terraform-aws-modules` registry modules plus one small local module. GitHub
  Actions runs the Python tests, stubbed AWS contract tests, `dbt parse` with
  graph checks, `terraform test` with a mocked provider, and a full
  `terraform apply`, loader, assistant and `destroy` cycle against an AWS API
  emulator (moto over TLS), all without AWS credentials.

All incidents, services and runbooks are fictional. The repository holds no
credentials, Terraform state or customer data. Text, examples and answers use
US English (en-US).

## Architecture

```mermaid
flowchart LR
    gen["pipeline.py generate<br/>deterministic JSONL<br/>one file per delivery date"] --> landing[("local landing zone<br/>batch_date=YYYY-MM-DD")]
    landing -->|"load: overwrite one S3 object"| raw[("s3://data/raw/incident_events/<br/>batch_date=YYYY-MM-DD/events.jsonl")]
    raw --> glue[("Glue table incident_raw.incident_events<br/>partition projection on batch_date")]
    glue --> base["base_incident_events (view)<br/>typed, one row per raw row"]
    base --> stg["stg_incident_events (view)<br/>collapses exact redeliveries"]
    base --> checks{{"8 dbt tests<br/>keys, required fields,<br/>accepted values, timestamps, freshness"}}
    stg --> checks
    checks -->|"all pass"| validated[("incident_analytics.incidents_validated<br/>Parquet, high-availability swap")]
    checks -.->|"any fail: dbt skips it, last good snapshot stays"| validated
    validated -->|"catalog query, typed parameters,<br/>reader role, enforced scan ceiling"| assistant["runbook.py incidents"]
    runbooks[("data/runbooks.json<br/>SQLite FTS5 / BM25")] --> assistant
    assistant --> answer["answer + citations<br/>data source#query_id, RB-*"]
```

The same contracts run in two modes:

| Layer | Local mode (no credentials) | AWS mode |
| --- | --- | --- |
| Raw table | SQLite `raw_incident_events` | Glue table `incident_raw.incident_events` over S3 |
| Idempotent load | `DELETE` + `INSERT` per `batch_date` in one transaction | `PutObject` to the partition's fixed key, then any other object in that partition is deleted |
| Staging and checks | SQL in `dataops/local_warehouse.py` | dbt models and singular tests in `dbt/` |
| Validated table | Rebuilt only if all checks pass | `dbt build` skips `incidents_validated` if a test upstream fails |
| Assistant query | SQLite opened with `mode=ro` | Reader role, one Athena workgroup with an enforced 100 MiB scan ceiling |

### From the GCP version to AWS

| Concern | GCP version | AWS version |
| --- | --- | --- |
| Storage and query | BigQuery | S3 + Glue Data Catalog + Athena (engine v3) |
| Partition overwrite | Load job to `table$YYYYMMDD` with `WRITE_TRUNCATE` | One object per partition at a fixed key; `PutObject` replaces it atomically |
| Partition discovery | Native | Partition projection (no crawler, no `MSCK REPAIR`) |
| Transform and checks | Dataform assertions | dbt (`dbt-athena`) singular tests; `dbt build` skips downstream models |
| Failing rows | Assertion views in `incident_assertions` | `store_failures` tables in `incident_assertions` |
| Cost ceiling | `maximum_bytes_billed` per job | `bytes_scanned_cutoff_per_query` on an enforced workgroup |
| Cost attribution | Job labels | Workgroup tags and provider `default_tags` |
| Identity | Keyless service accounts, impersonation | IAM roles, `sts:AssumeRole`, no access keys |
| Terraform | `terraform-google-modules` | `terraform-aws-modules` (S3, IAM) + local `athena-catalog` module |
| Offline infra check | `terraform plan` with a dummy token | `terraform test` with `mock_provider "aws"` |

### Repository layout

```text
runbook.py                  Runbook CLI: ask, evaluate, incidents (local or Athena)
pipeline.py                 generate, load, transform, check, run, reprocess, status, demo
dataops/events.py           Generator, schema helpers, fault injection
dataops/local_warehouse.py  SQLite stand-in for raw, staging, checks, validated
dataops/aws_backend.py      S3 partition loads and read-only Athena queries
dataops/incident_query.py   Question parsing, query catalog, cited answers
schema/incident_events.json Raw schema shared by Python and Terraform
dbt/                        dbt project (sources, staging, marts, singular tests)
infra/                      Terraform: S3 buckets, Glue catalog, Athena workgroups, IAM roles
infra/tests/                terraform test with a mocked AWS provider
scripts/emulator_test.sh    Apply, verify, load, query and destroy against moto (Docker)
scripts/emulator_checks.py  Checks the emulator run makes through the AWS APIs
scripts/aws_smoke_test.sh   End-to-end run against a real account
data/runbooks.json          Six fictional runbooks
data/samples/               Batch with intentional faults
docs/operations.md          Diagnose failures and reprocess batches
Makefile                    test, contract, tf-test, emulator-test, check, aws-smoke
```

## Event schema

One row is one lifecycle change of one incident. The source of truth is
[schema/incident_events.json](schema/incident_events.json). Terraform builds the
Glue table columns from it.

| Field | Type | Raw Glue type | Notes |
| --- | --- | --- | --- |
| `event_id` | STRING | `string` | Stable key: `evt-` + 16 hex chars of `sha256(incident_id:sequence)` |
| `incident_id` | STRING | `string` | Stable key: `INC-YYYYMMDD-NNN` (open date and number) |
| `sequence` | INTEGER | `bigint` | Lifecycle step, starting at 1 |
| `service` | STRING | `string` | `checkout`, `edge-gateway`, `orders-db`, `order-queue`, `ci-platform`, `cluster-dns` |
| `severity` | STRING | `string` | `critical`, `high`, `medium`, `low` |
| `status` | STRING | `string` | `open`, `acknowledged`, `mitigated`, `resolved` |
| `summary` | STRING | `string` | Synthetic symptom text, used to find a runbook |
| `event_ts` | TIMESTAMP | `string` | When the change happened (UTC, ISO 8601) |
| `batch_date` | DATE | partition key `date` | Delivery date of the batch, read from the S3 path |
| `ingested_at` | TIMESTAMP | `string` | When the loader wrote the batch |

The raw table is lenient on purpose. Timestamps stay strings in raw and are
typed in `base_incident_events`, so a bad record lands in S3 and a dbt test
reports it with its `batch_date`, instead of breaking every query on the table.
The loader still rejects a timestamp it cannot parse, like the local loader.

The generator derives every value from `(seed, date)`. About 15% of events
arrive one or two days late, and incidents can cross midnight, so a batch can
carry events from earlier days. `incidents_validated` holds one row per incident
with its latest status, lifecycle timestamps, `event_count` and
`last_batch_date`.

## How to test

| Level | Command | Needs | What it proves |
| --- | --- | --- | --- |
| 1. Offline | `make test` | Python 3.11+, nothing else | Pipeline logic, checks, idempotency, late events, the assistant, the retrieval evaluation and the full demo scenario |
| 2. Contracts | `make venv contract` (add `PYTHON=python3.13` if your default Python is newer) | Python 3.11 to 3.13 with `requirements-aws.txt` | S3 and Athena request shapes (botocore stubs validate them against the AWS API models), `dbt parse`, and the dbt graph that gates `incidents_validated` |
| 3. Infrastructure | `make tf-test` | Terraform 1.7+, tflint | `fmt`, `validate`, tflint, and plan-time tests with a mocked provider: scan ceiling, partition projection, least-privilege policies |
| 4. AWS API emulator | `make venv emulator-test` | Docker, Terraform 1.7+, the virtual environment from level 2 | `terraform apply` of the real configuration, no drift on a second plan, the created resources read back through the AWS APIs, the S3 loader (overwrite, stray-object cleanup, object versions), the Athena assistant path, and a clean `terraform destroy`. See [Emulator run](#emulator-run) |
| 5. Real AWS | `make aws-smoke` | An AWS account, `terraform apply`, two role profiles | The same five scenarios against S3, Glue and Athena, including `dbt build` and IAM enforcement. Billable. See [AWS mode](#aws-mode) |

`make check` runs levels 1 to 4, the same as CI. Level 5 has not been run yet
(see [Test coverage](#test-coverage)).

## Local mode

Requires Python 3.11+ with SQLite FTS5 (included in standard Python builds). No
packages, credentials or network access are needed.

### Original runbook assistant

```bash
python3 runbook.py ask "Checkout restarting with OOMKilled"
python3 runbook.py ask "Ingress responding with 502 after rollout"
python3 runbook.py evaluate
```

### Full pipeline scenario

```bash
python3 pipeline.py demo
python3 runbook.py incidents --as-of 2026-11-17T06:00:00Z
python3 -m unittest discover -s tests -v
```

`pipeline.py demo` rebuilds `.warehouse/demo/` from fixed dates
(2026-11-03 to 2026-11-16). It runs the five steps below and prints a JSON
report that ends with `"passed": true`. The exit code is 1 if any expectation
fails.

### Step by step

```bash
# Generate and load 14 daily batches, then run checks and build the validated table.
python3 pipeline.py run --start 2026-11-03 --end 2026-11-16 --as-of 2026-11-17T06:00:00Z

# Ask the demo question against that warehouse.
python3 runbook.py incidents --db .warehouse/incidents.db --as-of 2026-11-17T06:00:00Z

# Overwrite one partition with the intentional-fault sample, then validate.
python3 pipeline.py load --file data/samples/faulty_batch_2026-11-16.jsonl --batch-date 2026-11-16
python3 pipeline.py transform --as-of 2026-11-17T06:00:00Z          # exit code 1

# Replay the partition from clean source data.
python3 pipeline.py reprocess --start 2026-11-16 --end 2026-11-16 --as-of 2026-11-17T06:00:00Z
python3 pipeline.py status
```

Without `--start` and `--end`, `run` and `reprocess` use the 14 days ending
yesterday (UTC). Without `--as-of`, checks and questions use the current time.

## Expected behavior

### 1. Normal run

All eight checks pass, and `incidents_validated` is rebuilt. Loading the same
batch again replaces its partition: the raw row count and the validated count
stay the same (241 raw rows and 68 incidents after 2026-11-15 in the demo).
When the 2026-11-16 batch arrives, it carries late events. For example,
`evt-1933e0953ee4b55c` is the `mitigated` event (sequence 3) of
`INC-20261114-005`. It happened at 2026-11-15T02:17:35Z but was delivered on
2026-11-16, one day after the `resolved` event (sequence 4). After the run, the
incident has `event_count` 4 instead of 3 and a `mitigated_at` time. Its status
stays `resolved`, because the latest state is chosen by `sequence`, not by
arrival order.

The assistant then answers the demo question:

```text
$ python3 runbook.py incidents --as-of 2026-11-17T06:00:00Z
question (default): Which service had the most critical incidents in the last
seven days and which runbook should I check?

answer: checkout had the most critical incidents opened between 2026-11-10T06:00:00Z and
2026-11-17T06:00:00Z. checkout: 2 critical incident(s) (INC-20261111-002,
INC-20261116-002); most common symptom "checkout deployment in CrashLoopBackOff
after release". Consult RB-K8S-01 (Checkout deployment enters CrashLoopBackOff):
Check the failing revision, pod events, previous container logs and the last
termination reason. Data source: local:incidents_validated#top_services_by_severity_v1.

citations: ["local:incidents_validated#top_services_by_severity_v1", "RB-K8S-01"]
```

In AWS mode the data citation is
`athena:incident_analytics.incidents_validated#top_services_by_severity_v1`.
The JSON output also includes `evidence`: the query ID, its typed parameters,
counts per service, the incident IDs, and the snapshot time.

### 2. Quality failure

[data/samples/faulty_batch_2026-11-16.jsonl](data/samples/faulty_batch_2026-11-16.jsonl)
is the 2026-11-16 batch with six injected defects. `pipeline.py generate
--inject-faults` reproduces it, and a test checks that the file matches.

| Injected defect | Check that fails |
| --- | --- |
| Event copy without `event_id` | `assert_event_id_not_null` |
| Same `event_id` with a different `status` | `assert_event_id_unique` |
| `service` is null | `assert_required_fields_not_null` |
| `severity = "urgent"` | `assert_valid_severity` |
| `event_ts` 30 days in the future | `assert_event_ts_not_future` |
| One event of an incident moved to another service | `assert_incident_single_service` |

`transform` exits with code 1 and lists the failed checks with sample rows.
`validated_table_updated` is `false`, and `incidents_validated` keeps the last
good snapshot. If someone asks a question at this point, the assistant still
answers from that snapshot but adds the warning `Latest quality run failed`. In
AWS mode, `dbt build` reports the failed tests, stores their rows in
`incident_assertions`, and skips `incidents_validated`.

See [docs/operations.md](docs/operations.md) to diagnose each check.

### 3. Reprocessing

`reprocess --start D1 --end D2` regenerates the landing files for the range (or
replays them with `--from-landing`), replaces each partition, and runs the
checks again. In the demo, replaying 2026-11-16 restores the same raw count and
validated count as before the faulty load. Running it twice changes nothing.

### When evidence is insufficient

- An unsupported question returns `mode: "abstain"` and runs no query.
- A window with no incidents of that severity returns
  `mode: "insufficient_evidence"` with the data citation and no runbook.
- If no runbook matches the service's symptoms, the answer says so and cites no
  runbook.
- If the newest event is older than 48 hours, the answer includes a stale-data
  warning.

## AWS mode

The Terraform apply and destroy, the loader and the assistant's Athena calls
run in CI against an AWS API emulator ([Emulator run](#emulator-run)). Nothing
in this section has been run against a real AWS account yet (see
[Test coverage](#test-coverage)). Apply creates billable resources. At demo size
(a few hundred rows, a few KB per partition), S3 storage and Athena scans should
cost cents, but that has not been measured.

### Permissions

The person who runs Terraform needs, in one account and Region:

| Service | Why |
| --- | --- |
| S3 | Create both buckets with versioning, encryption, lifecycle rules, public access block and bucket policies |
| AWS Glue | Create three databases and the raw table |
| Amazon Athena | Create two workgroups |
| IAM | Create two roles and two customer-managed policies, and attach them |

The account must use IAM access control for the Glue Data Catalog (the default).
If AWS Lake Formation permissions are enforced, both roles also need Lake
Formation grants on the three databases.

`infra/` composes registry modules and one local module:

| File | Module | Creates |
| --- | --- | --- |
| `s3.tf` | `terraform-aws-modules/s3-bucket/aws` (two calls) | Data bucket (versioned, noncurrent versions expire after 7 days) and Athena results bucket (objects expire after 7 days); both SSE-S3, TLS-only, public access blocked, bucket-owner-enforced |
| `catalog.tf` | `./modules/athena-catalog` (local) | `incident_raw`, `incident_analytics`, `incident_assertions`; the raw JSON table with partition projection; the `incident-pipeline` and `incident-assistant` workgroups (engine v3, enforced configuration, 100 MiB scan ceiling, SSE-S3 results) |
| `iam.tf` | `terraform-aws-modules/iam/aws//modules/iam-policy` and `//modules/iam-role` | Two policies and two roles, trusted by `operator_principal_arns` |

There is no official module for the Glue Data Catalog or Athena, so the local
module wraps those resources and `infra/tests/` covers them.

Terraform creates two roles with no access keys:

| Role | Athena | Glue | S3 |
| --- | --- | --- | --- |
| `incident-pipeline` | `incident-pipeline` workgroup | Read all three databases; create and replace tables in `incident_analytics` and `incident_assertions` only | Read and write `raw/incident_events/` and `dbt/`; results under `pipeline/` |
| `incident-assistant-reader` | `incident-assistant` workgroup | Read `incident_analytics.incidents_validated` only | Read that table's objects; results under `assistant/` |

The pipeline role cannot change the raw table definition, which Terraform owns.
The reader role cannot read raw data. `terraform test` checks both rules.
Principals in `operator_principal_arns` can assume both roles. When the list is
empty, the roles trust the account root, so any principal in the account that
has `sts:AssumeRole` permission can assume them.

### Commands (prepared, not executed)

```bash
# 1. Provision (creates billable resources).
cd infra
cp terraform.tfvars.example terraform.tfvars   # set region and operator_principal_arns
terraform init
terraform plan -out=demo.tfplan
terraform apply demo.tfplan
eval "$(terraform output -raw env_exports)"    # AWS_REGION, RUNBOOK_DATA_BUCKET, ...
cd ..

# 2. Add two AWS CLI profiles that assume the roles (~/.aws/config).
#    [profile incident-pipeline]
#    role_arn = <terraform -chdir=infra output -raw pipeline_role_arn>
#    source_profile = <your profile>
#    [profile incident-assistant]
#    role_arn = <terraform -chdir=infra output -raw assistant_role_arn>
#    source_profile = <your profile>

# 3. Load and build as the pipeline role (Python 3.11 to 3.13 for dbt).
python3 -m venv .venv && .venv/bin/pip install -r requirements-aws.txt
source .venv/bin/activate
AWS_PROFILE=incident-pipeline python pipeline.py generate        # 14 days ending yesterday
AWS_PROFILE=incident-pipeline python pipeline.py load --backend aws --run-dbt

# 4. Ask as the read-only role.
AWS_PROFILE=incident-assistant python runbook.py incidents --warehouse athena
```

`load --backend aws` prints the S3 destination of each partition and the row
and distinct `event_id` counts per partition from Athena. `--run-dbt` runs
`dbt build --project-dir dbt --profiles-dir dbt` with the same environment.

Repeat the three scenarios on AWS, or run them all with
`make aws-smoke` ([scripts/aws_smoke_test.sh](scripts/aws_smoke_test.sh)):

```bash
DAY="$(date -u -v-1d +%F)"   # Linux: date -u -d yesterday +%F

# Rerun: partition counts must not change.
AWS_PROFILE=incident-pipeline python pipeline.py load --backend aws --start "$DAY" --end "$DAY"

# Quality failure: load a faulty copy of yesterday's batch, then run dbt (tests fail).
python pipeline.py generate --inject-faults --landing .warehouse/faulty --start "$DAY" --end "$DAY"
AWS_PROFILE=incident-pipeline python pipeline.py load --backend aws --landing .warehouse/faulty \
  --start "$DAY" --end "$DAY" --run-dbt

# Reprocess: reload clean data for the range and run dbt again.
AWS_PROFILE=incident-pipeline python pipeline.py reprocess --backend aws \
  --start "$DAY" --end "$DAY" --run-dbt
```

### Remove everything

```bash
terraform -chdir=infra destroy
```

`force_destroy` is on by default, so both buckets are emptied (including object
versions and the dbt tables' data) and the workgroups' query history is
deleted. dbt creates its views and tables in the Glue databases; Terraform
deletes those databases and the tables in them. Delete `infra/terraform.tfstate*`
locally afterward. Those files are gitignored.

## Emulator run

`make emulator-test` ([scripts/emulator_test.sh](scripts/emulator_test.sh))
starts [moto](https://github.com/getmoto/moto) in Docker with a throwaway TLS
certificate, points every AWS endpoint at it, and uses dummy credentials, so no
request can reach a real account. It copies `infra/`, adds one override file
with the emulator endpoints, and then:

1. Runs `terraform apply` (23 resources) and a second plan that must show no
   changes.
2. Reads the resources back through the Glue, Athena, S3 and IAM APIs: the raw
   table columns match `schema/incident_events.json`, partition projection,
   the enforced 100 MiB scan ceiling, engine version 3, SSE-S3, blocked public
   access, versioning, lifecycle rules, and roles with one policy each and no
   IAM users.
3. Loads 14 partitions with `pipeline.py load --backend aws`, adds a stray file
   to one partition, and reloads it: same key, same rows, a new object version,
   the stray file removed, and the previous version kept for rollback.
4. Seeds Athena results from the local demo warehouse and runs
   `runbook.py incidents --warehouse athena`: the answer cites
   `athena:incident_analytics.incidents_validated`, recommends the same runbook
   as local mode, and runs two read-only queries in the `incident-assistant`
   workgroup.
5. Runs `terraform destroy` and checks that no bucket, database or role is left.

The emulator is not AWS. These gaps are handled in the script and listed in its
header:

| Emulator limit | Effect on the run |
| --- | --- |
| Moto does not set the `aws:SecureTransport` and `s3:TlsVersion` condition keys, so the TLS-only bucket statements deny every request | The override turns off only those two statements. The run confirmed that they are attached and enforced |
| Moto does not execute SQL | Athena results are seeded. Query semantics and `dbt build` are covered by levels 1 and 2 and need level 5 |
| Moto does not enforce IAM policies by default | Least privilege is covered by `terraform test` (level 3) and needs level 5 |
| Moto does not return bucket tags read through S3 Control (AWS provider 6.x) | The drift check ignores tag-only changes on S3 buckets |
| Moto fails to delete a key with a delete marker after versioning is suspended | The script removes delete markers before `destroy`. `force_destroy` still empties every partition |

## Test coverage

| What | Command | Where it ran |
| --- | --- | --- |
| Original assistant (retrieval, abstention, Ollama mocks) | `python3 -m unittest tests.test_runbook` | Local and CI |
| Generator determinism, schema, late events, fault sample | `python3 -m unittest tests.test_events` | Local and CI |
| Same batch twice keeps counts, late event incorporated, each fault triggers its check, freshness, range reprocess, dbt parity (file level) | `python3 -m unittest tests.test_pipeline` | Local and CI (SQLite) |
| Assistant answers, citations, abstention, insufficient evidence, read-only connection | `python3 -m unittest tests.test_incident_query` | Local and CI (SQLite) |
| S3 and Athena request contract: partition key, overwrite and cleanup, typed and escaped execution parameters, workgroup, result types, failure and timeout handling | `python3 -m unittest tests.test_aws_contract` | Local and CI with `boto3` and **botocore stubs** |
| dbt graph: every check gates `incidents_validated`, `store_failures`, target databases | `dbt parse` then `python3 -m unittest tests.test_dbt_graph` | Local and CI, no AWS connection |
| Retrieval evaluation (15 questions) | `python3 runbook.py evaluate` | Local and CI |
| End-to-end offline scenario | `python3 pipeline.py demo` | Local and CI |
| Terraform | `fmt -check`, `init -backend=false`, `validate`, `terraform test` (mocked provider, 5 runs), `tflint` | Local and CI |
| Terraform apply, drift, destroy; resources through the AWS APIs; S3 loader; Athena assistant path | `make emulator-test` (43 checks) | Local and CI, **moto** emulator over TLS |

The contract tests check request shape, and the emulator run checks that the
AWS APIs accept the Terraform configuration and the loader. Neither proves
Athena SQL, dbt-athena or IAM behavior. These steps need an AWS account and
have **not** been run:

- `terraform apply` and `destroy` with real credentials
- Athena partition counts after a rerun, on real data
- `dbt build` on Athena, including failing tests that skip `incidents_validated`
- `runbook.py incidents --warehouse athena` with the reader role, on real data
- The IAM policies against real dbt-athena calls (they may need a missing action)

## Optional local generation (Ollama)

Start a local [Ollama](https://ollama.com/) server on port 11434 and download a
model that supports structured output:

```bash
ollama pull qwen2.5:3b
python3 runbook.py ask "What should I check for intermittent CoreDNS SERVFAIL?" --model qwen2.5:3b
python3 runbook.py incidents --as-of 2026-11-17T06:00:00Z --model qwen2.5:3b
```

SQLite FTS5 ranks candidates with BM25, and a keyword match is required for
eligibility. Without `--model`, the answer is extractive. With `--model`, the
app sends the question and the retrieved sources to the local endpoint. For
`incidents`, the sources are the query result and the matched runbooks. The
model only summarizes: it never writes SQL and never triggers actions. The app
checks that every cited ID was supplied. `incidents` also requires the data
citation. On any failure it falls back to the extractive answer. Citation checks
prove provenance, not factual consistency.

## Evaluation and cost

The retrieval evaluation has 12 answerable and 3 out-of-scope questions. It
reports top-1 accuracy, recall@2, abstention on out-of-scope inputs and p95
retrieval time. The questions are curated and synthetic, so this is a smoke
test. It does not measure generated answer quality or generalization to real
incidents.

Local mode makes no paid API calls. In AWS mode, both Athena workgroups enforce
a 100 MiB per-query scan ceiling that clients cannot override, and the runner
reports `DataScannedInBytes`. Every resource carries the tags
`app=runbook-assistant` and `data=synthetic` for cost allocation. Query results
expire after 7 days.

## Architecture decisions

- **One object per partition at a fixed key.** S3 has no partition overwrite, but
  `PutObject` replaces an object atomically, so readers see the old batch or the
  new one, never a mix. Reruns cannot duplicate rows. The loader then deletes any
  other object under the partition prefix. Deduplication by `event_id` happens
  in dbt, so a late or redelivered event in a later partition is still counted
  once. The trade-off: a producer must resend a full day to correct one event.
- **Partition projection instead of a crawler.** Athena computes partition
  locations from the `batch_date` range, so a new partition is queryable as soon
  as its object exists, with no Glue crawler or `MSCK REPAIR TABLE` step.
- **Lenient raw table, strict tests.** Raw timestamps are strings and are typed
  with `try(from_iso8601_timestamp(...))` in a view. A bad record is reported
  with its `event_id` and `batch_date` instead of breaking queries on the table.
- **Tests gate the published table.** Every singular test reads a model upstream
  of `incidents_validated`, and `dbt build` skips downstream models when a test
  fails. Consumers get stale but correct data plus a warning, never partial
  data. `ha: true` swaps the new snapshot in through a new S3 location, so the
  table never disappears during a rebuild.
- **Separate exact redeliveries from key conflicts.** At-least-once delivery
  produces identical duplicates, which staging collapses. A reused `event_id`
  with a different payload is a producer bug, so it fails a check.
- **Local SQLite mirror plus contract tests.** CI proves the logic offline. Parity
  tests keep check names, thresholds and accepted values equal between Python
  and dbt, and a graph test reads dbt's manifest. The cost is two SQL dialects
  to maintain. A disposable AWS account would be the next step for full parity.
- **No model-generated SQL.** Questions map to a reviewed query catalog. Athena
  execution parameters are substituted as literals, so values are validated by
  type and quotes are escaped before they are sent. The reader role reaches one
  table through one workgroup with a scan ceiling.
- **Registry modules over raw resources.** `terraform-aws-modules` provide tested
  defaults for buckets and roles. Glue and Athena have no official module, so a
  small local module holds those resources. IAM policies are built with
  `jsonencode` so `terraform test` can assert on them before apply.
- **Full rebuild of the validated table.** It is cheap at demo size and simple to
  reason about. At scale, it would become an incremental Iceberg table that
  rebuilds only the partitions touched by recent batches, and the checks would
  scan only recent partitions.
- **Not yet built.** dbt runs from the CLI, not from a scheduler such as Amazon
  MWAA, Step Functions or EventBridge Scheduler. There is no remote Terraform
  state and no CI deploy job with GitHub OIDC. Each would be a follow-up for a
  production setup.
