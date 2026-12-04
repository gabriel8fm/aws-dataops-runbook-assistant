-- Current state of each incident. dbt build runs this model only after every
-- test on base_incident_events and stg_incident_events passes, so a failed batch
-- leaves the last good snapshot in place.
with ranked as (
    select
        *,
        row_number() over (
            partition by incident_id
            order by sequence desc, event_ts desc, event_id desc
        ) as position
    from {{ ref('stg_incident_events') }}
),

lifecycle as (
    select
        incident_id,
        min(event_ts) as opened_at,
        min(case when status = 'acknowledged' then event_ts end) as acknowledged_at,
        min(case when status = 'mitigated' then event_ts end) as mitigated_at,
        min(case when status = 'resolved' then event_ts end) as resolved_at,
        max(event_ts) as last_event_ts,
        count(*) as event_count,
        max(last_batch_date) as last_batch_date
    from {{ ref('stg_incident_events') }}
    group by incident_id
)

select
    ranked.incident_id,
    ranked.service,
    ranked.severity,
    ranked.status,
    ranked.summary,
    lifecycle.opened_at,
    lifecycle.acknowledged_at,
    lifecycle.mitigated_at,
    lifecycle.resolved_at,
    lifecycle.last_event_ts,
    ranked.status <> 'resolved' as is_open,
    lifecycle.event_count,
    lifecycle.last_batch_date,
    {{ utc_now() }} as validated_at
from ranked
inner join lifecycle on ranked.incident_id = lifecycle.incident_id
where ranked.position = 1
