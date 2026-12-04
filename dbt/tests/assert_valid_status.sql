-- Accepted values: status must be one of var('accepted_statuses').
select event_id, batch_date, status
from {{ ref('base_incident_events') }}
where status is not null
    and status not in ({{ quoted_list(var('accepted_statuses')) }})
