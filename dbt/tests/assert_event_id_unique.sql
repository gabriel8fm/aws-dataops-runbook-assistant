-- Keys: one event_id must map to one payload. Exact redeliveries are allowed.
select event_id, count(*) as payload_versions
from {{ ref('stg_incident_events') }}
group by event_id
having count(*) > 1
