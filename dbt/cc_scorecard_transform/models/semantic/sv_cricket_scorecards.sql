-- Snowflake Semantic View for Cortex Analyst, built via the
-- Snowflake-Labs/dbt_semantic_view package (materialized='semantic_view'
-- executes CREATE SEMANTIC VIEW under the hood). References the existing
-- marts via ref() for correct dbt dependency tracking.
--
-- Scope: full star schema — dim_team, dim_player, dim_match, fact_batting,
-- fact_bowling, fact_fow, fact_partnership, fact_fielding, plus the two
-- match-summary marts (fact_player_match_summary, fact_team_match_summary).
-- Milestones live as count columns on fact_player_match_summary, not a
-- separate table. Season/competition rollups and the all-rounder composite
-- are METRICS here, not physical marts — deliberately deferred to this
-- layer (see docs/dbt-modeling-plan.md, "Rolling aggregates").
--
-- dim_team and dim_player are each referenced multiple times with
-- different aliases (role-playing dimensions) since the same physical
-- dimension plays different roles across the star schema — e.g. a team
-- can be the home team, away team, winner, batting side, or bowling side
-- depending on which relationship you're looking at.
--
-- Known simplification: fact_bowling.overs is summed as a naive decimal
-- (7.4 means 7 overs + 4 balls, not 7.4 decimal overs), so
-- total_overs_naive / economy_rate are approximations, not exact. Refine
-- later by converting to total balls bowled.
--
-- Match Factor over a period (season, competition, opposition, career) is
-- POOLED from the per-match ingredients on fact_player_match_summary
-- (mf_* facts), not averaged from the per-match factors — an average lets
-- one cheap wicket count as much as a season's work. Pooling uses the same
-- +1 blend as the per-match bowling factor (one extra wicket/dismissal at
-- the peer average), so a one-match period matches the per-match value and
-- tiny periods stay finite. Bowling is NULL with no wickets in the period.
-- See docs/dbt-modeling-plan.md, "Advanced metrics: Match Factor".
--
-- Selection support: recency ranks (innings_recency_rank,
-- spell_recency_rank, team_match_recency_rank, player_match_recency_rank)
-- turn "last five innings" and "last XI" into plain filters, and
-- fact_player_format_profile gives each player's role in a format and
-- season. Player attributes (bowling type, batting hand, England
-- qualification) are real-world facts from a seed, exposed on the player
-- aliases; NULL where not yet recorded.
--
-- all_rounder_composite is pooled batting + pooled bowling Match Factor —
-- both are peer-normalised to 1.0 = average, so >2.0 reads as "better than
-- average at both disciplines combined".

{{ config(materialized='semantic_view') }}

TABLES (
    {{ ref('dim_match') }} PRIMARY KEY (match_id),
    home_teams AS {{ ref('dim_team') }} PRIMARY KEY (team_id),
    away_teams AS {{ ref('dim_team') }} PRIMARY KEY (team_id),
    winning_teams AS {{ ref('dim_team') }} PRIMARY KEY (team_id),
    batting_teams AS {{ ref('dim_team') }} PRIMARY KEY (team_id),
    bowling_teams AS {{ ref('dim_team') }} PRIMARY KEY (team_id),
    batters AS {{ ref('dim_player') }} PRIMARY KEY (player_id),
    bowlers AS {{ ref('dim_player') }} PRIMARY KEY (player_id),
    motm_players AS {{ ref('dim_player') }} PRIMARY KEY (player_id),
    fielders AS {{ ref('dim_player') }} PRIMARY KEY (player_id),
    summary_players AS {{ ref('dim_player') }} PRIMARY KEY (player_id),
    summary_teams AS {{ ref('dim_team') }} PRIMARY KEY (team_id),
    summary_opposition_teams AS {{ ref('dim_team') }} PRIMARY KEY (team_id),
    profile_players AS {{ ref('dim_player') }} PRIMARY KEY (player_id),
    profile_teams AS {{ ref('dim_team') }} PRIMARY KEY (team_id),
    {{ ref('fact_batting') }},
    {{ ref('fact_bowling') }},
    {{ ref('fact_fow') }},
    {{ ref('fact_partnership') }},
    {{ ref('fact_fielding') }},
    {{ ref('fact_player_match_summary') }},
    {{ ref('fact_team_match_summary') }},
    {{ ref('fact_player_format_profile') }}
)

