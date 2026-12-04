"""Checks on the compiled dbt graph (dbt/target/manifest.json).

Run `dbt parse --project-dir dbt --profiles-dir dbt` first (CI does). Parsing
needs no AWS connection. Without a manifest, these tests are skipped.
"""
import json
from pathlib import Path
import unittest

from dataops import local_warehouse as warehouse

MANIFEST = Path(__file__).resolve().parent.parent / "dbt" / "target" / "manifest.json"
PROJECT = "incident_pipeline"


@unittest.skipUnless(MANIFEST.exists(), "run dbt parse to create dbt/target/manifest.json")
class DbtGraphTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        manifest = json.loads(MANIFEST.read_text())
        cls.nodes = {node["name"]: node for node in manifest["nodes"].values()}

    def parents(self, name):
        return {uid.split(".")[-1] for uid in self.nodes[name]["depends_on"]["nodes"]}

    def test_quality_tests_gate_the_validated_table(self):
        upstream = {"base_incident_events", "stg_incident_events"}
        for check in warehouse.CHECKS:
            node = self.nodes[check]
            self.assertEqual(node["resource_type"], "test")
            self.assertTrue(self.parents(check) <= upstream, check)
            self.assertTrue(node["config"]["store_failures"], check)
            self.assertEqual(node["schema"], "incident_assertions", check)
        self.assertEqual(self.parents("incidents_validated"), {"stg_incident_events"})
        self.assertEqual(self.parents("stg_incident_events"), {"base_incident_events"})
        self.assertEqual(self.parents("base_incident_events"), {"incident_events"})

    def test_models_land_in_the_terraform_databases(self):
        for name in ("base_incident_events", "stg_incident_events", "incidents_validated"):
            self.assertEqual(self.nodes[name]["schema"], "incident_analytics")
        validated = self.nodes["incidents_validated"]["config"]
        self.assertEqual(validated["materialized"], "table")
        self.assertEqual(validated["format"], "parquet")
        self.assertTrue(validated["ha"])


if __name__ == "__main__":
    unittest.main()
