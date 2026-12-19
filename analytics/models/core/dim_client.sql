-- Incremental version

{{
    config(
        materialized='incremental',
        unique_key='client_sk',
        schema='core'
    )
}}

with new_events as (
    select *
    from {{ ref('stg_client_profile_updated') }}
    {% if is_incremental() %}
        where event_timestamp > (select max(t.row_effective_date) from {{ this }} t)
    {% endif %}
),

-- Deduplicated chain
ranked_new_events as (
    select
        client_id as client_natural_key,
        full_name,
        gender,
        birthday,
        salutation,
        preferred_payment_method,
        phone,
        email,
        nationality,
        residential_address,
        driving_experience_years,
        drive_license_category,
        drive_license_verified,
        rating_score,
        event_timestamp as row_effective_date,
        row_number() over (
            partition by client_id, event_timestamp
            order by loaded_at desc
        ) as rn
    from new_events
),

deduped_new_events as (
    select
        client_natural_key,
        full_name,
        gender,
        birthday,
        salutation,
        preferred_payment_method,
        phone,
        email,
        nationality,
        residential_address,
        driving_experience_years,
        drive_license_category,
        drive_license_verified,
        rating_score,
        row_effective_date
    from ranked_new_events
    where rn = 1
),
-- We select only the active records from the existing `dim_clients` view (`{{ this }}`).
-- and ONLY for those clients who appeared in the new batch of events
{% if is_incremental() %}
    existing_active_records as (
        select
            client_natural_key,
            full_name,
            gender,
            birthday,
            salutation,
            preferred_payment_method,
            phone,
            email,
            nationality,
            residential_address,
            driving_experience_years,
            drive_license_category,
            drive_license_verified,
            rating_score,
            row_effective_date
        from {{ this }}
        where
            true
            and current_row_indicator = true
            and client_natural_key in (select distinct d.client_natural_key from deduped_new_events d)
    ),
{% endif %}
-- We combine existing historical records with new events to tie together a chain of versions.
combined_records as (
    select * from deduped_new_events
    {% if is_incremental() %}
        union all
        select * from existing_active_records
    {% endif %}
),

-- We calculate LEAD() only for the affected clients.
scd2_calculated as (
    select
        *,
        lead(row_effective_date) over (
            partition by client_natural_key
            order by row_effective_date
        ) as next_event_timestamp
    from combined_records
),

final_ as (
    select
        '{{ invocation_id }}'::varchar as dataflow_id,
        current_timestamp as dataflow_dttm,
        md5(client_natural_key || '_' || row_effective_date::varchar) as client_sk,
        client_natural_key,
        full_name,
        gender,
        birthday,
        salutation,
        preferred_payment_method,
        phone,
        email,
        nationality,
        residential_address,
        driving_experience_years,
        drive_license_category,
        drive_license_verified,
        rating_score,
        row_effective_date,
        coalesce(next_event_timestamp, '9999-12-31 23:59:59'::timestamp) as row_expiration_date,
        coalesce(next_event_timestamp is null, false) as current_row_indicator
    from scd2_calculated
)

select *
from final_