RELATIONSHIPS (
    dim_match (home_team_id) REFERENCES home_teams (team_id),
    dim_match (away_team_id) REFERENCES away_teams (team_id),
    dim_match (winning_team_id) REFERENCES winning_teams (team_id),
    dim_match (man_of_the_match_id) REFERENCES motm_players (player_id),
    fact_batting (match_id) REFERENCES dim_match (match_id),
    fact_batting (player_id) REFERENCES batters (player_id),
    fact_batting (team_id) REFERENCES batting_teams (team_id),
    fact_batting (opposition_team_id) REFERENCES bowling_teams (team_id),
    fact_bowling (match_id) REFERENCES dim_match (match_id),
    fact_bowling (player_id) REFERENCES bowlers (player_id),
    fact_bowling (team_id) REFERENCES bowling_teams (team_id),
    fact_bowling (opposition_team_id) REFERENCES batting_teams (team_id),
    fact_fow (match_id) REFERENCES dim_match (match_id),
    fact_fow (team_id) REFERENCES batting_teams (team_id),

    fact_partnership (match_id) REFERENCES dim_match (match_id),
    fact_partnership (team_id) REFERENCES batting_teams (team_id),

    fact_fielding (match_id) REFERENCES dim_match (match_id),
    fact_fielding (team_id) REFERENCES batting_teams (team_id),
    fact_fielding (batter_id) REFERENCES batters (player_id),
    fact_fielding (fielder_id) REFERENCES fielders (player_id),
    fact_fielding (bowler_id) REFERENCES bowlers (player_id),

    fact_player_match_summary (match_id) REFERENCES dim_match (match_id),
    fact_player_match_summary (player_id) REFERENCES summary_players (player_id),
    fact_player_match_summary (team_id) REFERENCES summary_teams (team_id),
    fact_player_match_summary (opposition_team_id) REFERENCES summary_opposition_teams (team_id),

    fact_team_match_summary (match_id) REFERENCES dim_match (match_id),
    fact_team_match_summary (team_id) REFERENCES summary_teams (team_id),
    fact_team_match_summary (opposition_team_id) REFERENCES summary_opposition_teams (team_id),

    fact_player_format_profile (player_id) REFERENCES profile_players (player_id),
    fact_player_format_profile (main_team_id) REFERENCES profile_teams (team_id)
)

FACTS (
    fact_batting.runs AS fact_batting.runs,
    fact_batting.balls_faced AS fact_batting.balls_faced,
    fact_batting.fours AS fact_batting.fours,
    fact_batting.sixes AS fact_batting.sixes,
    fact_batting.strike_rate AS fact_batting.strike_rate,
    fact_batting.pct_of_team_innings_runs AS fact_batting.pct_of_team_innings_runs,

    fact_bowling.overs AS fact_bowling.overs,
    fact_bowling.maidens AS fact_bowling.maidens,
    fact_bowling.dots_bowled AS fact_bowling.dots_bowled,
    fact_bowling.runs_conceded AS fact_bowling.runs_conceded,
    fact_bowling.wickets AS fact_bowling.wickets,
    fact_bowling.economy AS fact_bowling.economy,
    fact_bowling.pct_of_team_innings_wickets AS fact_bowling.pct_of_team_innings_wickets,
    fact_batting.batting_match_factor AS fact_batting.batting_match_factor,
    fact_bowling.bowling_match_factor AS fact_bowling.bowling_match_factor,
    fact_bowling.balls_bowled AS fact_bowling.balls_bowled,

    fact_fow.cumulative_score AS fact_fow.cumulative_score,

    fact_partnership.partnership_runs AS fact_partnership.partnership_runs,

    dim_match.result_margin_value AS dim_match.result_margin_value,

    fact_player_match_summary.total_runs AS fact_player_match_summary.total_runs,
    fact_player_match_summary.total_balls_faced AS fact_player_match_summary.total_balls_faced,
    fact_player_match_summary.total_fours AS fact_player_match_summary.total_fours,
    fact_player_match_summary.total_sixes AS fact_player_match_summary.total_sixes,
    fact_player_match_summary.dismissals AS fact_player_match_summary.dismissals,
    fact_player_match_summary.centuries AS fact_player_match_summary.centuries,
    fact_player_match_summary.half_centuries AS fact_player_match_summary.half_centuries,
    fact_player_match_summary.batting_match_factor AS fact_player_match_summary.batting_match_factor,
    fact_player_match_summary.total_overs_naive AS fact_player_match_summary.total_overs_naive,
    fact_player_match_summary.total_runs_conceded AS fact_player_match_summary.total_runs_conceded,
    fact_player_match_summary.total_wickets AS fact_player_match_summary.total_wickets,
    fact_player_match_summary.five_wicket_hauls AS fact_player_match_summary.five_wicket_hauls,
    fact_player_match_summary.bowling_match_factor AS fact_player_match_summary.bowling_match_factor,
    fact_player_match_summary.mf_bat_own_runs AS fact_player_match_summary.mf_bat_own_runs,
    fact_player_match_summary.mf_bat_own_dismissals AS fact_player_match_summary.mf_bat_own_dismissals,
    fact_player_match_summary.mf_bat_peer_runs AS fact_player_match_summary.mf_bat_peer_runs,
    fact_player_match_summary.mf_bat_peer_dismissals AS fact_player_match_summary.mf_bat_peer_dismissals,
    fact_player_match_summary.mf_bowl_own_runs_conceded AS fact_player_match_summary.mf_bowl_own_runs_conceded,
    fact_player_match_summary.mf_bowl_own_wickets AS fact_player_match_summary.mf_bowl_own_wickets,
    fact_player_match_summary.mf_bowl_peer_runs_conceded AS fact_player_match_summary.mf_bowl_peer_runs_conceded,
    fact_player_match_summary.mf_bowl_peer_wickets AS fact_player_match_summary.mf_bowl_peer_wickets,
    fact_player_match_summary.catches AS fact_player_match_summary.catches,
    fact_player_match_summary.stumpings AS fact_player_match_summary.stumpings,
    fact_player_match_summary.total_balls_bowled AS fact_player_match_summary.total_balls_bowled,
    fact_player_match_summary.mf_bat_own_runs_w AS fact_player_match_summary.mf_bat_own_runs_w,
    fact_player_match_summary.mf_bat_own_dismissals_w AS fact_player_match_summary.mf_bat_own_dismissals_w,
    fact_player_match_summary.mf_bat_peer_runs_w AS fact_player_match_summary.mf_bat_peer_runs_w,
    fact_player_match_summary.mf_bat_peer_dismissals_w AS fact_player_match_summary.mf_bat_peer_dismissals_w,
    fact_player_match_summary.mf_bowl_own_runs_conceded_w AS fact_player_match_summary.mf_bowl_own_runs_conceded_w,
    fact_player_match_summary.mf_bowl_own_wickets_w AS fact_player_match_summary.mf_bowl_own_wickets_w,
    fact_player_match_summary.mf_bowl_peer_runs_conceded_w AS fact_player_match_summary.mf_bowl_peer_runs_conceded_w,
    fact_player_match_summary.mf_bowl_peer_wickets_w AS fact_player_match_summary.mf_bowl_peer_wickets_w,

    fact_player_format_profile.matches AS fact_player_format_profile.matches,
    fact_player_format_profile.innings_batted AS fact_player_format_profile.innings_batted,
    fact_player_format_profile.matches_bowled AS fact_player_format_profile.matches_bowled,
    fact_player_format_profile.balls_bowled AS fact_player_format_profile.balls_bowled,
    fact_player_format_profile.pct_of_team_balls_when_bowled AS fact_player_format_profile.pct_of_team_balls_when_bowled,
    fact_player_format_profile.matches_as_likely_keeper AS fact_player_format_profile.matches_as_likely_keeper,

    fact_team_match_summary.total_runs AS fact_team_match_summary.total_runs,
    fact_team_match_summary.total_wickets_lost AS fact_team_match_summary.total_wickets_lost,
    fact_team_match_summary.total_overs_faced_naive AS fact_team_match_summary.total_overs_faced_naive,
    fact_team_match_summary.total_runs_conceded AS fact_team_match_summary.total_runs_conceded,
    fact_team_match_summary.total_wickets_taken AS fact_team_match_summary.total_wickets_taken
)

