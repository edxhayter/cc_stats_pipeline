-- One row per bowler x team-innings x match.
--
-- player_name is resolved through seeds/player_name_overrides, as in
-- int_batting_rows. Bowling rows have no batting position, so a same-team
-- pair (Sri Lanka's two K Mendis, India's two A Sharma) resolves to
-- whichever of the pair is in that match's XI (from the batting card);
-- when both are playing, to the override row marked 'bowler'. A name split
-- by team resolves by bowling_team alone.
--
-- If two bowling rows in one innings share a printed name (Bangladesh's
-- Saiful and Shoriful Islam, both bowling on 1 Sep 2027), the Nth row by
-- bowling order takes the Nth candidate (in the XI first, then the 'bowler'
-- role, then batting position). The scorecard cannot say whose figures are
-- whose, so this pairing is a convention; it keeps the two rows distinct. Same valid_from / valid_to bounds
-- as int_batting_rows.
--
-- Confirmed fixed-width name column (16 chars, same as batting); the
-- numeric tail (O, M/D, R, W, Econ) parses cleanly for all 2570 real
-- bowling_data rows via whitespace-collapse + split, no dismissal-text
-- complexity to worry about here unlike batting.
--
-- The 100 Ball Trophy (HUNDRED) prints balls, dots, runs, wickets and an
-- economy per 5 balls ("B D R W Econ"). Its balls are converted to the
-- same overs.balls notation as every other format (20 balls -> 3.2) and its
-- economy restated per 6 balls, so overs and economy compare across formats.
--
-- A bowling block's block_id is always exactly its paired batting block's
-- block_id + 1 (confirmed against stg_blocks output — exactly one marker
-- line separates them, every time). team_innings_number/match_innings_sequence
-- describe that shared phase of the match; bowling_team is the opponent of
-- whoever was batting in the paired block, not int_innings_totals.team itself.

with bowling_rows as (

    select
        source_file_name,
        block_id,
        source_file_row_number,
        trim(substr(raw_line, 1, 16)) as player_name,
        trim(regexp_replace(substr(raw_line, 17), '\\s+', ' ')) as stats_collapsed
    from {{ ref('stg_row_classification') }}
    where row_type = 'bowling_data'

),

with_position as (

    select
        *,
        row_number() over (
            partition by source_file_name, block_id order by source_file_row_number
        ) as bowling_position,
        row_number() over (
            partition by source_file_name, block_id, player_name
            order by source_file_row_number
        ) as same_name_rank,
        split_part(stats_collapsed, ' ', 1) as overs_raw,
        split_part(stats_collapsed, ' ', 2) as maiden_or_dot_raw,
        split_part(stats_collapsed, ' ', 3) as runs_raw,
        split_part(stats_collapsed, ' ', 4) as wickets_raw,
        split_part(stats_collapsed, ' ', 5) as econ_raw
    from bowling_rows

),

innings_context as (

    select
        i.source_file_name,
        i.block_id + 1 as bowling_block_id,
        i.team_innings_number,
        i.match_innings_sequence,
        case
            when i.team = mh.home_team then mh.away_team
            else mh.home_team
        end as bowling_team,
        mh.match_format,
        mh.match_date
    from {{ ref('int_innings_totals') }} i
    join {{ ref('int_match_header') }} mh on i.source_file_name = mh.source_file_name

),

match_xi as (

    select
        source_file_name,
        batting_team as team,
        player_name,
        min(batting_position) as batting_position
    from {{ ref('int_batting_rows') }}
    group by source_file_name, batting_team, player_name

)

select
    p.source_file_name,
    ic.bowling_team,
    ic.team_innings_number,
    ic.match_innings_sequence,
    p.bowling_position,
    coalesce(o.player_name, p.player_name) as player_name,
    p.player_name as scorecard_name,
    case
        when ic.match_format = 'HUNDRED'
            then floor(try_to_number(p.overs_raw) / 6) + mod(try_to_number(p.overs_raw), 6) / 10
        else try_to_number(p.overs_raw, 10, 1)
    end as overs,
    case
        when ic.match_format in ('T20', 'T20I', 'HUNDRED') then try_to_number(p.maiden_or_dot_raw)
    end as dots_bowled,
    case
        when ic.match_format not in ('T20', 'T20I', 'HUNDRED') then try_to_number(p.maiden_or_dot_raw)
    end as maidens,
    try_to_number(p.runs_raw) as runs_conceded,
    try_to_number(p.wickets_raw) as wickets,
    case
        when ic.match_format = 'HUNDRED'
            then round(try_to_number(p.runs_raw) * 6 / nullif(try_to_number(p.overs_raw), 0), 2)
        else try_to_number(p.econ_raw, 10, 2)
    end as economy
from with_position p
join innings_context ic
    on p.source_file_name = ic.source_file_name and p.block_id = ic.bowling_block_id
left join {{ ref('player_name_overrides') }} o
    on p.player_name = o.scorecard_name
    and ic.bowling_team = o.team
    and ic.match_date between o.valid_from and o.valid_to
left join match_xi x
    on p.source_file_name = x.source_file_name
    and ic.bowling_team = x.team
    and o.player_name = x.player_name
-- One override row per bowling row: one in this match's XI first, then the
-- 'bowler' row of a same-team pair, then batting position. The Nth bowling
-- row of a shared printed name takes the Nth candidate (see header).
qualify row_number() over (
    partition by p.source_file_name, p.block_id, p.bowling_position
    order by (x.player_name is not null) desc, (o.role = 'bowler') desc nulls last, x.batting_position
) = least(
    p.same_name_rank,
    count(*) over (partition by p.source_file_name, p.block_id, p.bowling_position)
)
