"""Checks against the AWS API emulator after `terraform apply` (see emulator_test.sh).

Run only by scripts/emulator_test.sh. It expects AWS_ENDPOINT_URL to point at a
moto server, AWS_CA_BUNDLE to trust its certificate, and the Terraform outputs
as JSON in the first argument. It verifies what Terraform created through the
AWS APIs (Glue, Athena, S3, IAM), then runs the real loader and the Athena
assistant path over HTTP. Moto does not execute SQL, so Athena results for the
assistant are seeded from the local demo warehouse; the check proves request
and response handling, not query semantics.
"""
import json
import os
from pathlib import Path
import ssl
import subprocess
import sys
import urllib.request

import boto3

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import runbook  # noqa: E402
from dataops import aws_backend, events, incident_query  # noqa: E402

AS_OF = "2026-11-17T06:00:00Z"
START, END = "2026-11-03", "2026-11-16"
DEMO_DB = ROOT / ".warehouse" / "demo" / "incidents.db"
MIB = 1024 * 1024
failures = []


def check(condition, message):
    print(("ok   " if condition else "FAIL ") + message)
    if not condition:
        failures.append(message)


def run(*args, env=None):
    completed = subprocess.run(
        [sys.executable, *args], cwd=ROOT, env=env, check=True, capture_output=True, text=True,
    )
    return json.loads(completed.stdout)


def check_catalog(glue, athena):
    databases = {item["Name"] for item in glue.get_databases()["DatabaseList"]}
    check({"incident_raw", "incident_analytics", "incident_assertions"} <= databases,
          "Glue databases incident_raw, incident_analytics, incident_assertions exist")

    table = glue.get_table(DatabaseName="incident_raw", Name="incident_events")["Table"]
    schema = json.loads((ROOT / "schema" / "incident_events.json").read_text())
    expected = [field["name"] for field in schema if field["name"] != "batch_date"]
    columns = [column["Name"] for column in table["StorageDescriptor"]["Columns"]]
    check(columns == expected, "raw table columns follow schema/incident_events.json")
    check([key["Name"] for key in table["PartitionKeys"]] == ["batch_date"],
          "raw table is partitioned by batch_date")
    parameters = table["Parameters"]
    check(parameters.get("projection.enabled") == "true"
          and parameters.get("projection.batch_date.type") == "date"
          and parameters.get("projection.batch_date.range", "").endswith(",NOW"),
          "partition projection on batch_date up to NOW")
    check(parameters.get("storage.location.template", "").endswith(
        "/raw/incident_events/batch_date=${batch_date}/"), "projection location template")
    check(table["StorageDescriptor"]["SerdeInfo"]["SerializationLibrary"]
          == "org.openx.data.jsonserde.JsonSerDe", "raw table reads JSON lines")

    for name, prefix in (("incident-pipeline", "pipeline/"), ("incident-assistant", "assistant/")):
        config = athena.get_work_group(WorkGroup=name)["WorkGroup"]["Configuration"]
        check(config["EnforceWorkGroupConfiguration"], f"{name}: configuration enforced")
        check(config["BytesScannedCutoffPerQuery"] == 100 * MIB, f"{name}: 100 MiB scan ceiling")
        check(config["EngineVersion"]["SelectedEngineVersion"] == "Athena engine version 3",
              f"{name}: engine version 3")
        result = config["ResultConfiguration"]
        check(result["OutputLocation"].endswith(f"/{prefix}")
              and result["EncryptionConfiguration"]["EncryptionOption"] == "SSE_S3",
              f"{name}: SSE-S3 results under {prefix}")


def check_storage(s3, outputs):
    for bucket in (outputs["data_bucket"], outputs["athena_results_bucket"]):
        block = s3.get_public_access_block(Bucket=bucket)["PublicAccessBlockConfiguration"]
        check(all(block.values()), f"{bucket}: public access blocked")
        rules = s3.get_bucket_encryption(Bucket=bucket)["ServerSideEncryptionConfiguration"]["Rules"]
        check(rules[0]["ApplyServerSideEncryptionByDefault"]["SSEAlgorithm"] == "AES256",
              f"{bucket}: SSE-S3 by default")
        ownership = s3.get_bucket_ownership_controls(Bucket=bucket)["OwnershipControls"]["Rules"]
        check(ownership[0]["ObjectOwnership"] == "BucketOwnerEnforced", f"{bucket}: ACLs disabled")
        lifecycle = s3.get_bucket_lifecycle_configuration(Bucket=bucket)["Rules"]
        check(len(lifecycle) == 1 and lifecycle[0]["Status"] == "Enabled", f"{bucket}: lifecycle rule")
    versioning = s3.get_bucket_versioning(Bucket=outputs["data_bucket"])
    check(versioning.get("Status") == "Enabled", "data bucket is versioned")


