"""Contract tests for the AWS path with botocore stubs.

These tests build real boto3 clients, but every call is answered by a botocore
Stubber, which also validates each request against the AWS service model. They
prove request shape (partition key, overwrite, execution parameters, workgroup,
result parsing), not S3 or Athena behavior. See README "Test coverage".
"""
import json
import unittest
from unittest.mock import MagicMock

from dataops import events, incident_query

try:
    import boto3
    from botocore.stub import ANY, Stubber
    HAS_BOTO3 = True
except ImportError:
    HAS_BOTO3 = False

BUCKET = "runbook-assistant-data-111122223333-us-east-1"
KEY = "raw/incident_events/batch_date=2026-11-16/events.jsonl"
PREFIX = "raw/incident_events/batch_date=2026-11-16/"


class OfflineGuardTest(unittest.TestCase):
    """Guards that need no AWS packages."""

    def test_runner_rejects_injected_table_ids(self):
        for table_id in (
            "incident_analytics.incidents_validated; DROP TABLE x",
            "incidents_validated",
            "db.t WHERE 1=1",
            "Incident_Analytics.incidents_validated",
            '"db"."t"',
        ):
            with self.assertRaises(ValueError):
                incident_query.AthenaRunner(MagicMock(), table_id, "incident-assistant")

    def test_catalog_queries_are_select_only_and_ordered(self):
        for query in incident_query.QUERY_CATALOG.values():
            for dialect in ("sqlite", "athena"):
                self.assertTrue(query[dialect].lstrip().upper().startswith("SELECT"))
            self.assertEqual(query["athena"].count("?"), len(query["athena_parameters"]))


@unittest.skipUnless(HAS_BOTO3, "pip install -r requirements-aws.txt to run AWS contract tests")
class S3LoadContractTest(unittest.TestCase):
    def setUp(self):
        from dataops import aws_backend

        self.backend = aws_backend
        self.s3 = boto3.client(
            "s3", region_name="us-east-1",
            aws_access_key_id="testing", aws_secret_access_key="testing",
        )
        self.stub = self.enterContext(Stubber(self.s3))
        self.rows = events.generate_batch("2026-11-16")

    def expect_load(self, existing_keys=(KEY,), stale=()):
        self.stub.add_response(
            "put_object", {"ETag": '"etag"', "VersionId": "v2"},
            {
                "Bucket": BUCKET, "Key": KEY, "Body": ANY,
                "ContentType": "application/x-ndjson", "Metadata": ANY,
            },
        )
        self.stub.add_response(
            "list_objects_v2",
            {
                "IsTruncated": False, "KeyCount": len(existing_keys),
                "Contents": [{"Key": key} for key in existing_keys],
            },
            {"Bucket": BUCKET, "Prefix": PREFIX},
        )
        if stale:
            self.stub.add_response(
                "delete_objects", {"Deleted": [{"Key": key} for key in stale]},
                {"Bucket": BUCKET, "Delete": {"Objects": [{"Key": key} for key in stale], "Quiet": True}},
            )

    def test_load_overwrites_one_partition_object(self):
        self.expect_load()
        result = self.backend.load_batch(
            self.s3, BUCKET, "2026-11-16", self.rows, ingested_at="2026-11-17T06:00:00Z"
        )
        self.stub.assert_no_pending_responses()
        self.assertEqual(result["destination"], f"s3://{BUCKET}/{KEY}")
        self.assertEqual(result["rows_loaded"], len(self.rows))
        self.assertEqual(result["version_id"], "v2")
        self.assertEqual(result["stale_objects_removed"], 0)

    def test_reloading_targets_the_same_key(self):
        for _ in range(2):
            self.expect_load()
            self.backend.load_batch(self.s3, BUCKET, "2026-11-16", self.rows)
        self.stub.assert_no_pending_responses()

    def test_other_objects_in_the_partition_are_removed(self):
        stray = PREFIX + "copied-by-hand.jsonl"
        self.expect_load(existing_keys=(KEY, stray), stale=(stray,))
        result = self.backend.load_batch(self.s3, BUCKET, "2026-11-16", self.rows)
        self.stub.assert_no_pending_responses()
        self.assertEqual(result["stale_objects_removed"], 1)

    def test_body_is_jsonl_without_batch_date(self):
        body = self.backend.serialize(self.rows, ingested_at="2026-11-17T06:00:00Z").decode()
        lines = [json.loads(line) for line in body.splitlines()]
        self.assertEqual(len(lines), len(self.rows))
        self.assertTrue(all("batch_date" not in line for line in lines))
        self.assertTrue(all(line["ingested_at"] == "2026-11-17T06:00:00Z" for line in lines))
        self.assertTrue(all(line["event_ts"].endswith("Z") for line in lines))
        self.assertEqual(
            set(lines[0]), {field["name"] for field in events.load_schema()} - {"batch_date"}
        )

    def test_unparseable_timestamp_is_rejected_before_upload(self):
        bad = dict(self.rows[0], event_ts="not-a-time")
        with self.assertRaises(ValueError):
            self.backend.load_batch(self.s3, BUCKET, "2026-11-16", [bad])
        self.stub.assert_no_pending_responses()


