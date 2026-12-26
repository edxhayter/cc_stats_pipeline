-- One row per match. Result block is always exactly 2 lines: the result
-- line, then "Man of the match: {Player}".
--
-- DRAW/TIE/NO_RESULT patterns are defensive, not confirmed against a real
-- sample — none of the files checked so far show anything but a WIN. Flag
-- as UNKNOWN rather than guess if the real phrasing differs.
--
-- A tied limited-overs match ends "{Team} won  (super over)" (two
-- spaces, no margin). It is recorded as a WIN for that team with
-- result_margin_type SUPER_OVER and no margin value.
--
-- man_of_the_match is resolved to the same player_name int_batting_rows
-- uses (see seeds/player_name_overrides): the printed name is matched to
-- the players of that name in the match. When two players of that name
-- played (Sri Lanka's two K Mendis, or both R Patels in Surrey v
-- Leicestershire), the line can't say which won it, so man_of_the_match
-- is NULL; man_of_the_match_scorecard_name keeps the printed name.

with result_lines as (

    select
        source_file_name,
        row_number() over (
            partition by source_file_name order by source_file_row_number
        ) as line_number,
        trim(raw_line) as content
    from {{ ref('stg_row_classification') }}
    where row_type = 'result_data'

),

pivoted as (

    select
        source_file_name,
        max(case when line_number = 1 then content end) as result_line,
        max(case when line_number = 2 then content end) as motm_line
    from result_lines
    group by source_file_name

),

parsed as (

    select
        source_file_name,
        case
            when result_line ilike '%won by%' then 'WIN'
            when result_line ilike '%won%(super over)%' then 'WIN'
            when result_line ilike '%draw%' then 'DRAW'
            when result_line ilike '%tied%' then 'TIE'
            -- "Match abandoned" (4 files: rain, after part of an innings)
            -- is a no-result in cricket's terms.
            when result_line ilike '%no result%' or result_line ilike '%abandoned%' then 'NO_RESULT'
            else 'UNKNOWN'
        end as result_type,
        case
            when result_line ilike '%won by%'
                then trim(regexp_substr(result_line, '^(.*) won by', 1, 1, 'e', 1))
            when result_line ilike '%won%(super over)%'
                then trim(regexp_substr(result_line, '^(.*) won\\s', 1, 1, 'e', 1))
            else null
        end as winning_team,
        case
            -- Innings victory: "won by an innings and 83 runs" — the margin
            -- that matters is the runs after "and", not "an" (which the plain
            -- 'won by ([0-9]+)' pattern would otherwise fail to match, or a
            -- naive check could misread as RUNS with no value). Confirmed
            -- against a real file (Sussex won by an innings and 83 runs).
            when result_line ilike '%won by an innings%'
                then try_to_number(regexp_substr(result_line, 'and ([0-9]+) run', 1, 1, 'e', 1))
            when result_line ilike '%won by%'
                then try_to_number(regexp_substr(result_line, 'won by ([0-9]+)', 1, 1, 'e', 1))
            else null
        end as result_margin_value,
        case
            when result_line ilike '%won by an innings%' then 'INNINGS'
            when result_line ilike '%won by%' and result_line ilike '%run%' then 'RUNS'
            when result_line ilike '%won by%' and result_line ilike '%wicket%' then 'WICKETS'
            when result_line ilike '%won%(super over)%' then 'SUPER_OVER'
            else null
        end as result_margin_type,
        trim(regexp_replace(motm_line, '^Man of the match:\\s*', '')) as man_of_the_match
    from pivoted

),

motm_candidates as (

    select
        source_file_name,
        scorecard_name,
        count(distinct player_name) as candidate_count,
        max(player_name) as player_name
    from {{ ref('int_batting_rows') }}
    group by source_file_name, scorecard_name

)

select
    p.* exclude (man_of_the_match),
    case
        when c.candidate_count > 1 then null
        else coalesce(c.player_name, p.man_of_the_match)
    end as man_of_the_match,
    p.man_of_the_match as man_of_the_match_scorecard_name
from parsed p
left join motm_candidates c
    on p.source_file_name = c.source_file_name
    and p.man_of_the_match = c.scorecard_name