def check_identity(iam, outputs):
    for output, policy in (("pipeline_role_arn", "incident-pipeline"),
                           ("assistant_role_arn", "incident-assistant-reader")):
        name = outputs[output].rsplit("/", 1)[1]
        role = iam.get_role(RoleName=name)["Role"]
        trust = role["AssumeRolePolicyDocument"]
        if isinstance(trust, str):
            trust = json.loads(trust)
        actions = trust["Statement"][0]["Action"]
        check("sts:AssumeRole" in actions, f"{name}: operators can assume the role")
        attached = [item["PolicyName"] for item in
                    iam.list_attached_role_policies(RoleName=name)["AttachedPolicies"]]
        check(attached == [policy], f"{name}: only {policy} attached")
    check(not iam.list_users()["Users"], "no IAM users or access keys created")


def check_loads(s3, bucket, landing, env):
    first = run("pipeline.py", "load", "--backend", "aws", "--landing", str(landing),
                "--start", START, "--end", END, env=env)
    loads = first["loads"]
    check(len(loads) == 14 and all(item["version_id"] for item in loads),
          "14 partitions loaded, each a new object version")

    keys = [item["Key"] for page in s3.get_paginator("list_objects_v2").paginate(
        Bucket=bucket, Prefix=aws_backend.RAW_PREFIX + "/") for item in page.get("Contents", [])]
    expected = [aws_backend.partition_key(day) for day in events.date_range(START, END)]
    check(sorted(keys) == sorted(expected), "one events.jsonl object per partition, Hive-style keys")

    key = aws_backend.partition_key(END)
    body = s3.get_object(Bucket=bucket, Key=key)["Body"].read().decode()
    rows = [json.loads(line) for line in body.splitlines()]
    check(len(rows) == loads[-1]["rows_loaded"] and all("batch_date" not in row for row in rows),
          "object body is JSONL without batch_date (read from the path)")

    # A stray file in the partition must be removed by the next load.
    stray = aws_backend.partition_prefix(END) + "manual-copy.jsonl"
    s3.put_object(Bucket=bucket, Key=stray, Body=body.encode())
    again = run("pipeline.py", "load", "--backend", "aws", "--landing", str(landing),
                "--start", END, "--end", END, env=env)["loads"][0]
    reloaded = [json.loads(line) for line in
                s3.get_object(Bucket=bucket, Key=key)["Body"].read().decode().splitlines()]

    def strip(items):
        return [{name: value for name, value in item.items() if name != "ingested_at"} for item in items]

    check(again["destination"] == loads[-1]["destination"] and strip(reloaded) == strip(rows),
          "rerun writes the same key with the same rows (only ingested_at changes)")
    check(again["version_id"] != loads[-1]["version_id"], "rerun creates a new object version")
    check(again["stale_objects_removed"] == 1, "rerun removes the stray object")
    remaining = s3.list_objects_v2(Bucket=bucket, Prefix=aws_backend.partition_prefix(END))
    check([item["Key"] for item in remaining["Contents"]] == [key], "partition holds one object again")
    versions = s3.list_object_versions(Bucket=bucket, Prefix=key).get("Versions", [])
    check(len(versions) == 2, "previous partition version kept for rollback")


class RecordingRunner(incident_query.LocalRunner):
    """Local runner that keeps the rows of each query, in call order."""

    def __init__(self, db_path):
        super().__init__(db_path)
        self.calls = []

    def fetch(self, query_id, parameters):
        rows = super().fetch(query_id, parameters)
        self.calls.append(rows)
        return rows

    def last_quality_run(self):
        return None  # Athena mode has no quality-run table.


