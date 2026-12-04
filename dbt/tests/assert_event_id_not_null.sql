-- Keys: every raw event needs an event_id. Rows returned are failures.
select batch_date, incident_id, sequence
from {{ ref('base_incident_events') }}
where event_id is null
