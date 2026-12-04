-- Typed, one-to-one view of the raw table. Nothing is filtered here, so every
-- quality test sees bad rows together with their batch_date. All singular tests
-- in tests/ read this view (or stg_incident_events), which makes dbt build skip
-- every downstream model when one of them fails.
select
    event_id,
    incident_id,
    sequence,
    service,
    severity,
    status,
    summary,
    {{ to_utc_timestamp('event_ts') }} as event_ts,
    batch_date,
    {{ to_utc_timestamp('ingested_at') }} as ingested_at
from {{ source('incident_raw', 'incident_events') }}
