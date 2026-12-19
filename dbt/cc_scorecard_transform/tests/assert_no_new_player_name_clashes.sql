-- Warns when the data shows a player_name is really two players (same
-- date for two teams, or two countries). See
-- models/maintenance/player_name_clashes_todo for the rule and the fix.
{{ config(severity='warn') }}

select * from {{ ref('player_name_clashes_todo') }}
where issue = 'NEW_CLASH'
