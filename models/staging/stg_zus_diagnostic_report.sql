/*
DiagnosticReport reads from the zus_raw source, so the schema follows v2_enabled.
Its codes, category, dates and references live in resource_json. One row per report and
qualifying code: every LOINC, SNOMED and CPT coding on the report gets its own
row, so a measure value set can match any of them (e.g. a mammogram coded with
SNOMED and CPT 77067, where HEDIS lists only the CPT). A report with none of
these codings keeps one row with a null code.
*/
with base as (
    select
        *
        , parse_json(to_varchar(resource_json)) as resource
        , row_number() over (partition by id order by version desc) as row_num
    from {{ source('zus_raw', 'diagnostic_report') }}
),

latest as (
    select * from base where row_num = 1
),

codings as (
    select
        latest.id
        , lower(coding.value:system::string) as code_system_uri
        , coding.value:code::string as code
        , coding.value:display::string as display
        , coding.index as coding_index
    from latest
    , lateral flatten(input => latest.resource:code:coding) coding
),

qualifying_codings as (
    select
        id
        , case
            when code_system_uri = 'http://loinc.org' then 'loinc'
            when code_system_uri = 'http://snomed.info/sct' then 'snomed-ct'
            else 'hcpcs'
        end as code_type
        , code
        -- A code listed twice on one report becomes one row.
        , min_by(display, coding_index) as display
    from codings
    where code is not null
      and code_system_uri in (
          'http://loinc.org', 'http://snomed.info/sct'
          , 'http://www.ama-assn.org/go/cpt', 'urn:oid:2.16.840.1.113883.6.12'
      )
    group by 1, 2, 3
),

/*
Category codings come in two systems, often both on one report:
- HL7 v2-0074 diagnostic service section codes (LAB, RAD, CT, ...)
- LOINC category parts, which Zus adds as an enrichment (extension
  https://zusapi.com/terminology/enrichment, "LOINC Category"), e.g.
  LP29693-6 Laboratory, LP29684-5 Radiology.
A report is a lab (or imaging) report if any of its category codings says so.
*/
categories as (
    select
        category_codings.id
        , max(case
            when cat_system = 'http://terminology.hl7.org/codesystem/v2-0074'
                and cat_code in ('LAB') then 1
            when cat_system = 'http://loinc.org'
                and cat_code in ('LP29693-6') then 1
            else 0
          end) as is_lab
        , max(case
            when cat_system = 'http://terminology.hl7.org/codesystem/v2-0074'
                and cat_code in ('RAD', 'CT', 'MRI', 'NMR', 'NMS', 'RUS', 'VUS', 'XRC', 'RX', 'IMG') then 1
            when cat_system = 'http://loinc.org'
                and cat_code in ('LP29684-5') then 1
            else 0
          end) as is_imaging
    from (
        select
            latest.id
            , lower(category_coding.value:system::string) as cat_system
            , upper(category_coding.value:code::string) as cat_code
        from latest
        , lateral flatten(input => latest.resource:category) category
        , lateral flatten(input => category.value:coding) category_coding
    ) category_codings
    group by category_codings.id
)

select
    cast(latest.id as {{ dbt.type_string() }}) as id
    , cast(latest.upid as {{ dbt.type_string() }}) as upid
    , cast(split_part(latest.resource:subject:reference::string, '/', -1) as {{ dbt.type_string() }}) as subject_patient_id
    , cast(split_part(latest.resource:encounter:reference::string, '/', -1) as {{ dbt.type_string() }}) as encounter_id
    , cast(latest.resource:status::string as {{ dbt.type_string() }}) as status
    , cast(coalesce(categories.is_lab, 0) as {{ dbt.type_int() }}) as is_lab
    , cast(coalesce(categories.is_imaging, 0) as {{ dbt.type_int() }}) as is_imaging
    , cast(qualifying_codings.code_type as {{ dbt.type_string() }}) as code_type
    , cast(qualifying_codings.code as {{ dbt.type_string() }}) as code
    , cast(coalesce(qualifying_codings.display, latest.resource:code:text::string) as {{ dbt.type_string() }}) as code_display
    , try_cast(coalesce(
          latest.resource:effectiveDateTime::string
        , latest.resource:effectivePeriod:start::string
        , latest.resource:effectivePeriod:end::string
      ) as {{ dbt.type_timestamp() }}) as effective_datetime
    , try_cast(latest.resource:issued::string as {{ dbt.type_timestamp() }}) as issued
    , cast(latest.data_source as {{ dbt.type_string() }}) as data_source
from latest
left join qualifying_codings
    on latest.id = qualifying_codings.id
left join categories
    on latest.id = categories.id
