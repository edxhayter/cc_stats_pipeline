-- To-do list for seeds/player_name_overrides. Two kinds of row:
--
--   NEW_CLASH   a player_name the data shows is two players — the same
--               name for two teams on the same date (nobody plays two
--               matches in a day), or for two countries. Add a row per
--               player. Moving between country and county a day apart
--               (E Gay, England then Durham) is one player, so only the
--               same date counts. A name twice in one innings is caught
--               by the uniqueness test on int_batting_rows instead.
--   UNRESOLVED  a printed name the seed covers, on a team or date no
--               seed row matches: expected at the start of every season
--               (rows cover one season), or when a clashing player joins
--               a new side. Add rows for the new season or team.
--
--   dbt show -s player_name_clashes_todo --limit 100
--
-- tests/assert_no_new_player_name_clashes.sql and
-- tests/assert_player_name_clashes_resolved.sql warn while it has rows.
{{ config(materialized='view') }}

with appearances as (

    select distinct
        b.player_name,
        b.batting_team as team,
        m.match_date,
        m.match_format in ('TEST', 'ODI', 'T20I') as is_international
    from {{ ref('int_batting_rows') }} b
    join {{ ref('int_match_header') }} m on b.source_file_name = m.source_file_name

),

new_clashes as (

    select
        'NEW_CLASH' as issue,
        a.player_name as name,
        a.team || ' / ' || b.team as teams,
        case when a.match_date = b.match_date then 'same date' else 'two countries' end as evidence,
        min(a.match_date) as first_seen,
        count(*) as occurrences
    from appearances a
    join appearances b
        on a.player_name = b.player_name
        and a.team < b.team
        and (a.match_date = b.match_date or (a.is_international and b.is_international))
    group by 1, 2, 3, 4

),

unresolved as (

    select
        'UNRESOLVED' as issue,
        r.scorecard_name as name,
        r.team as teams,
        r.row_source || ' rows with no matching seed row' as evidence,
        min(m.match_date) as first_seen,
        count(*) as occurrences
    from (
        select source_file_name, batting_team as team, scorecard_name, player_name, 'batting' as row_source
        from {{ ref('int_batting_rows') }}
        union all
        select source_file_name, bowling_team, scorecard_name, player_name, 'bowling'
        from {{ ref('int_bowling_rows') }}
    ) r
    join {{ ref('int_match_header') }} m on r.source_file_name = m.source_file_name
    where r.player_name = r.scorecard_name
        and r.scorecard_name in (select scorecard_name from {{ ref('player_name_overrides') }})
    group by 1, 2, 3, 4

)

select * from new_clashes
union all
select * from unresolved