DIMENSIONS (
    dim_match.match_date AS dim_match.match_date,
    dim_match.season AS dim_match.season,
    dim_match.competition_name AS dim_match.competition_name,
    dim_match.competition_variant AS dim_match.competition_variant,
    dim_match.match_format AS dim_match.match_format,
    dim_match.result_type AS dim_match.result_type,
    dim_match.result_margin_type AS dim_match.result_margin_type,
    dim_match.series_name AS dim_match.series_name,
    dim_match.series_match_number AS dim_match.series_match_number,
    dim_match.series_matches_played AS dim_match.series_matches_played,
    dim_match.series_scheduled_matches AS dim_match.series_scheduled_matches,

    home_teams.team_name AS home_teams.team_name,
    away_teams.team_name AS away_teams.team_name,
    winning_teams.team_name AS winning_teams.team_name,
    batting_teams.team_name AS batting_teams.team_name,
    bowling_teams.team_name AS bowling_teams.team_name,

    batters.player_name AS batters.player_name,
    batters.batting_hand AS batters.batting_hand,
    bowlers.player_name AS bowlers.player_name,
    bowlers.bowling_type AS bowlers.bowling_type,
    bowlers.bowling_arm AS bowlers.bowling_arm,
    motm_players.player_name AS motm_players.player_name,

    fact_batting.team_innings_number AS fact_batting.team_innings_number,
    fact_batting.match_innings_sequence AS fact_batting.match_innings_sequence,
    fact_batting.batting_position AS fact_batting.batting_position,
    fact_batting.batting_order_role AS fact_batting.batting_order_role,
    fact_batting.dismissal_type AS fact_batting.dismissal_type,
    fact_batting.innings_recency_rank AS fact_batting.innings_recency_rank,

    fact_bowling.team_innings_number AS fact_bowling.team_innings_number,
    fact_bowling.match_innings_sequence AS fact_bowling.match_innings_sequence,
    fact_bowling.spell_recency_rank AS fact_bowling.spell_recency_rank,

    fact_fow.wicket_number AS fact_fow.wicket_number,

    fact_partnership.team_innings_number AS fact_partnership.team_innings_number,
    fact_partnership.partnership_number AS fact_partnership.partnership_number,
    fact_partnership.is_unbroken AS fact_partnership.is_unbroken,

    fact_fielding.dismissal_type AS fact_fielding.dismissal_type,
    fact_fielding.caught_and_bowled AS fact_fielding.caught_and_bowled,
    fielders.player_name AS fielders.player_name,

    summary_players.player_name AS summary_players.player_name,
    summary_players.bowling_type AS summary_players.bowling_type,
    summary_players.bowling_arm AS summary_players.bowling_arm,
    summary_players.batting_hand AS summary_players.batting_hand,
    summary_players.england_qualified AS summary_players.england_qualified,
    summary_teams.team_name AS summary_teams.team_name,
    summary_opposition_teams.team_name AS summary_opposition_teams.team_name,
    fact_player_match_summary.is_man_of_the_match AS fact_player_match_summary.is_man_of_the_match,
    fact_player_match_summary.batting_position AS fact_player_match_summary.batting_position,
    fact_player_match_summary.batting_order_role AS fact_player_match_summary.batting_order_role,
    fact_player_match_summary.is_likely_keeper AS fact_player_match_summary.is_likely_keeper,
    fact_player_match_summary.team_match_recency_rank AS fact_player_match_summary.team_match_recency_rank,
    fact_player_match_summary.player_match_recency_rank AS fact_player_match_summary.player_match_recency_rank,

    fact_player_format_profile.season AS fact_player_format_profile.season,
    fact_player_format_profile.match_format AS fact_player_format_profile.match_format,
    fact_player_format_profile.primary_role AS fact_player_format_profile.primary_role,
    fact_player_format_profile.usual_batting_position AS fact_player_format_profile.usual_batting_position,
    fact_player_format_profile.usual_batting_order_role AS fact_player_format_profile.usual_batting_order_role,
    profile_players.player_name AS profile_players.player_name,
    profile_players.bowling_type AS profile_players.bowling_type,
    profile_players.bowling_arm AS profile_players.bowling_arm,
    profile_players.batting_hand AS profile_players.batting_hand,
    profile_players.england_qualified AS profile_players.england_qualified,
    profile_teams.team_name AS profile_teams.team_name,

    fact_team_match_summary.batted_first AS fact_team_match_summary.batted_first,
    fact_team_match_summary.won AS fact_team_match_summary.won
)

