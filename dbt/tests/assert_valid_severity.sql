-- Accepted values: severity must be one of var('accepted_severities').
select event_id, batch_date, severity
from {{ ref('base_incident_events') }}
where severity is not null
    and severity not in ({{ quoted_list(var('accepted_severities')) }})
