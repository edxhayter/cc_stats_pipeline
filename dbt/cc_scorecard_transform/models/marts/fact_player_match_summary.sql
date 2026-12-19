-- Grain: one row per player per match — batting + bowling + fielding
-- combined, so single-entity questions don't need multi-fact joins.
-- Sourced from the existing facts (not int_ models) since this is a new
-- downstream mart with no circularity risk, unlike fact_batting/
-- fact_bowling's own Match Factor columns which had to source from
-- int_ models specifically to avoid a cycle.
--
-- Milestone counts (centuries, half-centuries, five-wicket hauls) are
-- per-INNINGS thresholds summed across a player's innings in the match —
-- e.g. two 60-run innings in a Test doesn't make a century, but a
-- player scoring 100+ in either individual innings does count once.
--
-- Count-style columns (dismissals, centuries, five_wicket_hauls, etc.)
-- are 0 when the player has activity in that discipline but didn't hit
-- the threshold. Raw sums (total_wickets, total_runs_conceded) are NULL
-- when the player has no rows in that discipline at all (e.g. a
-- specialist batter never bowled) — a natural LEFT JOIN miss, not an
-- explicit default, so "didn't bowl" stays distinguishable from "bowled
-- and conceded/took nothing".
--
-- mf_* columns are the Match Factor ingredients (own and peer runs,
-- dismissals, wickets for this match), straight from the int_ Match Factor
-- models — no cycle, since those don't read this mart. The semantic view
-- pools them into a Match Factor over any period; averaging the per-match
-- factors instead would let one-over cameos dominate. Batting ingredients
-- cover top-6 batters only, matching the factor's peer group.
--
-- Selection columns. The roster is the full XI (fact_batting lists
-- did-not-bat players too), so team_match_recency_rank = 1 for a team and
-- format is that side's last XI, with batting_position, balls bowled and
-- is_likely_keeper giving its shape. player_match_recency_rank gives a
-- player's last N matches in a format. is_likely_keeper: the scorecards
-- don't mark the keeper, so it is the player in the XI with the most
-- stumpings that season (catches break ties), and false for everyone in
-- an XI where nobody has a stumping. It reads stumpings as evidence, not
-- a record of who kept.
--
-- Form. form_weight halves every form_half_life_matches matches back in
-- the format (var, default 5): the latest match counts 1, five matches
-- earlier 0.5, ten earlier 0.25. The mf_*_w columns are the Match Factor
-- ingredients times that weight, which the semantic view pools exactly
-- like the season figure (same +1 blend), so form is a recency-weighted
-- Match Factor that balances recent matches against the longer run
-- instead of judging on the last few alone. It carries across seasons.

with roster as (

    select match_id, player_id, team_id from {{ ref('fact_batting') }}
    union
    select match_id, player_id, team_id from {{ ref('fact_bowling') }}

),

batting_agg as (

    select
        match_id,
        player_id,
        sum(runs) as total_runs,
        sum(balls_faced) as total_balls_faced,
        sum(fours) as total_fours,
        sum(sixes) as total_sixes,
        sum(case when dismissal_type not in ('NOT_OUT', 'DID_NOT_BAT', 'RETIRED_HURT') then 1 else 0 end) as dismissals,
        sum(case when runs >= 100 then 1 else 0 end) as centuries,
        sum(case when runs >= 50 and runs < 100 then 1 else 0 end) as half_centuries,
        max(batting_match_factor) as batting_match_factor,
        -- first-innings slot: a nightwatchman or reshuffle in the second
        -- innings doesn't change where the player was picked to bat. NULL
        -- (via the left join) when the side never batted, e.g. an
        -- abandoned match where only the opposition got an innings.
        min_by(batting_position, team_innings_number) as batting_position,
        min_by(batting_order_role, team_innings_number) as batting_order_role
    from {{ ref('fact_batting') }}
    group by 1, 2

),

bowling_agg as (

    select
        match_id,
        player_id,
        sum(overs) as total_overs_naive,
        sum(balls_bowled) as total_balls_bowled,
        sum(runs_conceded) as total_runs_conceded,
        sum(wickets) as total_wickets,
        sum(case when wickets >= 5 then 1 else 0 end) as five_wicket_hauls,
        max(bowling_match_factor) as bowling_match_factor
    from {{ ref('fact_bowling') }}
    group by 1, 2

),

mf_batting as (

    select
        m.match_id,
        pl.player_id,
        bmf.own_runs,
        bmf.own_dismissals,
        bmf.peer_runs,
        bmf.peer_dismissals
    from {{ ref('int_batting_match_factor') }} bmf
    join {{ ref('dim_match') }} m on bmf.source_file_name = m.source_file_name
    join {{ ref('dim_player') }} pl on bmf.player_name = pl.player_name

),

