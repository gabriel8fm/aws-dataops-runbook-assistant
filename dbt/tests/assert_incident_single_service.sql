-- Keys: an incident_id must belong to exactly one service.
select incident_id, count(distinct service) as services
from {{ ref('base_incident_events') }}
where incident_id is not null
group by incident_id
having count(distinct service) > 1
