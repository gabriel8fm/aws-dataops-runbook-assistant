-- Timestamps: no event may be dated after now plus the allowed clock skew.
select event_id, batch_date, event_ts
from {{ ref('base_incident_events') }}
where event_ts > {{ utc_now() }} + interval '{{ var("clock_skew_minutes") }}' minute
