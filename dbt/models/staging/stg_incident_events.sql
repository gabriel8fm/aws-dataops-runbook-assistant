-- Typed events with exact redeliveries collapsed. Conflicting payloads for one
-- event_id stay visible so assert_event_id_unique can catch them.
select
    event_id,
    incident_id,
    sequence,
    service,
    severity,
    status,
    summary,
    event_ts,
    min(batch_date) as first_batch_date,
    max(batch_date) as last_batch_date,
    count(*) as delivery_count
from {{ ref('base_incident_events') }}
where event_id is not null
group by event_id, incident_id, sequence, service, severity, status, summary, event_ts
