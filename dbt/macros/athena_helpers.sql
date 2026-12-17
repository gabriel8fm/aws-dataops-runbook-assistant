{#- Parse an ISO 8601 string to a UTC timestamp. An unparseable value becomes
    NULL, which assert_required_fields_not_null then reports. -#}
{% macro to_utc_timestamp(column) -%}
    try(cast(from_iso8601_timestamp({{ column }}) at time zone 'UTC' as timestamp))
{%- endmacro %}

{% macro utc_now() -%}
    cast(current_timestamp at time zone 'UTC' as timestamp)
{%- endmacro %}

{% macro quoted_list(values) -%}
    {%- for value in values -%}
        '{{ value }}'{{ ", " if not loop.last }}
    {%- endfor -%}
{%- endmacro %}
