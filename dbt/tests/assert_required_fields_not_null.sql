-- Required fields: incident_id, sequence, service, severity, status and event_ts.
select event_id, batch_date
from {{ ref('base_incident_events') }}
where incident_id is null
    or sequence is null
    or service is null
    or severity is null
    or status is null
    or event_ts is null