METRICS (
    fact_batting.total_runs AS SUM(fact_batting.runs),
    fact_batting.total_balls_faced AS SUM(fact_batting.balls_faced),
    fact_batting.total_fours AS SUM(fact_batting.fours),
    fact_batting.total_sixes AS SUM(fact_batting.sixes),
    fact_batting.dismissals AS SUM(
        CASE
            WHEN fact_batting.dismissal_type NOT IN ('NOT_OUT', 'DID_NOT_BAT', 'RETIRED_HURT') THEN 1
            ELSE 0
        END
    ),
    fact_batting.innings_count AS COUNT(fact_batting.runs),
    fact_batting.batting_average AS fact_batting.total_runs / NULLIF(fact_batting.dismissals, 0),
    fact_batting.batting_strike_rate AS fact_batting.total_runs / NULLIF(fact_batting.total_balls_faced, 0) * 100,

    fact_bowling.total_runs_conceded AS SUM(fact_bowling.runs_conceded),
    fact_bowling.total_wickets AS SUM(fact_bowling.wickets),
    fact_bowling.total_overs_naive AS SUM(fact_bowling.overs),
    fact_bowling.economy_rate AS fact_bowling.total_runs_conceded / NULLIF(fact_bowling.total_overs_naive, 0),
    fact_bowling.bowling_average AS fact_bowling.total_runs_conceded / NULLIF(fact_bowling.total_wickets, 0),
    fact_bowling.total_balls_bowled AS SUM(fact_bowling.balls_bowled),

    dim_match.matches_count AS COUNT(dim_match.match_date),

    fact_partnership.total_partnership_runs AS SUM(fact_partnership.partnership_runs),
    fact_partnership.avg_partnership_runs AS AVG(fact_partnership.partnership_runs),

    fact_fielding.total_catches AS SUM(
        CASE WHEN fact_fielding.dismissal_type = 'CAUGHT' THEN 1 ELSE 0 END
    ),
    fact_fielding.total_stumpings AS SUM(
        CASE WHEN fact_fielding.dismissal_type = 'STUMPED' THEN 1 ELSE 0 END
    ),

    fact_player_match_summary.matches_played AS COUNT(fact_player_match_summary.match_id),
    fact_player_match_summary.sum_total_runs AS SUM(fact_player_match_summary.total_runs),
    fact_player_match_summary.sum_dismissals AS SUM(fact_player_match_summary.dismissals),
    fact_player_match_summary.sum_centuries AS SUM(fact_player_match_summary.centuries),
    fact_player_match_summary.sum_five_wicket_hauls AS SUM(fact_player_match_summary.five_wicket_hauls),
    fact_player_match_summary.sum_balls_bowled AS SUM(fact_player_match_summary.total_balls_bowled),
    fact_player_match_summary.pooled_batting_match_factor AS
        ((SUM(fact_player_match_summary.mf_bat_own_runs)
            + SUM(fact_player_match_summary.mf_bat_peer_runs) / NULLIF(SUM(fact_player_match_summary.mf_bat_peer_dismissals), 0))
          / (SUM(fact_player_match_summary.mf_bat_own_dismissals) + 1))
        / NULLIF(SUM(fact_player_match_summary.mf_bat_peer_runs) / NULLIF(SUM(fact_player_match_summary.mf_bat_peer_dismissals), 0), 0),
    fact_player_match_summary.batting_match_factor_stddev AS STDDEV(fact_player_match_summary.batting_match_factor),
    fact_player_match_summary.pooled_bowling_match_factor AS
        CASE WHEN SUM(fact_player_match_summary.mf_bowl_own_wickets) > 0 THEN
            (SUM(fact_player_match_summary.mf_bowl_peer_runs_conceded) / NULLIF(SUM(fact_player_match_summary.mf_bowl_peer_wickets), 0))
            / NULLIF((SUM(fact_player_match_summary.mf_bowl_own_runs_conceded)
                + SUM(fact_player_match_summary.mf_bowl_peer_runs_conceded) / NULLIF(SUM(fact_player_match_summary.mf_bowl_peer_wickets), 0))
              / (SUM(fact_player_match_summary.mf_bowl_own_wickets) + 1), 0)
        END,
    fact_player_match_summary.bowling_match_factor_stddev AS STDDEV(fact_player_match_summary.bowling_match_factor),
    -- Form: the pooled formulas over recency-weighted ingredients (see
    -- fact_player_match_summary.form_weight). Filter to one format: the
    -- weights count back within a format.
    fact_player_match_summary.form_batting_match_factor AS
        ((SUM(fact_player_match_summary.mf_bat_own_runs_w)
            + SUM(fact_player_match_summary.mf_bat_peer_runs_w) / NULLIF(SUM(fact_player_match_summary.mf_bat_peer_dismissals_w), 0))
          / (SUM(fact_player_match_summary.mf_bat_own_dismissals_w) + 1))
        / NULLIF(SUM(fact_player_match_summary.mf_bat_peer_runs_w) / NULLIF(SUM(fact_player_match_summary.mf_bat_peer_dismissals_w), 0), 0),
    fact_player_match_summary.form_bowling_match_factor AS
        CASE WHEN SUM(fact_player_match_summary.mf_bowl_own_wickets_w) > 0 THEN
            (SUM(fact_player_match_summary.mf_bowl_peer_runs_conceded_w) / NULLIF(SUM(fact_player_match_summary.mf_bowl_peer_wickets_w), 0))
            / NULLIF((SUM(fact_player_match_summary.mf_bowl_own_runs_conceded_w)
                + SUM(fact_player_match_summary.mf_bowl_peer_runs_conceded_w) / NULLIF(SUM(fact_player_match_summary.mf_bowl_peer_wickets_w), 0))
              / (SUM(fact_player_match_summary.mf_bowl_own_wickets_w) + 1), 0)
        END,
    fact_player_match_summary.all_rounder_composite AS
        fact_player_match_summary.pooled_batting_match_factor + fact_player_match_summary.pooled_bowling_match_factor,

    fact_team_match_summary.matches_played AS COUNT(fact_team_match_summary.match_id),
    fact_team_match_summary.wins AS SUM(CASE WHEN fact_team_match_summary.won THEN 1 ELSE 0 END),
    fact_team_match_summary.sum_total_runs AS SUM(fact_team_match_summary.total_runs),
    fact_team_match_summary.sum_total_wickets_taken AS SUM(fact_team_match_summary.total_wickets_taken)
)

