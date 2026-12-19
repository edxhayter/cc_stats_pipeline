-- Warns when a printed name in seeds/player_name_overrides appears on a
-- team or date no seed row covers — every shared name at the start of a
-- season, or a clashing player joining a new side. See
-- models/maintenance/player_name_clashes_todo.
{{ config(severity='warn') }}

select * from {{ ref('player_name_clashes_todo') }}
where issue = 'UNRESOLVED'
