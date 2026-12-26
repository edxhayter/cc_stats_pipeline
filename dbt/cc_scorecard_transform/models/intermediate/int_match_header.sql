-- Grain change from here on: one row per match, not per line.
-- The match_header block is always exactly 2 lines (validated against all
-- 173 files): "{Team} v {Team}" then "{Competition} - {Date}".
--
-- LIST_A is the domestic 50-over Challenge Trophy; HUNDRED is the 100 Ball
-- Trophy, whose scorecards count balls rather than overs (see
-- int_bowling_rows and int_innings_totals).

with header_lines as (

    select
        source_file_name,
        row_number() over (
            partition by source_file_name order by source_file_row_number
        ) as line_number,
        trim(raw_line) as content
    from {{ ref('stg_row_classification') }}
    where row_type = 'match_header_data'

),

pivoted as (

    select
        source_file_name,
        max(case when line_number = 1 then content end) as team_line,
        max(case when line_number = 2 then content end) as competition_date_line
    from header_lines
    group by source_file_name

),

-- Limited-overs scorecards print the format in the bowling header: dots
-- ("O D R W Econ") in 20-over cricket, maidens ("O M R W Econ") in 50-over
-- cricket. International tournaments use this to pick T20I or ODI, so a
-- new tournament name needs no new format rule.
bowling_style as (

    select
        source_file_name,
        max(case when regexp_like(trim(raw_line), '^O\\s+D\\s.*') then 1 else 0 end) = 1 as prints_dots
    from {{ ref('stg_row_classification') }}
    where row_type = 'bowling_header'
    group by source_file_name

),

with_format as (

    select
        p.source_file_name,
        trim(split_part(p.team_line, ' v ', 1)) as home_team,
        trim(split_part(p.team_line, ' v ', 2)) as away_team,
        p.competition_date_line,
        regexp_substr(p.competition_date_line, '[0-9]{1,2} [A-Za-z]+ [0-9]{4}$') as match_date_string,
        trim(
            regexp_replace(p.competition_date_line, '\\s*-\\s*[0-9]{1,2} [A-Za-z]+ [0-9]{4}$', '')
        ) as competition_portion,
        -- Multi-team international tournaments, header
        -- "{Tournament} - {Stage} - {Date}", for example
        -- "Asia Trophy - Super Four - 13 Sep 2027". The World Cup names are
        -- a guess before the first such file arrives; extend the list if a
        -- new tournament shows up as UNKNOWN.
        regexp_like(
            p.competition_date_line,
            '.*(World Cup|World T20|World Twenty20|Champions Trophy|Asia Trophy|Asia Cup).*',
            'i'
        ) as is_international_tournament,
        case
            when is_international_tournament and b.prints_dots then 'T20I'
            when is_international_tournament then 'ODI'
            when p.competition_date_line ilike '%Test Match%' then 'TEST'
            -- "Test Championship Final - 26 Jun 2027": a one-off Test.
            when p.competition_date_line ilike 'Test Championship%' then 'TEST'
            when p.competition_date_line ilike '%One Day International%' then 'ODI'
            when p.competition_date_line ilike '%20 Over International%' then 'T20I'
            when p.competition_date_line ilike '%20 Over Trophy%' then 'T20'
            when p.competition_date_line ilike '%FC League%' then 'FC_LEAGUE'
            when p.competition_date_line ilike '%Challenge Trophy%' then 'LIST_A'
            when p.competition_date_line ilike '%100 Ball Trophy%' then 'HUNDRED'
            else 'UNKNOWN'
        end as match_format
    from pivoted p
    left join bowling_style b on p.source_file_name = b.source_file_name

)

select
    source_file_name,
    home_team,
    away_team,
    to_date(match_date_string, 'DD Mon YYYY') as match_date,
    match_format,
    -- Tournaments: name = first part, variant = stage. Bilateral
    -- internationals keep the format's own name ("One Day International"),
    -- which dim_match uses to tell series matches from tournament matches.
    case
        when is_international_tournament then trim(split_part(competition_portion, ' - ', 1))
        when match_format in ('FC_LEAGUE', 'T20', 'LIST_A', 'HUNDRED')
            then trim(split_part(competition_portion, ' - ', 1))
        when match_format = 'TEST' and competition_portion ilike 'Test Championship%'
            then 'Test Championship'
        when match_format = 'TEST' then 'Test Match'
        when match_format = 'ODI' then 'One Day International'
        when match_format = 'T20I' then '20 Over International'
        else null
    end as competition_name,
    case
        when is_international_tournament
            then nullif(trim(split_part(competition_portion, ' - ', 2)), '')
        when match_format in ('FC_LEAGUE', 'T20', 'LIST_A')
            then trim(split_part(competition_portion, ' - ', 2))
        when match_format = 'HUNDRED'
            then nullif(trim(split_part(competition_portion, ' - ', 2)), '')
        when match_format = 'TEST' and competition_portion ilike 'Test Championship%'
            then trim(regexp_replace(competition_portion, '^Test Championship\\s*', ''))
        when match_format = 'TEST'
            then trim(regexp_replace(competition_portion, '\\s*Test Match\\s*', ' '))
        when match_format = 'ODI'
            then trim(regexp_replace(competition_portion, '\\s*One Day International\\s*', ' '))
        when match_format = 'T20I'
            then trim(regexp_replace(competition_portion, '\\s*20 Over International\\s*', ' '))
        else null
    end as competition_variant
from with_format
