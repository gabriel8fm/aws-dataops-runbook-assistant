-- Freshness: the newest valid event must be newer than var('freshness_hours').
select latest_event_ts
from (
    select max(event_ts) as latest_event_ts
    from {{ ref('base_incident_events') }}
    where event_ts <= {{ utc_now() }} + interval '{{ var("clock_skew_minutes") }}' minute
)
where latest_event_ts is null
    or latest_event_ts < {{ utc_now() }} - interval '{{ var("freshness_hours") }}' hour
