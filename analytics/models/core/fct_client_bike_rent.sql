{{
    config(
        materialized='incremental',
        unique_key='rental_id',
        schema='core',
        incremental_strategy='merge' if target.type == 'snowflake' else 'delete+insert',
        incremental_predicates=[
            "DBT_INTERNAL_DEST.last_source_timestamp >= dateadd(day, -60, current_timestamp())"
        ] if target.type == 'snowflake' else none
    )
}}

with
{% if is_incremental() %}
    -- Find rentals with ANY updates since the last run
    changed_rentals as (
        select rental_id
        from {{ ref('stg_rental_booked') }}
        where
            event_timestamp > (
                select coalesce(max(t.last_source_timestamp), '1900-01-01'::timestamp)
                from {{ this }} t
            )
        union distinct
        select rental_id
        from {{ ref('stg_bike_dispensed') }}
        where
            event_timestamp > (
                select coalesce(max(t.last_source_timestamp), '1900-01-01'::timestamp)
                from {{ this }} t
            )
        union distinct
        select rental_id
        from {{ ref('stg_bike_returned') }}
        where
            event_timestamp > (
                select coalesce(max(t.last_source_timestamp), '1900-01-01'::timestamp)
                from {{ this }} t
            )
    ),

{% endif %}
-- 1. Pipeline start (Booking)
booked as (
    select *
    from {{ ref('stg_rental_booked') }}
    {% if is_incremental() %}
        where rental_id in (select cr.rental_id from changed_rentals cr)
    {% endif %}
),

-- 2. Pipeline update (Dispense)
dispensed as (
    select *
    from {{ ref('stg_bike_dispensed') }}
    {% if is_incremental() %}
        where rental_id in (select cr.rental_id from changed_rentals cr)
    {% endif %}
),

-- 3. Pipeline completion (Return)
returned as (
    select *
    from {{ ref('stg_bike_returned') }}
    {% if is_incremental() %}
        where rental_id in (select cr.rental_id from changed_rentals cr)
    {% endif %}
),

-- 4. Fact table assembly
pipeline as (
    select
        -- Fact Key
        b.rental_id,

        -- FK: Client (SCD2 Point-in-Time Lookup)
        c.client_sk,

        -- FK: Bike (SCD1)
        bk.bike_sk,

        -- FK: Locations (SCD1)
        ld.location_sk as location_dis_id,
        lr.location_sk as location_return_id,

        -- FK: Employees (SCD2 Point-in-Time Lookup)
        emp_d.employee_sk as employee_disp_id,
        emp_r.employee_sk as employee_return_id,

        -- Dates
        b.planned_start_date,
        b.planned_end_date,
        d.fact_start_date,
        d.fact_start_datetime,
        r.fact_end_date,
        r.fact_end_datetime,

        -- Financials
        b.rental_price_daily,
        b.deposit_amount,
        r.deposit_deducted_amount,
        r.deduction_reason_code,
        b.discount_amount,
        r.total_amount,

        -- Condition and mileage
        d.actual_start_mileage,
        r.actual_end_mileage,
        d.fuel_start_percent,
        r.fuel_end_percent,

        -- FK: Bike condition (SCD4 Mini-Dimension, using the value itself as a key)
        d.pre_rental_condition_score,
        r.post_rental_condition_score,

        -- Rental details
        d.helmets_issued_qty,

        -- FK: Return flags junk dimension
        -- We use coalesce(..., false) because for bikes not yet returned (NULL)
        -- we logically assume no problem flags exist
        {{ dbt_utils.generate_surrogate_key([
            'coalesce(r.helmet_damage_flag, false)',
            'coalesce(r.field_service_flag, false)',
            'coalesce(r.rent_extend_flag, false)',
            'coalesce(r.bike_exchange_flag, false)'
        ]) }} as rental_junk_sk,

        -- Technical field for incremental load:
        -- retaining the maximum timestamp across all three pipeline events
        greatest(
            b.event_timestamp,
            coalesce(d.event_timestamp, '1900-01-01'::timestamp),
            coalesce(r.event_timestamp, '1900-01-01'::timestamp)
        ) as last_source_timestamp

    from booked b

    -- Joining pipeline stages
    left join dispensed d on b.rental_id = d.rental_id
    left join returned r on b.rental_id = r.rental_id

    -- 1. SCD2 Lookup: Client at the time of booking
    left join {{ ref('dim_client') }} c
        on
            b.client_id = c.client_natural_key
            and b.event_timestamp >= c.row_effective_date
            and b.event_timestamp < c.row_expiration_date

    -- 2. SCD1 Lookup: Bike
    left join {{ ref('dim_bike') }} bk
        on b.bike_id = bk.bike_natural_key

    -- 3. SCD1 Lookup: Locations
    left join {{ ref('dim_location') }} ld on d.location_dis_id = ld.location_natural_key
    left join {{ ref('dim_location') }} lr on r.location_return_id = lr.location_natural_key

    -- 4. SCD2 Lookup: Dispensing employee at the time of dispense
    left join {{ ref('dim_employee') }} emp_d
        on
            d.employee_disp_id = emp_d.employee_natural_key
            and d.event_timestamp >= emp_d.row_effective_date
            and d.event_timestamp < emp_d.row_expiration_date

    -- 5. SCD2 Lookup: Receiving employee at the time of return
    left join {{ ref('dim_employee') }} emp_r
        on
            r.employee_return_id = emp_r.employee_natural_key
            and r.event_timestamp >= emp_r.row_effective_date
            and r.event_timestamp < emp_r.row_expiration_date
)

select
    '{{ invocation_id }}'::varchar as dataflow_id,
    current_timestamp as dataflow_dttm,
    p.*
from pipeline p
