# Operations guide: quality failures and reprocessing

This guide covers what to do when a quality check fails and how to replay one
batch or a date range. All data is synthetic.

## How a batch flows

1. `pipeline.py generate` writes one JSONL file per delivery date to
   `.warehouse/landing/batch_date=YYYY-MM-DD/events.jsonl`. The generator is
   deterministic, so regenerating a date reproduces the same file.
2. `pipeline.py load` replaces exactly one `batch_date` partition per file:
   - Local: `DELETE` plus `INSERT` for that `batch_date` in one SQLite transaction.
   - AWS: `PutObject` to
     `s3://<data bucket>/raw/incident_events/batch_date=YYYY-MM-DD/events.jsonl`,
     then any other object under that partition prefix is deleted. Athena finds
     the partition through partition projection, with no crawler.
3. Checks run against the raw table (on AWS, through the typed
   `base_incident_events` view). Each check is a query that returns offending
   rows. Zero rows means the check passed.
4. `incidents_validated` is rebuilt only when every check passes. Otherwise the
   previous snapshot stays in place and the assistant warns that the latest
   quality run failed.

## Check catalog

The same eight checks exist in `dataops/local_warehouse.py` (`CHECKS`) and as
dbt singular tests in `dbt/tests/`. Unit tests keep the two lists, the accepted
values and the thresholds equal, and check in dbt's manifest that every test
gates `incidents_validated`.

| Check | Category | Fails when | Typical upstream cause |
| --- | --- | --- | --- |
| `assert_event_id_not_null` | keys | A raw row has no `event_id` | Producer bug, schema drift |
| `assert_event_id_unique` | keys | One `event_id` has more than one distinct payload | Producer reused an ID or edited an event |
| `assert_incident_single_service` | keys | One `incident_id` maps to two services | ID collision across producers |
| `assert_required_fields_not_null` | required fields | `incident_id`, `sequence`, `service`, `severity`, `status` or `event_ts` is null | Partial record |
| `assert_valid_severity` | accepted values | `severity` is not `critical`, `high`, `medium` or `low` | New label not agreed in the contract |
| `assert_valid_status` | accepted values | `status` is not `open`, `acknowledged`, `mitigated` or `resolved` | New lifecycle state |
| `assert_event_ts_not_future` | timestamps | `event_ts` is more than 5 minutes after now | Clock skew, wrong time zone |
| `assert_freshness` | freshness | Newest valid event is older than 48 hours (`freshness_hours`) | Loader did not run, upstream outage |

Exact redeliveries of the same event are not failures. The staging view
collapses them, which is how at-least-once delivery is absorbed.

## Diagnose a failure

### Local mode

```bash
python3 pipeline.py transform --as-of 2026-11-17T06:00:00Z   # exit code 1 on failure
python3 pipeline.py check --as-of 2026-11-17T06:00:00Z       # checks only, with samples
python3 pipeline.py status                                   # partitions and last run
```

Each failed check lists `failing_rows` and up to five sample rows with the
`event_id`, `incident_id` and `batch_date` needed to find the source file. To
inspect more rows, open the database read-only:

```bash
sqlite3 -readonly .warehouse/incidents.db \
  "SELECT batch_date, event_id, severity FROM raw_incident_events
   WHERE severity NOT IN ('critical','high','medium','low')"
```

### AWS mode

`dbt build` prints each failed test and skips `incidents_validated`, because
every test reads a model upstream of it. With `store_failures`, dbt keeps the
failing rows of each test as a table in `incident_assertions`, so they can be
queried as the pipeline role:

```bash
AWS_PROFILE=incident-pipeline aws athena start-query-execution \
  --work-group incident-pipeline \
  --query-string 'SELECT * FROM incident_assertions.assert_valid_severity'
# then: aws athena get-query-results --query-execution-id <id>
```

`dbt/target/run_results.json` holds the status and failure count of every test.
Use `batch_date` from the failing rows to find the partition to replay. The raw
object of that partition is at
`s3://$RUNBOOK_DATA_BUCKET/raw/incident_events/batch_date=<date>/events.jsonl`.
The data bucket is versioned, so the previous object version of a replaced
partition can be restored for 7 days.

## Reprocess

Decide first whether the fix belongs upstream (bad source data) or in the
contract (a new valid value). For a contract change, update
`events.SEVERITIES` or `events.STATUSES` and the matching var in
`dbt/dbt_project.yml` in the same pull request.

After the upstream data is corrected, replay the affected dates:

```bash
# Local: regenerate the files, reload the partitions, run the checks again.
python3 pipeline.py reprocess --start 2026-11-16 --end 2026-11-16 --as-of 2026-11-17T06:00:00Z

# Local: replay files already in the landing zone without regenerating.
python3 pipeline.py reprocess --start 2026-11-10 --end 2026-11-16 --from-landing

# AWS: reload the partitions as the pipeline role, then run dbt build.
AWS_PROFILE=incident-pipeline python3 pipeline.py reprocess --backend aws \
  --start 2026-11-16 --end 2026-11-16 --run-dbt
```

Reprocessing is safe to repeat. Each load replaces its partition, so row counts
per `batch_date` stay the same after any number of reruns. The AWS output
includes `partitions` with `rows` and `distinct_event_ids` per date (from
Athena) for that check.

## Late events

An event can arrive one or two days after `event_ts`. It is stored in the
partition of the day it arrived (`batch_date`), not the day it happened.
Staging and `incidents_validated` read all partitions and group by `event_id`
and `incident_id`, so a late `resolved` event updates the incident on the next
run. The incident's `last_batch_date` shows which delivery last changed it.
