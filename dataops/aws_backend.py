"""AWS path: S3 partition loads and read-only Athena queries.

Requires ``pip install -r requirements-aws.txt`` and AWS credentials for the
pipeline or reader role (see README "AWS mode"). Nothing in this module runs
during the offline demo; tests/test_aws_contract.py exercises it with botocore
stubs that validate every request against the AWS service models.
"""
from datetime import datetime, timezone
import hashlib
import json
import re
import time

from dataops import events

RAW_DATABASE = "incident_raw"
RAW_TABLE = "incident_events"
ANALYTICS_DATABASE = "incident_analytics"
VALIDATED_TABLE = "incidents_validated"
RAW_PREFIX = "raw/incident_events"
OBJECT_NAME = "events.jsonl"
DATA_CATALOG = "AwsDataCatalog"
PIPELINE_WORKGROUP = "incident-pipeline"
ASSISTANT_WORKGROUP = "incident-assistant"
DEFAULT_REGION = "us-east-1"
# The Athena workgroups enforce this scan ceiling (bytes_scanned_cutoff_per_query
# in infra/). Clients cannot override it because the workgroup configuration is
# enforced.
MAX_BYTES_SCANNED = 100 * 1024 * 1024
POLL_SECONDS = 1.0
QUERY_TIMEOUT_SECONDS = 300
TERMINAL_STATES = ("SUCCEEDED", "FAILED", "CANCELLED")
READ_ONLY = re.compile(r"^\s*(SELECT|WITH)\b", re.IGNORECASE)
INTEGER_TYPES = {"tinyint", "smallint", "integer", "int", "bigint"}
FLOAT_TYPES = {"real", "float", "double", "decimal"}


def boto3_module():
    try:
        import boto3
    except ImportError as error:  # pragma: no cover - depends on optional package
        raise SystemExit("boto3 is not installed. Run: pip install -r requirements-aws.txt") from error
    return boto3


def make_clients(region=None):
    """Return (s3, athena) clients from the default credential chain."""
    session = boto3_module().Session(region_name=region or DEFAULT_REGION)
    return session.client("s3"), session.client("athena")


def raw_table_id(database=RAW_DATABASE, table=RAW_TABLE):
    return f"{database}.{table}"


def validated_table_id(database=ANALYTICS_DATABASE, table=VALIDATED_TABLE):
    return f"{database}.{table}"


def partition_prefix(batch_date):
    return f"{RAW_PREFIX}/batch_date={events.parse_date(batch_date).isoformat()}/"


def partition_key(batch_date):
    return partition_prefix(batch_date) + OBJECT_NAME


def serialize(rows, ingested_at=None):
    """Return the JSONL body for one partition.

    ``batch_date`` is not written into the rows: Athena reads it from the S3 path
    (Hive-style partition plus partition projection). ``event_ts`` is normalized
    to ``YYYY-MM-DDTHH:MM:SSZ``, and an unparseable value raises ValueError, the
    same behavior as the local loader.
    """
    from dataops.local_warehouse import to_utc

    ingested = events.format_ts(to_utc(ingested_at))
    lines = []
    for row in rows:
        payload = {key: value for key, value in row.items() if key != "batch_date"}
        if payload.get("event_ts") is not None:
            payload["event_ts"] = events.format_ts(to_utc(payload["event_ts"]))
        payload["ingested_at"] = ingested
        lines.append(json.dumps(payload, sort_keys=True, ensure_ascii=False))
    return ("\n".join(lines) + "\n").encode() if lines else b""


def load_batch(s3, bucket, batch_date, rows, ingested_at=None):
    """Replace exactly one batch_date partition in S3 (idempotent, no DML).

    Every batch is written to the same object key, and PutObject replaces an
    object atomically, so a reload overwrites the partition instead of adding a
    second file. Any other object under the partition prefix (for example, a
    file copied in by hand) is deleted afterward, so the partition holds one
    batch only. Late events land in their delivery partition and reach
    incidents_validated through dbt, which deduplicates by event_id.
    """
    batch_date = events.parse_date(batch_date)
    body = serialize(rows, ingested_at)
    key = partition_key(batch_date)
    digest = hashlib.sha256(body).hexdigest()
    response = s3.put_object(
        Bucket=bucket,
        Key=key,
        Body=body,
        ContentType="application/x-ndjson",
        Metadata={"rows": str(len(rows)), "sha256": digest, "batch-date": batch_date.isoformat()},
    )
    stale = []
    paginator = s3.get_paginator("list_objects_v2")
    for page in paginator.paginate(Bucket=bucket, Prefix=partition_prefix(batch_date)):
        stale += [item["Key"] for item in page.get("Contents", []) if item["Key"] != key]
    for start in range(0, len(stale), 1000):
        s3.delete_objects(
            Bucket=bucket,
            Delete={"Objects": [{"Key": item} for item in stale[start:start + 1000]], "Quiet": True},
        )
    return {
        "batch_date": batch_date.isoformat(),
        "rows_loaded": len(rows),
        "destination": f"s3://{bucket}/{key}",
        "sha256": digest,
        "version_id": response.get("VersionId"),
        "stale_objects_removed": len(stale),
    }