-- Curated question+SQL pairs that improve Cortex Analyst's accuracy on the
-- question shapes users actually ask. Two rules, both easy to get wrong:
--   1. SQL references the LOGICAL table names declared in TABLES above
--      (fact_batting, batters, winning_teams, ...), not physical tables via
--      ref() — per Snowflake's semantic view docs. Role-playing aliases make
--      this read naturally (JOIN batters, JOIN bowlers, JOIN fielders).
--   2. QUESTION names the same concrete values the SQL filters on. A generic
--      "a specific player" question paired with SQL hardcoding 'N Gubbins'
--      teaches the model the wrong mapping.
-- Each SQL was validated by running its physical-table equivalent against
-- the dev marts. The data is the full 173-match 2026 season, so career
-- totals here differ from the single-match Ham v Glm numbers in the docs.
AI_VERIFIED_QUERIES (
    batting_average_for_player AS (
        QUESTION 'What is N Gubbins'' batting average?'
        SQL 'SELECT b.player_name, SUM(fb.runs) AS total_runs, SUM(CASE WHEN fb.dismissal_type NOT IN (''NOT_OUT'', ''DID_NOT_BAT'', ''RETIRED_HURT'') THEN 1 ELSE 0 END) AS dismissals, SUM(fb.runs) / NULLIF(SUM(CASE WHEN fb.dismissal_type NOT IN (''NOT_OUT'', ''DID_NOT_BAT'', ''RETIRED_HURT'') THEN 1 ELSE 0 END), 0) AS batting_average FROM fact_batting AS fb JOIN batters AS b ON fb.player_id = b.player_id WHERE b.player_name = ''N Gubbins'' GROUP BY b.player_name'
    ),
    wickets_and_economy_for_bowler AS (
        QUESTION 'How many wickets has B Kellaway taken, and what is his economy rate?'
        SQL 'SELECT bo.player_name, SUM(bw.wickets) AS total_wickets, SUM(bw.runs_conceded) / NULLIF(SUM(bw.overs), 0) AS economy_rate FROM fact_bowling AS bw JOIN bowlers AS bo ON bw.player_id = bo.player_id WHERE bo.player_name = ''B Kellaway'' GROUP BY bo.player_name'
    ),
    match_result_and_motm AS (
        QUESTION 'Who won the match between Hampshire and Glamorgan on 1 May 2026, by what margin, and who was man of the match?'
        SQL 'SELECT wt.team_name AS winning_team, m.result_margin_type, m.result_margin_value, mp.player_name AS man_of_the_match FROM dim_match AS m JOIN home_teams AS ht ON m.home_team_id = ht.team_id JOIN away_teams AS at ON m.away_team_id = at.team_id LEFT JOIN winning_teams AS wt ON m.winning_team_id = wt.team_id LEFT JOIN motm_players AS mp ON m.man_of_the_match_id = mp.player_id WHERE ht.team_name = ''Hampshire'' AND at.team_name = ''Glamorgan'' AND m.match_date = ''2026-05-01'''
    ),
    batting_match_factor_for_player AS (
        QUESTION 'What was F Middleton''s batting Match Factor on 1 May 2026?'
        SQL 'SELECT DISTINCT b.player_name, m.match_date, fb.batting_match_factor FROM fact_batting AS fb JOIN batters AS b ON fb.player_id = b.player_id JOIN dim_match AS m ON fb.match_id = m.match_id WHERE b.player_name = ''F Middleton'' AND m.match_date = ''2026-05-01'''
    ),
    bowling_match_factor_for_bowler AS (
        QUESTION 'What was B Kellaway''s bowling Match Factor on 1 May 2026?'
        SQL 'SELECT DISTINCT bo.player_name, m.match_date, bw.bowling_match_factor FROM fact_bowling AS bw JOIN bowlers AS bo ON bw.player_id = bo.player_id JOIN dim_match AS m ON bw.match_id = m.match_id WHERE bo.player_name = ''B Kellaway'' AND m.match_date = ''2026-05-01'''
    ),
    partnerships_for_team_in_match AS (
        QUESTION 'What were Hampshire''s batting partnerships on 1 May 2026?'
        SQL 'SELECT t.team_name, fp.team_innings_number, fp.partnership_number AS wicket, fp.partnership_runs, fp.is_unbroken FROM fact_partnership AS fp JOIN batting_teams AS t ON fp.team_id = t.team_id JOIN dim_match AS m ON fp.match_id = m.match_id WHERE t.team_name = ''Hampshire'' AND m.match_date = ''2026-05-01'' ORDER BY fp.team_innings_number, fp.partnership_number'
    ),
    fielding_stats_for_player AS (
        QUESTION 'How many catches and stumpings has F Middleton taken?'
        SQL 'SELECT f.player_name, SUM(CASE WHEN ff.dismissal_type = ''CAUGHT'' THEN 1 ELSE 0 END) AS catches, SUM(CASE WHEN ff.dismissal_type = ''STUMPED'' THEN 1 ELSE 0 END) AS stumpings FROM fact_fielding AS ff JOIN fielders AS f ON ff.fielder_id = f.player_id WHERE f.player_name = ''F Middleton'' GROUP BY f.player_name'
    ),
    best_all_rounders AS (
        QUESTION 'Who are the top 10 all-rounders, combining batting and bowling Match Factor, among players who batted and bowled in at least 5 matches?'
        SQL 'SELECT sp.player_name, ((SUM(fpms.mf_bat_own_runs) + SUM(fpms.mf_bat_peer_runs) / NULLIF(SUM(fpms.mf_bat_peer_dismissals), 0)) / (SUM(fpms.mf_bat_own_dismissals) + 1)) / NULLIF(SUM(fpms.mf_bat_peer_runs) / NULLIF(SUM(fpms.mf_bat_peer_dismissals), 0), 0) AS pooled_batting_match_factor, CASE WHEN SUM(fpms.mf_bowl_own_wickets) > 0 THEN (SUM(fpms.mf_bowl_peer_runs_conceded) / NULLIF(SUM(fpms.mf_bowl_peer_wickets), 0)) / NULLIF((SUM(fpms.mf_bowl_own_runs_conceded) + SUM(fpms.mf_bowl_peer_runs_conceded) / NULLIF(SUM(fpms.mf_bowl_peer_wickets), 0)) / (SUM(fpms.mf_bowl_own_wickets) + 1), 0) END AS pooled_bowling_match_factor, (((SUM(fpms.mf_bat_own_runs) + SUM(fpms.mf_bat_peer_runs) / NULLIF(SUM(fpms.mf_bat_peer_dismissals), 0)) / (SUM(fpms.mf_bat_own_dismissals) + 1)) / NULLIF(SUM(fpms.mf_bat_peer_runs) / NULLIF(SUM(fpms.mf_bat_peer_dismissals), 0), 0)) + (CASE WHEN SUM(fpms.mf_bowl_own_wickets) > 0 THEN (SUM(fpms.mf_bowl_peer_runs_conceded) / NULLIF(SUM(fpms.mf_bowl_peer_wickets), 0)) / NULLIF((SUM(fpms.mf_bowl_own_runs_conceded) + SUM(fpms.mf_bowl_peer_runs_conceded) / NULLIF(SUM(fpms.mf_bowl_peer_wickets), 0)) / (SUM(fpms.mf_bowl_own_wickets) + 1), 0) END) AS all_rounder_composite FROM fact_player_match_summary AS fpms JOIN summary_players AS sp ON fpms.player_id = sp.player_id GROUP BY sp.player_name HAVING SUM(CASE WHEN fpms.mf_bat_own_runs IS NOT NULL AND fpms.mf_bowl_own_wickets IS NOT NULL THEN 1 ELSE 0 END) >= 5 ORDER BY all_rounder_composite DESC NULLS LAST LIMIT 10'
    ),
    series_results AS (
        QUESTION 'What were the results of the England v New Zealand Test series in June 2026?'
        SQL 'SELECT m.series_name, m.series_match_number, m.series_scheduled_matches, m.match_date, ht.team_name AS home_team, at.team_name AS away_team, wt.team_name AS winning_team, m.result_type, m.result_margin_type, m.result_margin_value FROM dim_match AS m JOIN home_teams AS ht ON m.home_team_id = ht.team_id JOIN away_teams AS at ON m.away_team_id = at.team_id LEFT JOIN winning_teams AS wt ON m.winning_team_id = wt.team_id WHERE m.series_name = ''England v New Zealand Test series, Jun 2026'' ORDER BY m.series_match_number'
    ),
    team_match_summary_totals AS (
        QUESTION 'What were Hampshire''s total runs, wickets lost, and result against Glamorgan on 1 May 2026?'
        SQL 'SELECT st.team_name, m.match_date, ftms.total_runs, ftms.total_wickets_lost, ftms.total_runs_conceded, ftms.total_wickets_taken, ftms.won FROM fact_team_match_summary AS ftms JOIN summary_teams AS st ON ftms.team_id = st.team_id JOIN dim_match AS m ON ftms.match_id = m.match_id WHERE st.team_name = ''Hampshire'' AND m.match_date = ''2026-05-01'''
    ),
    batting_by_position_for_player AS (
        QUESTION 'What are N Gubbins'' batting figures in each batting position?'
        SQL 'SELECT b.player_name, fb.batting_position, fb.batting_order_role, COUNT(fb.runs) AS innings, SUM(fb.runs) AS total_runs, SUM(CASE WHEN fb.dismissal_type NOT IN (''NOT_OUT'', ''DID_NOT_BAT'', ''RETIRED_HURT'') THEN 1 ELSE 0 END) AS dismissals, SUM(fb.runs) / NULLIF(SUM(CASE WHEN fb.dismissal_type NOT IN (''NOT_OUT'', ''DID_NOT_BAT'', ''RETIRED_HURT'') THEN 1 ELSE 0 END), 0) AS batting_average, SUM(fb.runs) / NULLIF(SUM(fb.balls_faced), 0) * 100 AS strike_rate FROM fact_batting AS fb JOIN batters AS b ON fb.player_id = b.player_id WHERE b.player_name = ''N Gubbins'' AND fb.dismissal_type <> ''DID_NOT_BAT'' GROUP BY b.player_name, fb.batting_position, fb.batting_order_role ORDER BY fb.batting_position'
    ),
    batting_by_order_role_for_player AS (
        QUESTION 'How does B Stokes score in the middle order compared with the lower order?'
        SQL 'SELECT b.player_name, fb.batting_order_role, COUNT(fb.runs) AS innings, SUM(fb.runs) AS total_runs, SUM(CASE WHEN fb.dismissal_type NOT IN (''NOT_OUT'', ''DID_NOT_BAT'', ''RETIRED_HURT'') THEN 1 ELSE 0 END) AS dismissals, SUM(fb.runs) / NULLIF(SUM(CASE WHEN fb.dismissal_type NOT IN (''NOT_OUT'', ''DID_NOT_BAT'', ''RETIRED_HURT'') THEN 1 ELSE 0 END), 0) AS batting_average FROM fact_batting AS fb JOIN batters AS b ON fb.player_id = b.player_id WHERE b.player_name = ''B Stokes'' AND fb.dismissal_type <> ''DID_NOT_BAT'' GROUP BY b.player_name, fb.batting_order_role ORDER BY MIN(fb.batting_position)'
    ),
    team_players_at_position AS (
        QUESTION 'Who has batted at No. 3 for Hampshire, and how have they scored there?'
        SQL 'SELECT b.player_name, COUNT(fb.runs) AS innings, SUM(fb.runs) AS total_runs, SUM(CASE WHEN fb.dismissal_type NOT IN (''NOT_OUT'', ''DID_NOT_BAT'', ''RETIRED_HURT'') THEN 1 ELSE 0 END) AS dismissals, SUM(fb.runs) / NULLIF(SUM(CASE WHEN fb.dismissal_type NOT IN (''NOT_OUT'', ''DID_NOT_BAT'', ''RETIRED_HURT'') THEN 1 ELSE 0 END), 0) AS batting_average FROM fact_batting AS fb JOIN batters AS b ON fb.player_id = b.player_id JOIN batting_teams AS bt ON fb.team_id = bt.team_id WHERE bt.team_name = ''Hampshire'' AND fb.batting_position = 3 AND fb.dismissal_type <> ''DID_NOT_BAT'' GROUP BY b.player_name ORDER BY innings DESC'
    ),
    last_xi_for_team AS (
        QUESTION 'What was Hampshire''s XI in their most recent 20 Over Trophy match?'
        SQL 'SELECT m.match_date, st.team_name, sp.player_name, fpms.batting_position, fpms.batting_order_role, fpms.is_likely_keeper, fpms.total_runs, fpms.total_balls_bowled, fpms.total_wickets FROM fact_player_match_summary AS fpms JOIN summary_players AS sp ON fpms.player_id = sp.player_id JOIN summary_teams AS st ON fpms.team_id = st.team_id JOIN dim_match AS m ON fpms.match_id = m.match_id WHERE st.team_name = ''Hampshire'' AND m.match_format = ''T20'' AND fpms.team_match_recency_rank = 1 ORDER BY fpms.batting_position'
    ),
    last_five_innings_for_player AS (
        QUESTION 'What were N Gubbins'' last five innings in the English FC League?'
        SQL 'SELECT b.player_name, m.match_date, fb.team_innings_number, fb.batting_position, fb.runs, fb.balls_faced, fb.dismissal_type FROM fact_batting AS fb JOIN batters AS b ON fb.player_id = b.player_id JOIN dim_match AS m ON fb.match_id = m.match_id WHERE b.player_name = ''N Gubbins'' AND m.match_format = ''FC_LEAGUE'' AND fb.innings_recency_rank <= 5 ORDER BY fb.innings_recency_rank'
    ),
    last_five_spells_for_bowler AS (
        QUESTION 'What were B Kellaway''s last five bowling figures in the English FC League?'
        SQL 'SELECT bo.player_name, m.match_date, bw.team_innings_number, bw.overs, bw.runs_conceded, bw.wickets FROM fact_bowling AS bw JOIN bowlers AS bo ON bw.player_id = bo.player_id JOIN dim_match AS m ON bw.match_id = m.match_id WHERE bo.player_name = ''B Kellaway'' AND m.match_format = ''FC_LEAGUE'' AND bw.spell_recency_rank <= 5 ORDER BY bw.spell_recency_rank'
    ),
    bowling_options_for_team AS (
        QUESTION 'Who are Hampshire''s T20 bowling options this season?'
        SQL 'SELECT pp.player_name, fpp.primary_role, fpp.matches, fpp.matches_bowled, fpp.pct_of_team_balls_when_bowled, fpp.usual_batting_position, pp.bowling_type, pp.bowling_arm FROM fact_player_format_profile AS fpp JOIN profile_players AS pp ON fpp.player_id = pp.player_id JOIN profile_teams AS pt ON fpp.main_team_id = pt.team_id WHERE pt.team_name = ''Hampshire'' AND fpp.match_format = ''T20'' AND fpp.season = 2026 AND fpp.primary_role IN (''BOWLER'', ''ALL_ROUNDER'') ORDER BY fpp.pct_of_team_balls_when_bowled DESC NULLS LAST'
    ),
    recent_bowling_workload AS (
        QUESTION 'How many overs have England''s bowlers bowled in the 14 days up to their latest match?'
        SQL 'SELECT sp.player_name, COUNT(fpms.match_id) AS matches, SUM(fpms.total_balls_bowled) AS balls_bowled, FLOOR(SUM(fpms.total_balls_bowled) / 6) + MOD(SUM(fpms.total_balls_bowled), 6) / 10 AS overs FROM fact_player_match_summary AS fpms JOIN summary_players AS sp ON fpms.player_id = sp.player_id JOIN summary_teams AS st ON fpms.team_id = st.team_id JOIN dim_match AS m ON fpms.match_id = m.match_id WHERE st.team_name = ''England'' AND fpms.total_balls_bowled > 0 AND m.match_date > DATEADD(day, -14, (SELECT MAX(m2.match_date) FROM fact_player_match_summary AS f2 JOIN summary_teams AS t2 ON f2.team_id = t2.team_id JOIN dim_match AS m2 ON f2.match_id = m2.match_id WHERE t2.team_name = ''England'')) GROUP BY sp.player_name ORDER BY balls_bowled DESC'
    ),
    form_vs_season_for_team AS (
        QUESTION 'Which Hampshire batters are in form in the 20 Over Trophy, compared with their season?'
        SQL 'SELECT sp.player_name, COUNT(fpms.match_id) AS matches, SUM(CASE WHEN fpms.mf_bat_own_runs IS NOT NULL THEN 1 ELSE 0 END) AS top_six_matches, ((SUM(fpms.mf_bat_own_runs) + SUM(fpms.mf_bat_peer_runs) / NULLIF(SUM(fpms.mf_bat_peer_dismissals), 0)) / (SUM(fpms.mf_bat_own_dismissals) + 1)) / NULLIF(SUM(fpms.mf_bat_peer_runs) / NULLIF(SUM(fpms.mf_bat_peer_dismissals), 0), 0) AS season_pooled_batting_match_factor, ((SUM(fpms.mf_bat_own_runs_w) + SUM(fpms.mf_bat_peer_runs_w) / NULLIF(SUM(fpms.mf_bat_peer_dismissals_w), 0)) / (SUM(fpms.mf_bat_own_dismissals_w) + 1)) / NULLIF(SUM(fpms.mf_bat_peer_runs_w) / NULLIF(SUM(fpms.mf_bat_peer_dismissals_w), 0), 0) AS form_batting_match_factor FROM fact_player_match_summary AS fpms JOIN summary_players AS sp ON fpms.player_id = sp.player_id JOIN summary_teams AS st ON fpms.team_id = st.team_id JOIN dim_match AS m ON fpms.match_id = m.match_id WHERE st.team_name = ''Hampshire'' AND m.match_format = ''T20'' AND m.season = 2026 GROUP BY sp.player_name HAVING SUM(CASE WHEN fpms.mf_bat_own_runs IS NOT NULL THEN 1 ELSE 0 END) >= 3 ORDER BY form_batting_match_factor DESC NULLS LAST'
    ),
    openers_in_most_recent_match AS (
        QUESTION 'Who opened the batting for Hampshire in their most recent 20 Over Trophy match?'
        SQL 'SELECT m.match_date, bt.team_name, fb.team_innings_number, fb.batting_position, b.player_name, fb.runs, fb.balls_faced, fb.dismissal_type FROM fact_batting AS fb JOIN batters AS b ON fb.player_id = b.player_id JOIN batting_teams AS bt ON fb.team_id = bt.team_id JOIN dim_match AS m ON fb.match_id = m.match_id WHERE bt.team_name = ''Hampshire'' AND m.match_format = ''T20'' AND fb.batting_order_role = ''OPENER'' AND m.match_date = (SELECT MAX(m2.match_date) FROM fact_batting AS fb2 JOIN batting_teams AS bt2 ON fb2.team_id = bt2.team_id JOIN dim_match AS m2 ON fb2.match_id = m2.match_id WHERE bt2.team_name = ''Hampshire'' AND m2.match_format = ''T20'') ORDER BY fb.team_innings_number, fb.batting_position'
    )
)