@unittest.skipUnless(HAS_BOTO3, "pip install -r requirements-aws.txt to run AWS contract tests")
class AthenaQueryContractTest(unittest.TestCase):
    def setUp(self):
        from dataops import aws_backend

        self.backend = aws_backend
        self.athena = boto3.client(
            "athena", region_name="us-east-1",
            aws_access_key_id="testing", aws_secret_access_key="testing",
        )
        self.stub = self.enterContext(Stubber(self.athena))

    def expect_query(self, parameters, columns, rows, workgroup="incident-assistant",
                     database="incident_analytics", state="SUCCEEDED"):
        request = {
            "QueryString": ANY,
            "QueryExecutionContext": {"Catalog": "AwsDataCatalog", "Database": database},
            "WorkGroup": workgroup,
        }
        if parameters:
            request["ExecutionParameters"] = parameters
        self.stub.add_response("start_query_execution", {"QueryExecutionId": "q-1"}, request)
        self.stub.add_response(
            "get_query_execution",
            {"QueryExecution": {"Status": {"State": "RUNNING"}}}, {"QueryExecutionId": "q-1"},
        )
        status = {"State": state}
        if state != "SUCCEEDED":
            status["StateChangeReason"] = "TABLE_NOT_FOUND"
        self.stub.add_response(
            "get_query_execution",
            {"QueryExecution": {"Status": status, "Statistics": {"DataScannedInBytes": 2048}}},
            {"QueryExecutionId": "q-1"},
        )
        if state != "SUCCEEDED":
            return
        header = {"Data": [{"VarCharValue": name} for name, _ in columns]}
        data = [
            {"Data": [{} if value is None else {"VarCharValue": value} for value in row]}
            for row in rows
        ]
        self.stub.add_response(
            "get_query_results",
            {
                "ResultSet": {
                    "Rows": [header, *data],
                    "ResultSetMetadata": {
                        "ColumnInfo": [{"Name": name, "Type": kind} for name, kind in columns]
                    },
                }
            },
            {"QueryExecutionId": "q-1"},
        )

    def test_assistant_query_is_parameterized_in_its_workgroup(self):
        self.expect_query(
            ["'critical'", "'2026-11-10T06:00:00Z'", "'2026-11-17T06:00:00Z'"],
            [("incident_id", "varchar"), ("service", "varchar"), ("summary", "varchar"),
             ("status", "varchar"), ("opened_at", "timestamp")],
            [("INC-20261111-002", "checkout", "checkout down", "resolved", "2026-11-11 08:12:00.000")],
        )
        runner = incident_query.AthenaRunner(
            self.athena, "incident_analytics.incidents_validated", "incident-assistant", poll_seconds=0
        )
        rows = runner.fetch(incident_query.QUERY_ID, [
            ("window_end", "TIMESTAMP", "2026-11-17T06:00:00Z"),
            ("severity", "STRING", "critical"),
            ("window_start", "TIMESTAMP", "2026-11-10T06:00:00+00:00"),
        ])
        self.stub.assert_no_pending_responses()
        self.assertEqual(rows, [{
            "incident_id": "INC-20261111-002", "service": "checkout", "summary": "checkout down",
            "status": "resolved", "opened_at": "2026-11-11T08:12:00Z",
        }])
        self.assertEqual(runner.data_scanned_bytes, 2048)
        sql = incident_query.QUERY_CATALOG[incident_query.QUERY_ID]["athena"]
        self.assertNotIn("critical", sql)

    def test_snapshot_query_converts_types_and_nulls(self):
        self.expect_query(
            None,
            [("incidents", "bigint"), ("validated_at", "timestamp"), ("latest_event_ts", "timestamp")],
            [("68", None, "2026-11-16 23:10:05.000")],
        )
        runner = incident_query.AthenaRunner(
            self.athena, "incident_analytics.incidents_validated", "incident-assistant", poll_seconds=0
        )
        rows = runner.fetch("snapshot_v1", [])
        self.assertEqual(rows, [{
            "incidents": 68, "validated_at": None, "latest_event_ts": "2026-11-16T23:10:05Z",
        }])

    def test_partition_counts_use_the_pipeline_workgroup(self):
        self.expect_query(
            ["'2026-11-16'", "'2026-11-16'"],
            [("batch_date", "varchar"), ("rows", "bigint"), ("distinct_event_ids", "bigint")],
            [("2026-11-16", "22", "22")],
            workgroup="incident-pipeline", database="incident_raw",
        )
        counts = self.backend.partition_counts(self.athena, "2026-11-16", "2026-11-16", poll_seconds=0)
        self.stub.assert_no_pending_responses()
        self.assertEqual(counts, [{"batch_date": "2026-11-16", "rows": 22, "distinct_event_ids": 22}])

    def test_failed_query_raises_with_reason(self):
        self.expect_query(None, [], [], state="FAILED")
        with self.assertRaisesRegex(RuntimeError, "FAILED: TABLE_NOT_FOUND"):
            self.backend.run_query(self.athena, "SELECT 1", poll_seconds=0)

    def test_slow_query_is_stopped(self):
        self.stub.add_response("start_query_execution", {"QueryExecutionId": "q-2"}, None)
        self.stub.add_response(
            "get_query_execution", {"QueryExecution": {"Status": {"State": "QUEUED"}}},
            {"QueryExecutionId": "q-2"},
        )
        self.stub.add_response("stop_query_execution", {}, {"QueryExecutionId": "q-2"})
        with self.assertRaises(TimeoutError):
            self.backend.run_query(self.athena, "SELECT 1", poll_seconds=0, timeout_seconds=0)
        self.stub.assert_no_pending_responses()

    def test_non_select_statements_are_refused(self):
        for sql in ("DROP TABLE incident_raw.incident_events", "INSERT INTO t SELECT 1", "  delete from t"):
            with self.assertRaises(ValueError):
                self.backend.run_query(self.athena, sql)
        self.stub.assert_no_pending_responses()

    def test_parameters_are_typed_and_escaped(self):
        literal = self.backend.athena_literal
        self.assertEqual(literal("STRING", "o'brien"), "'o''brien'")
        self.assertEqual(literal("TIMESTAMP", "2026-11-10T08:00:00+02:00"), "'2026-11-10T06:00:00Z'")
        self.assertEqual(literal("DATE", "2026-11-16"), "'2026-11-16'")
        with self.assertRaises(ValueError):
            literal("TIMESTAMP", "2026-11-10'; DROP TABLE x; --")
        with self.assertRaises(ValueError):
            literal("DATE", "yesterday")
        with self.assertRaises(ValueError):
            literal("JSON", "{}")


if __name__ == "__main__":
    unittest.main()
