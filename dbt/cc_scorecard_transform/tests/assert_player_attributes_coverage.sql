-- Warns while regulars in the latest season (3+ matches) have no row in
-- seeds/player_attributes, so new players (youth players especially)
-- show up on the next build. models/maintenance/player_attributes_todo
-- lists them, ready to fill in.
{{ config(severity='warn') }}

select player_name, teams, roles, matches
from {{ ref('player_attributes_todo') }}
where matches >= 3
