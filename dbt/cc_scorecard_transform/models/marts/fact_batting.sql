-- Grain: batter x team-innings x match. player_name is resolved upstream
-- (int_batting_rows, seeds/player_name_overrides), so two players who
-- share a printed name are separate player_ids. batting_match_factor is
-- computed at MATCH grain (int_batting_match_factor, aggregated across a
-- player's innings within the match) and joined in here by
-- (source_file_name, player_name) — the same value repeats across a
-- player's two innings-rows in a multi-innings match, since the metric
-- describes their whole-match performance, not a single innings.

select
    m.match_id,
    p.player_id,
    t.team_id,
    case
        when t.team_id = m.home_team_id then m.away_team_id
        else m.home_team_id
    end as opposition_team_id,
    b.team_innings_number,
    b.match_innings_sequence,
    b.batting_position,
    -- Conventional band for the slot. Middle order stops at 6 to match the
    -- top-six peer group int_batting_match_factor uses. Did-not-bat rows
    -- get a band too: it's where they were listed to bat.
    case
        when b.batting_position <= 2 then 'OPENER'
        when b.batting_position = 3 then 'TOP_ORDER'
        when b.batting_position <= 6 then 'MIDDLE_ORDER'
        else 'LOWER_ORDER'
    end as batting_order_role,
    b.dismissal_type,
    b.dismissal_detail,
    b.did_not_bat,
    b.runs,
    b.balls_faced,
    b.fours,
    b.sixes,
    case
        when b.balls_faced > 0 then round(b.runs / b.balls_faced * 100, 2)
    end as strike_rate,
    case
        when it.total_runs > 0 then round(b.runs / it.total_runs * 100, 2)
    end as pct_of_team_innings_runs,
    bmf.batting_match_factor,
    -- 1 = the player's most recent innings in this format, counting only
    -- innings they batted in, across all their teams and seasons. Makes
    -- "last five innings" a filter (innings_recency_rank <= 5) rather than
    -- a window function for Cortex Analyst to write.
    case
        when b.dismissal_type <> 'DID_NOT_BAT' then
            row_number() over (
                partition by p.player_id, m.match_format, b.dismissal_type = 'DID_NOT_BAT'
                order by m.match_date desc, b.match_innings_sequence desc
            )
    end as innings_recency_rank
from {{ ref('int_batting_rows') }} b
join {{ ref('dim_match') }} m on b.source_file_name = m.source_file_name
join {{ ref('dim_player') }} p on b.player_name = p.player_name
join {{ ref('dim_team') }} t on b.batting_team = t.team_name
left join {{ ref('int_innings_totals') }} it
    on b.source_file_name = it.source_file_name
    and b.batting_team = it.team
    and b.team_innings_number = it.team_innings_number
left join {{ ref('int_batting_match_factor') }} bmf
    on b.source_file_name = bmf.source_file_name
    and b.player_name = bmf.player_name
