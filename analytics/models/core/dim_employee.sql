{{
    config(
        materialized='incremental',
        unique_key='employee_sk',
        schema='core'
    )
}}

with new_events as (
    select * from {{ ref('stg_hr_employee_profile_updated') }}

    {% if is_incremental() %}
        where event_timestamp > (select max(t.row_effective_date) from {{ this }} t)
    {% endif %}
),

ranked_new_events as (
    select
        employee_id as employee_natural_key,
        full_name,
        phone,
        email,
        department,
        position_title,
        grade_level,
        assigned_location_id,
        manager_employee_id,
        can_dispense_return_flg,
        can_field_service_flg,
        can_workshop_repair_flg,
        can_sell_retail_flg,
        is_active_flg,
        event_timestamp as row_effective_date,
        row_number() over (
            partition by employee_id, event_timestamp
            order by loaded_at desc
        ) as rn
    from new_events
),

deduped_new_events as (
    select
        employee_natural_key,
        full_name,
        phone,
        email,
        department,
        position_title,
        grade_level,
        assigned_location_id,
        manager_employee_id,
        can_dispense_return_flg,
        can_field_service_flg,
        can_workshop_repair_flg,
        can_sell_retail_flg,
        is_active_flg,
        row_effective_date
    from ranked_new_events
    where rn = 1
),

{% if is_incremental() %}
    existing_active_records as (
        select
            employee_natural_key,
            full_name,
            phone,
            email,
            department,
            position_title,
            grade_level,
            assigned_location_id,
            manager_employee_id,
            can_dispense_return_flg,
            can_field_service_flg,
            can_workshop_repair_flg,
            can_sell_retail_flg,
            is_active_flg,
            row_effective_date
        from {{ this }}
        where
            current_row_indicator = true
            and employee_natural_key in (select distinct d.employee_natural_key from deduped_new_events d)
    ),
{% endif %}

-- Combining existing historical records with new events
combined_records as (
    select * from deduped_new_events
    {% if is_incremental() %}
        union all
        select * from existing_active_records
    {% endif %}
),

-- We calculate LEAD() only for the affected employees
scd2_calculated as (
    select
        *,
        lead(row_effective_date) over (
            partition by employee_natural_key
            order by row_effective_date
        ) as next_event_timestamp
    from combined_records
),

final as (
    select
        '{{ invocation_id }}'::varchar as dataflow_id,
        current_timestamp as dataflow_dttm,

        -- Surrogate primary key (PK)
        md5(employee_natural_key || '_' || row_effective_date::varchar) as employee_sk,

        -- Natural key (NK)
        employee_natural_key,

        -- Employee attributes
        full_name,
        phone,
        email,
        position_title,
        grade_level,
        department,
        assigned_location_id,
        manager_employee_id,
        is_active_flg,

        can_dispense_return_flg,
        can_field_service_flg,
        can_workshop_repair_flg,
        can_sell_retail_flg,

        -- SCD2 technical attributes
        row_effective_date,
        coalesce(next_event_timestamp, '9999-12-31 23:59:59'::timestamp) as row_expiration_date,
        coalesce(next_event_timestamp is null, false) as current_row_indicator
    from scd2_calculated
)

select * from final
