{#- Use the configured schema name as is (incident_analytics, incident_assertions)
    instead of dbt's default "<target schema>_<custom schema>". The Glue
    databases are created by Terraform with these exact names. -#}
{% macro generate_schema_name(custom_schema_name, node) -%}
    {%- if custom_schema_name is none -%}
        {{ target.schema }}
    {%- else -%}
        {{ custom_schema_name | trim }}
    {%- endif -%}
{%- endmacro %}