def athena_result(rows, types):
    """Render rows the way Athena GetQueryResults returns them (header first)."""
    def cell(value, kind):
        if value is None:
            return {}
        if kind == "timestamp":
            value = str(value).replace("T", " ").rstrip("Z") + ".000"
        return {"VarCharValue": str(value)}

    names = list(types)
    return {
        "rows": [{"Data": [{"VarCharValue": name} for name in names]}]
        + [{"Data": [cell(row[name], types[name]) for name in names]} for row in rows],
        "column_info": [
            {"CatalogName": "hive", "SchemaName": "", "TableName": "", "Name": name, "Label": name,
             "Type": types[name], "Precision": 0, "Scale": 0, "Nullable": "UNKNOWN",
             "CaseSensitive": False}
            for name in names
        ],
    }


def check_assistant(athena, env):
    index = runbook.build_index(runbook.load_data("runbooks.json"))
    local = RecordingRunner(DEMO_DB)
    try:
        expected = incident_query.answer(
            runbook.DEMO_QUESTION, local, lambda text: runbook.retrieve(index, text), as_of=AS_OF,
        )
    finally:
        local.close()
    top, snapshot = local.calls
    seed = {
        "account_id": "123456789012",
        "region": env["AWS_REGION"],
        "results": [
            athena_result(top, {"incident_id": "varchar", "service": "varchar", "summary": "varchar",
                                "status": "varchar", "opened_at": "timestamp"}),
            athena_result(snapshot, {"incidents": "bigint", "validated_at": "timestamp",
                                     "latest_event_ts": "timestamp"}),
        ],
    }
    request = urllib.request.Request(
        env["AWS_ENDPOINT_URL"] + "/moto-api/static/athena/query-results",
        data=json.dumps(seed).encode(), headers={"Content-Type": "application/json"}, method="POST",
    )
    context = ssl.create_default_context(cafile=env.get("AWS_CA_BUNDLE"))
    urllib.request.urlopen(request, context=context).read()

    started = {item for page in athena.get_paginator("list_query_executions").paginate(
        WorkGroup="incident-assistant") for item in page["QueryExecutionIds"]}
    response = run("runbook.py", "incidents", "--warehouse", "athena", "--as-of", AS_OF, env=env)
    check(response["citations"][0]
          == "athena:incident_analytics.incidents_validated#top_services_by_severity_v1",
          "assistant cites the Athena table and query ID")
    check(response["citations"][1:] == expected["citations"][1:] and response["mode"] == expected["mode"],
          f"assistant recommends the same runbook as local mode ({expected['citations'][1:]})")
    check(response["evidence"]["incidents_by_service"] == expected["evidence"]["incidents_by_service"],
          "Athena rows parsed to the same counts as local mode")

    new = [athena.get_query_execution(QueryExecutionId=query_id)["QueryExecution"]
           for page in athena.get_paginator("list_query_executions").paginate(WorkGroup="incident-assistant")
           for query_id in page["QueryExecutionIds"] if query_id not in started]
    check(len(new) == 2 and all(item["WorkGroup"] == "incident-assistant" for item in new),
          "assistant ran two queries in the incident-assistant workgroup")
    check(all(item["Query"].lstrip().upper().startswith("SELECT") for item in new),
          "assistant queries are read-only")


def main():
    outputs = {key: value["value"] for key, value in json.loads(Path(sys.argv[1]).read_text()).items()}
    landing = Path(sys.argv[2])
    env = dict(os.environ, RUNBOOK_DATA_BUCKET=outputs["data_bucket"])
    session = boto3.Session(region_name=env["AWS_REGION"])
    glue, athena = session.client("glue"), session.client("athena")
    s3, iam = session.client("s3"), session.client("iam")

    print("\n== Catalog and workgroups")
    check_catalog(glue, athena)
    print("\n== Buckets")
    check_storage(s3, outputs)
    print("\n== Roles")
    check_identity(iam, outputs)
    print("\n== Loader (S3 partition overwrite)")
    check_loads(s3, outputs["data_bucket"], landing, env)
    print("\n== Assistant (Athena request and response handling)")
    check_assistant(athena, env)

    print(f"\n{len(failures)} failed check(s)" if failures else "\nAll emulator checks passed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
