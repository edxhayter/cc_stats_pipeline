-- Grain: bowler x team-innings x match. pct_of_team_innings_wickets needs
-- the BATTING side's wickets_lost (the opposition of the bowling team),
-- not the bowling team's own int_innings_totals row — hence the
-- it.team != bw.bowling_team join condition below.
--
-- bowling_match_factor is computed at MATCH grain (int_bowling_match_factor,
-- aggregated across all this player's bowling in the match — normally one
-- innings, but the join key doesn't assume that) and joined in by
-- (source_file_name, player_name), same convention as fact_batting.

select
    m.match_id,
    p.player_id,
    t.team_id,
    case
        when t.team_id = m.home_team_id then m.away_team_id
        else m.home_team_id
    end as opposition_team_id,
    bw.team_innings_number,
    bw.match_innings_sequence,
    bw.overs,
    bw.maidens,
    bw.dots_bowled,
    bw.runs_conceded,
    bw.wickets,
    bw.economy,
    case
        when it.wickets_lost > 0 then round(bw.wickets / it.wickets_lost * 100, 2)
    end as pct_of_team_innings_wickets,
    bomf.bowling_match_factor,
    -- 1 = the player's most recent bowling innings in this format, across
    -- all their teams and seasons; "last five spells" is a filter
    -- (spell_recency_rank <= 5). See fact_batting.innings_recency_rank.
    row_number() over (
        partition by p.player_id, m.match_format
        order by m.match_date desc, bw.match_innings_sequence desc
    ) as spell_recency_rank,
    -- overs is overs.balls notation (7.4 = 7 overs 4 balls); balls_bowled
    -- is the exact count, so overs can be summed and workloads compared.
    floor(bw.overs) * 6 + round(mod(bw.overs, 1) * 10) as balls_bowled
from {{ ref('int_bowling_rows') }} bw
join {{ ref('dim_match') }} m on bw.source_file_name = m.source_file_name
join {{ ref('dim_player') }} p on bw.player_name = p.player_name
join {{ ref('dim_team') }} t on bw.bowling_team = t.team_name
left join {{ ref('int_innings_totals') }} it
    on bw.source_file_name = it.source_file_name
    and bw.team_innings_number = it.team_innings_number
    and it.team != bw.bowling_team
left join {{ ref('int_bowling_match_factor') }} bomf
    on bw.source_file_name = bomf.source_file_name
    and bw.player_name = bomf.player_name
