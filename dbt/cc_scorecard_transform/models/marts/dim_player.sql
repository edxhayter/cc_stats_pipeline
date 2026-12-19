-- Natural key is the resolved player_name. Scorecards print only initial
-- + surname, so a printed name can belong to two players (Sri Lanka's two
-- K Mendis; O Robinson of Durham and of Sussex). int_batting_rows,
-- int_bowling_rows and int_result resolve those through
-- seeds/player_name_overrides before they reach here, giving each player
-- a distinct name, e.g. "K Mendis (Kusal)", "O Robinson (Durham)".
-- tests/assert_no_new_player_name_clashes.sql flags new collisions.

with all_players as (

    select player_name from {{ ref('int_batting_rows') }}
    union
    select player_name from {{ ref('int_bowling_rows') }}
    union
    select man_of_the_match as player_name
    from {{ ref('int_result') }}
    where man_of_the_match is not null

)

-- bowling_type, bowling_arm, batting_hand and england_qualified are
-- real-world facts from seeds/player_attributes, NULL where the seed has
-- no row for the player yet.
select
    {{ dbt_utils.generate_surrogate_key(['p.player_name']) }} as player_id,
    p.player_name,
    a.bowling_type,
    a.bowling_arm,
    a.batting_hand,
    a.england_qualified
from all_players p
left join {{ ref('player_attributes') }} a on p.player_name = a.player_name
