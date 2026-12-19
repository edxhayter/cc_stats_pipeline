-- Grain: player x season x match_format. What a player does in a format,
-- derived from where they bat, how much they bowl and whether they keep,
-- so selection questions ("who are Hampshire's T20 bowling options?",
-- "is the XI balanced?") can read a role instead of re-deriving it.
--
-- primary_role, in order of precedence:
--   WICKETKEEPER  likely keeper (fact_player_match_summary.is_likely_keeper)
--                 in at least half their matches
--   ALL_ROUNDER   a regular bowler who usually bats in the top seven
--   BOWLER        a regular bowler who usually bats 8-11, or anyone who
--                 usually bats 9-11 (a tailender picked to bowl, even if
--                 they didn't get a bowl in a short sample)
--   BATTER        everyone else
-- A regular bowler bowled in at least half their matches and, when they
-- bowled, sent down at least 8% of their side's balls on average. A full
-- T20 allocation is 20%, and a fifth Test bowler gets about 10%;
-- part-timers who turn their arm over now and then sit around 5-6%.
-- Checked against England's Test side and Hampshire's T20 side.
--
-- Roles describe the season's evidence, so they move with the player:
-- a batter who starts bowling becomes an all-rounder. main_team_id is the
-- team they played this format for most often (a player can appear for
-- more than one, e.g. on loan).

with matches as (

    select
        s.player_id,
        s.team_id,
        s.match_id,
        m.season,
        m.match_format,
        s.batting_position,
        s.batting_order_role,
        s.total_balls_bowled,
        s.is_likely_keeper
    from {{ ref('fact_player_match_summary') }} s
    join {{ ref('dim_match') }} m on s.match_id = m.match_id

),

team_balls as (

    select match_id, team_id, sum(balls_bowled) as team_balls_bowled
    from {{ ref('fact_bowling') }}
    group by 1, 2

),

innings as (

    select
        b.player_id,
        m.season,
        m.match_format,
        count(*) as innings_batted
    from {{ ref('fact_batting') }} b
    join {{ ref('dim_match') }} m on b.match_id = m.match_id
    where b.dismissal_type <> 'DID_NOT_BAT'
    group by 1, 2, 3

),

profile as (

    select
        x.player_id,
        x.season,
        x.match_format,
        mode(x.team_id) as main_team_id,
        count(*) as matches,
        mode(x.batting_position) as usual_batting_position,
        mode(x.batting_order_role) as usual_batting_order_role,
        count_if(x.total_balls_bowled > 0) as matches_bowled,
        sum(x.total_balls_bowled) as balls_bowled,
        round(avg(case
            when x.total_balls_bowled > 0
                then x.total_balls_bowled / nullif(tb.team_balls_bowled, 0)
        end) * 100, 1) as pct_of_team_balls_when_bowled,
        count_if(x.is_likely_keeper) as matches_as_likely_keeper
    from matches x
    left join team_balls tb on x.match_id = tb.match_id and x.team_id = tb.team_id
    group by 1, 2, 3

)

select
    p.player_id,
    p.season,
    p.match_format,
    p.main_team_id,
    p.matches,
    coalesce(i.innings_batted, 0) as innings_batted,
    p.usual_batting_position,
    p.usual_batting_order_role,
    p.matches_bowled,
    p.balls_bowled,
    p.pct_of_team_balls_when_bowled,
    p.matches_as_likely_keeper,
    case
        when p.matches_as_likely_keeper * 2 >= p.matches then 'WICKETKEEPER'
        when p.matches_bowled * 2 >= p.matches and p.pct_of_team_balls_when_bowled >= 8
            then case when p.usual_batting_position <= 7 then 'ALL_ROUNDER' else 'BOWLER' end
        when p.usual_batting_position >= 9 then 'BOWLER'
        else 'BATTER'
    end as primary_role
from profile p
left join innings i
    on p.player_id = i.player_id
    and p.season = i.season
    and p.match_format = i.match_format