def athena_literal(kind, value):
    """Render one typed query parameter as an Athena execution parameter.

    Athena substitutes execution parameters into the statement as literals, so
    values are validated by type and string quotes are escaped here. Only
    values from parsed questions reach this function, never model output.
    """
    from dataops.local_warehouse import to_utc

    if kind == "STRING":
        return "'" + str(value).replace("'", "''") + "'"
    if kind == "TIMESTAMP":
        return f"'{events.format_ts(to_utc(value))}'"
    if kind == "DATE":
        return f"'{events.parse_date(value).isoformat()}'"
    raise ValueError(f"Unsupported parameter type: {kind}")


def _convert(value, column_type):
    if value is None:
        return None
    column_type = column_type.split("(")[0].lower()
    if column_type in INTEGER_TYPES:
        return int(value)
    if column_type in FLOAT_TYPES:
        return float(value)
    if column_type == "boolean":
        return value == "true"
    if column_type == "timestamp":
        text = value.replace("T", " ").rstrip("Z")
        parsed = datetime.fromisoformat(text).replace(tzinfo=timezone.utc)
        return events.format_ts(parsed.replace(microsecond=0))
    return value


def run_query(athena, sql, parameters=(), workgroup=ASSISTANT_WORKGROUP, database=ANALYTICS_DATABASE,
              poll_seconds=POLL_SECONDS, timeout_seconds=QUERY_TIMEOUT_SECONDS):
    """Run one read-only statement and return its rows and scan statistics.

    ``sql`` must come from dataops.incident_query.QUERY_CATALOG or this module.
    ``parameters`` are already-rendered literals from athena_literal, in the
    order of the ``?`` placeholders.
    """
    if not READ_ONLY.match(sql):
        raise ValueError("Only read-only SELECT statements are allowed")
    request = {
        "QueryString": sql,
        "QueryExecutionContext": {"Catalog": DATA_CATALOG, "Database": database},
        "WorkGroup": workgroup,
    }
    if parameters:
        request["ExecutionParameters"] = list(parameters)
    query_id = athena.start_query_execution(**request)["QueryExecutionId"]

    deadline = time.monotonic() + timeout_seconds
    while True:
        execution = athena.get_query_execution(QueryExecutionId=query_id)["QueryExecution"]
        state = execution["Status"]["State"]
        if state in TERMINAL_STATES:
            break
        if time.monotonic() >= deadline:
            athena.stop_query_execution(QueryExecutionId=query_id)
            raise TimeoutError(f"Athena query {query_id} did not finish in {timeout_seconds}s")
        time.sleep(poll_seconds)
    if state != "SUCCEEDED":
        reason = execution["Status"].get("StateChangeReason", "no reason given")
        raise RuntimeError(f"Athena query {query_id} {state}: {reason}")

    rows, columns = [], None
    paginator = athena.get_paginator("get_query_results")
    for page in paginator.paginate(QueryExecutionId=query_id):
        result = page["ResultSet"]
        data = result.get("Rows", [])
        if columns is None:
            columns = [(item["Name"], item["Type"]) for item in result["ResultSetMetadata"]["ColumnInfo"]]
            data = data[1:]  # The first row of a SELECT result is the header.
        for row in data:
            cells = [cell.get("VarCharValue") for cell in row["Data"]]
            rows.append({name: _convert(value, kind) for (name, kind), value in zip(columns, cells)})
    statistics = execution.get("Statistics", {})
    return {
        "query_execution_id": query_id,
        "rows": rows,
        "data_scanned_bytes": statistics.get("DataScannedInBytes"),
    }


def partition_counts(athena, start, end, workgroup=PIPELINE_WORKGROUP, **options):
    """Row and distinct-key counts per partition, used to verify reprocessing."""
    sql = f"""
        SELECT CAST(batch_date AS varchar) AS batch_date,
               COUNT(*) AS "rows",
               COUNT(DISTINCT event_id) AS distinct_event_ids
        FROM {raw_table_id()}
        WHERE batch_date BETWEEN CAST(? AS date) AND CAST(? AS date)
        GROUP BY batch_date
        ORDER BY batch_date
    """
    result = run_query(
        athena, sql, [athena_literal("DATE", start), athena_literal("DATE", end)],
        workgroup=workgroup, database=RAW_DATABASE, **options,
    )
    return result["rows"]