mf_bowling as (

    select
        m.match_id,
        pl.player_id,
        bomf.own_runs_conceded,
        bomf.own_wickets,
        bomf.peer_runs_conceded,
        bomf.peer_wickets
    from {{ ref('int_bowling_match_factor') }} bomf
    join {{ ref('dim_match') }} m on bomf.source_file_name = m.source_file_name
    join {{ ref('dim_player') }} pl on bomf.player_name = pl.player_name

),

fielding_agg as (

    select
        match_id,
        fielder_id as player_id,
        sum(case when dismissal_type = 'CAUGHT' then 1 else 0 end) as catches,
        sum(case when dismissal_type = 'STUMPED' then 1 else 0 end) as stumpings
    from {{ ref('fact_fielding') }}
    where fielder_id is not null
    group by 1, 2

),

season_keeping as (

    select
        fi.player_id,
        m.season,
        sum(fi.stumpings) as season_stumpings,
        sum(fi.catches) as season_catches
    from fielding_agg fi
    join {{ ref('dim_match') }} m on fi.match_id = m.match_id
    group by 1, 2

),

summary as (

    select
        r.match_id,
        r.player_id,
        r.team_id,
        case
            when r.team_id = m.home_team_id then m.away_team_id
            else m.home_team_id
        end as opposition_team_id,
        ba.total_runs,
        ba.total_balls_faced,
        ba.total_fours,
        ba.total_sixes,
        coalesce(ba.dismissals, 0) as dismissals,
        coalesce(ba.centuries, 0) as centuries,
        coalesce(ba.half_centuries, 0) as half_centuries,
        ba.batting_match_factor,
        bw.total_overs_naive,
        bw.total_runs_conceded,
        bw.total_wickets,
        coalesce(bw.five_wicket_hauls, 0) as five_wicket_hauls,
        bw.bowling_match_factor,
        mb.own_runs as mf_bat_own_runs,
        mb.own_dismissals as mf_bat_own_dismissals,
        mb.peer_runs as mf_bat_peer_runs,
        mb.peer_dismissals as mf_bat_peer_dismissals,
        mw.own_runs_conceded as mf_bowl_own_runs_conceded,
        mw.own_wickets as mf_bowl_own_wickets,
        mw.peer_runs_conceded as mf_bowl_peer_runs_conceded,
        mw.peer_wickets as mf_bowl_peer_wickets,
        coalesce(fi.catches, 0) as catches,
        coalesce(fi.stumpings, 0) as stumpings,
        (r.player_id = m.man_of_the_match_id) as is_man_of_the_match,
        ba.batting_position,
        ba.batting_order_role,
        bw.total_balls_bowled,
        dense_rank() over (
            partition by r.team_id, m.match_format
            order by m.match_date desc, m.match_id desc
        ) as team_match_recency_rank,
        row_number() over (
            partition by r.player_id, m.match_format
            order by m.match_date desc, m.match_id desc
        ) as player_match_recency_rank,
        coalesce(sk.season_stumpings, 0) as season_stumpings,
        coalesce(sk.season_catches, 0) as season_catches
    from roster r
    join {{ ref('dim_match') }} m on r.match_id = m.match_id
    left join season_keeping sk on r.player_id = sk.player_id and m.season = sk.season
    left join batting_agg ba on r.match_id = ba.match_id and r.player_id = ba.player_id
    left join bowling_agg bw on r.match_id = bw.match_id and r.player_id = bw.player_id
    left join mf_batting mb on r.match_id = mb.match_id and r.player_id = mb.player_id
    left join mf_bowling mw on r.match_id = mw.match_id and r.player_id = mw.player_id
    left join fielding_agg fi on r.match_id = fi.match_id and r.player_id = fi.player_id

)

select
    * exclude (season_stumpings, season_catches),
    power(0.5, (player_match_recency_rank - 1) / {{ var('form_half_life_matches') }}) as form_weight,
    mf_bat_own_runs * form_weight as mf_bat_own_runs_w,
    mf_bat_own_dismissals * form_weight as mf_bat_own_dismissals_w,
    mf_bat_peer_runs * form_weight as mf_bat_peer_runs_w,
    mf_bat_peer_dismissals * form_weight as mf_bat_peer_dismissals_w,
    mf_bowl_own_runs_conceded * form_weight as mf_bowl_own_runs_conceded_w,
    mf_bowl_own_wickets * form_weight as mf_bowl_own_wickets_w,
    mf_bowl_peer_runs_conceded * form_weight as mf_bowl_peer_runs_conceded_w,
    mf_bowl_peer_wickets * form_weight as mf_bowl_peer_wickets_w,
    season_stumpings > 0
        and row_number() over (
            partition by match_id, team_id
            order by season_stumpings desc, season_catches desc, player_id
        ) = 1 as is_likely_keeper
from summary
