# dbt modeling plan: cricket scorecard transform

Status: built. The staging, intermediate and mart models, the seeds and the
semantic view are in place. The Cortex Agent on top of them is live (see
the README).

In production, dbt runs in Snowflake as the `CC_SCORECARD_TRANSFORM` DBT
PROJECT (dbt Projects on Snowflake, dbt Core 1.12.3):

- The load task `SCORECARD_LINES_LOAD_TASK` runs `COPY INTO`
  `CRICKET_SCORECARDS_RAW.SCORECARD_LINES` each day at 03:00 UTC.
- The dbt task `CRICKET_SCORECARDS_DBT_BUILD_TASK` runs after the load task.
  It runs `EXECUTE DBT PROJECT ... ARGS = 'build --target prod'`. A full
  build takes about 100 seconds.
- On a merge to `main` that changes the dbt project, the GitHub workflow
  `dbt-deploy.yml` deploys the project and runs a build (see
  `docs/cicd.md`).

You can still run `dbt build` by hand for development.

The first version of this doc was the design agreed before anyone wrote a
model. Update it when the design changes, so that it continues to agree with
the built models.

## Source

`CRICKET_SCORECARDS_RAW.SCORECARD_LINES` holds one row for each raw text
line of a scorecard file. Each row also has `source_file_name`,
`source_file_row_number` and `loaded_at`. One file is one match. The format
is the same across match types, with two known structural variants:

- **Limited overs (T20, T20I, ODI, List A):** each file has 2 innings
  blocks (one for each team). In T20 and T20I files, the bowling column
  header is `O  D  R  W  Econ`, where **D is Dots**. ODI and List A files
  print `O  M  R  W  Econ`, where M is Maidens.
- **First Class / Test:** each file has 4 innings blocks (each team bats
  twice). **An innings-victory match has only 3.** The winning team's single
  innings scored more than the two completed innings of the opponent
  together, so the winning team does not bat again. 2 of 173 real files show
  this. The bowling column header is `O  M  R  W  Econ` (Maidens).

The competition/date line has seven known format variants. The first five
came from a parse of all 173 real files:

- `TEST`
- `ODI`
- `T20` (domestic "20 Over Trophy")
- `T20I` (international "20 Over International"). It has the same bracketed
  `"{ordinal} {type} (of N)"` structure as `TEST` and `ODI`. It is easy to
  miss, because at a glance it reads like domestic T20.
- `FC_LEAGUE`
- `LIST_A` (domestic 50-over "Challenge Trophy"), first seen in the Aug 2026
  files
- `HUNDRED` ("100 Ball Trophy"), first seen in the Aug 2026 files

Hundred scorecards count balls. The bowling header is `B  D  R  W  Econ`
(balls, dots, economy for each 5 balls), and totals read "(7 wkts, 100
balls)". The intermediate layer converts both to overs.balls and to economy
for each 6 balls. Thus the overs and economy in the marts compare across
formats.

Other format notes:

- Lines of `*` characters mark the block boundaries.
- Innings headers follow `"{Team} - {1st|2nd} Innings"`.
- Batting rows for players who did not come in to bat have a name and no
  stats. These rows show the squad, so the models keep them.
- The fall-of-wickets text wraps onto a second line after about 5 wickets.
  It has fewer than 10 entries if the innings did not end all out.
- Match results include an **innings victory** phrase, for example "Sussex
  won by an innings and 83 runs". This phrase is different from a plain runs
  margin. A simple parse of "won by (\d+)" does not match "an". That parse
  then gives a null margin and classifies the result as RUNS, with no error.
  2 of 173 files show this. `result_margin_type` has a dedicated `INNINGS`
  value for this case (see the Marts section).

## Layering

**Staging: strict 1:1 grain with the source (one row for each raw line).**
Staging models add annotations and do not reshape. An earlier draft had
staging models that changed the grain (one row for each batter or bowler).
Grain changes are intermediate-layer work, so the design moved them there.

- `stg_scorecard_lines`: a light rename/cast pass-through of the source.
- `stg_blocks`: adds `block_id` / `block_type` to each line with
  gaps-and-islands (a running sum of the marker-line count). `block_type` ∈
  `match_header`, `batting`, `bowling`, `fall_of_wickets`, `result`.
- `stg_row_classification`: adds `row_type` to each line in a block (data
  row / divider / extras / total / header).

**Intermediate: the parse and reshape layer.** The grain changes from one
row for each line to one structured row for each entity.

- `int_match_header`: one row per match. Teams, date, competition name and
  variant.
- `int_result`: one row per match. Winning team, margin, man of the match.
- `int_batting_rows`: one row per batter × innings × match (includes
  did-not-bat rows).
- `int_bowling_rows`: one row per bowler × innings × match.
- `int_fow_rows`: one row per wicket × innings × match (handles the line
  wrap).
- `int_innings_totals`: one row per team-innings × match. Total runs,
  wickets lost, overs faced and extras, parsed from the `Extras:`/`TOTAL:`
  lines. The contribution-to-team-% measures below need these totals. A sum
  of `int_batting_rows` for each innings is the only other source of the
  totals, and this model costs less than that recomputation.
- `int_partnerships`: one row per wicket stand × team-innings × match. Each
  row holds the runs added for one wicket, from the differences between
  consecutive fall-of-wickets scores. **No batter names** (see
  `fact_partnership` below for the reason).
  - Retired-hurt dismissals occur (`dismissal_type = RETIRED_HURT`). A
    retired batter who returns would break a "next batter in order"
    simulation.
  - In the data so far, each retired-hurt batter appears once, with "rtrd
    ht" as the final status. Thus no retired batter returned.
  - Sri Lanka's K Mendis appears twice in one innings. The first
    explanation was a retired-hurt return. The two rows are two players with
    the same printed name (see "Player identity" below).
- `int_fielding_dismissals`: one row per catch or stumping event, parsed
  from `dismissal_detail` (`"c Ingram b Kellaway"` → fielder `Ingram`;
  `"st Rizwan b Khan"` → keeper `Rizwan`). This source format does not
  credit a fielder for a run-out, so the model gives only
  `CAUGHT`/`STUMPED` rows.

The reshaped innings-grain models carry two innings numbers:

- `team_innings_number` (1/2, relative to that team)
- `match_innings_sequence` (1–4, chronological order across the whole match)

`match_innings_sequence` is the ordinal position of each `batting`/`bowling`
block pair among the block pairs in the match. It comes from the block
segmentation that `stg_blocks` already does, so it needs no separate
derivation logic.

**Marts: dimensional model and enrichment for BI and Cortex Analyst.**

The column-level spec below is explicit, so that the semantic layer on top
of these marts can be as explicit about what it exposes. Each measure shows
its aggregation rule. Some measures (strike rate, economy, Match Factor)
are ratios, and you must not sum them across rows.

### `dim_team`

| Column | Type | Notes |
|---|---|---|
| `team_id` | surrogate key | |
| `team_name` | string | natural key |

### `dim_player`

| Column | Type | Notes |
|---|---|---|
| `player_id` | surrogate key | |
| `player_name` | string | natural key: the resolved name (see "Player identity") |
| `bowling_type`, `bowling_arm`, `batting_hand`, `england_qualified` | string / boolean, nullable | real-world facts from `seeds/player_attributes`; NULL until someone records them |

### `dim_match`

`match_format` is a flat column on `dim_match`. It has no dimension table of
its own. Each match has one format, so a separate table gives no reuse and
adds a join to each query.

| Column | Type | Notes |
|---|---|---|
| `match_id` | surrogate key | |
| `source_file_name` | string | natural key. It is unique, so it avoids the collision risk of a parsed date+teams+competition key on a same-day doubleheader |
| `match_date` | date | |
| `season` | int | season of the match, April to March: 2026 covers April 2026 to March 2027 |
| `home_team_id` | FK → `dim_team` | the team listed first in the source file name/header. By convention, this is the home team |
| `away_team_id` | FK → `dim_team` | |
| `competition_name` | string | for example "English FC League", "Challenge Trophy", "20 Over Trophy", "100 Ball Trophy", "One Day International", "Test Match", "20 Over International" |
| `competition_variant` | string | for example "D1", "Mid & West", "2nd Test Match (of 2)" |
| `match_format` | string enum | `TEST` / `ODI` / `T20` / `T20I` / `FC_LEAGUE` / `LIST_A` / `HUNDRED`. dbt extracts it from the competition line. It does not derive it from the innings-block count alone. The data showed `T20I` (see the Source section). The original design had 4 values |
| `innings_per_team` | int | `1` (limited overs) or `2` (Test/FC). A simple derived flag next to `match_format`, for downstream logic that needs only the count. An innings-victory FC match still has `innings_per_team = 2` (the normal rule for the format), although one team batted once in that match. This column describes the format. It does not give the actual count for each match |
| `winning_team_id` | FK → `dim_team`, nullable | null if drawn or no result |
| `result_type` | string enum | `WIN` / `DRAW` / `TIE` / `NO_RESULT`. Real data has `DRAW` (9 of 173 files). `NO_RESULT` covers "Match abandoned" (4 files by Dec 2026) |
| `result_margin_type` | string enum, nullable | `RUNS` / `WICKETS` / `INNINGS`. The data showed `INNINGS` ("won by an innings and N runs", see the Source section). The original design did not have it |
| `result_margin_value` | number, nullable | |
| `man_of_the_match_id` | FK → `dim_player`, nullable | |
| `series_id` | surrogate key, nullable | International matches only (`TEST`/`ODI`/`T20I`): the same two teams, the same format, and no more than 30 days between consecutive matches. dbt derives it and does not parse it from `competition_variant`, because that label can be wrong. For example, the first of three Zimbabwe v Bangladesh ODIs has the label "Only". Null for domestic matches |
| `series_name` | string, nullable | home v away of the first match, format and month, for example "England v New Zealand Test series, Jun 2026" |
| `series_match_number` | int, nullable | position in the series |
| `series_matches_played` | int, nullable | matches in the series so far in the data |
| `series_scheduled_matches` | int, nullable | largest "(of N)" in the series, and at least the matches played. If this value is above `series_matches_played`, the data holds only part of the series. The other matches can be still to come, or can have no scorecard |

### `fact_batting`

Grain: batter × team-innings × match. Players who share a printed name have
separate `player_id`s (see "Player identity" below).

#### Player identity

Scorecards print only the initial and surname, and `dim_player` keys on the
name. Thus two real players with the same printed name would merge into one
player. The 2026 data has eleven such names:

- Two in the same side: Sri Lanka's K Mendis and Bangladesh's S Islam,
  listed twice in one innings.
- Nine across teams, for example O Robinson of Durham and of Sussex, and C
  Green of Australia and of Lancashire. The checks found these names
  because the name played for two teams on the same date, or for two
  countries.

`seeds/player_name_overrides.csv` maps (printed name, team, batting-position
range, date range) to a distinct name. `int_batting_rows`,
`int_bowling_rows` and `int_result` apply the map:

- Same-team pairs split by batting position (Kusal Mendis at 3, Kamindu at
  4–5). Their labels use first names. Bowling figures go to the `bowler`
  row of the pair, and stumpings go to its `keeper` row, because these
  figures have no batting position.
- A cross-team pair gets the label of the team where the player was first
  seen, for example `O Robinson (Durham)`. The player keeps that label after
  a move to a different team. A player can map from more than one team
  (`O Robinson (Sussex)` also plays for England).
- Each row covers one season (`valid_from` / `valid_to`, April to March).
  Players change teams between seasons, and nobody tracks each move. A
  mapping carried forward from last season could credit a player who moved
  to the wrong namesake, with no error. Thus each shared name is unresolved
  at the start of a new season, until you add rows from the evidence of
  that season.
- If the evidence shows the same player as last season, use the same label,
  so that the record of the player continues. Players with a unique name
  keep one record across seasons.
- Names that the models cannot resolve stay NULL, and the models do not
  guess. This applies to a catch credited by surname when both namesakes
  played, and to a man-of-the-match award when both namesakes played in the
  same match.

`models/maintenance/player_name_clashes_todo` lists the names that need a
seed row:

- `NEW_CLASH`: a name for two teams on one date, or for two countries.
- `UNRESOLVED`: a seeded name on a team or date that no seed row covers.

Two warn-level tests, `assert_no_new_player_name_clashes` and
`assert_player_name_clashes_resolved`, read this view, so each build reports
the backlog. The README gives the procedure ("Keeping reference data up to
date").

| Column | Type | Role | Notes |
|---|---|---|---|
| `match_id` | FK → `dim_match` | dimension | |
| `player_id` | FK → `dim_player` | dimension | |
| `team_id` | FK → `dim_team` | dimension | batting team |
| `opposition_team_id` | FK → `dim_team` | dimension | denormalized for convenience |
| `team_innings_number` | int (1 or 2) | dimension | the innings number **for that team** |
| `match_innings_sequence` | int (1–4) | dimension | overall chronological order of the innings **within the match**: team A's 1st = 1, team B's 1st = 2, team A's 2nd = 3, team B's 2nd = 4. Different from `team_innings_number`. Use it for follow-on/declaration-order analysis, which per-team numbering alone cannot answer |
| `batting_position` | int (1–11) | dimension | order in the scorecard listing for that innings. Did-not-bat rows keep their listed position |
| `batting_order_role` | string enum | dimension | `OPENER` (1–2) / `TOP_ORDER` (3) / `MIDDLE_ORDER` (4–6) / `LOWER_ORDER` (7–11). Middle order stops at 6 to match the top-six peer group of the batting Match Factor |
| `dismissal_type` | string enum | dimension | `CAUGHT` / `BOWLED` / `LBW` / `RUN_OUT` / `STUMPED` / `NOT_OUT` / `DID_NOT_BAT` / `RETIRED_HURT`. Same vocabulary as `fact_fielding.dismissal_type` for the shared values, because a caught dismissal is the same event in both tables. The data showed `RETIRED_HURT` (see the Source section) |
| `dismissal_detail` | string, nullable | dimension | raw dismissal text (bowler/fielder) |
| `did_not_bat` | boolean | dimension | |
| `innings_recency_rank` | int, nullable | dimension | 1 = the most recent innings of the player in this format, across all their teams and seasons, counting only innings they batted in. `innings_recency_rank <= 5` gives the last five innings. NULL for did-not-bat rows |
| `runs` | number | measure, **summable** | |
| `balls_faced` | number | measure, **summable** | |
| `fours` | number | measure, **summable** | |
| `sixes` | number | measure, **summable** | |
| `strike_rate` | number | measure, **non-additive** | `runs / balls_faced × 100`. Recompute it from summed runs and balls at query time. Do not sum or average it across rows |
| `pct_of_team_innings_runs` | number | measure, **non-additive** | `runs / int_innings_totals.total_runs` for that team-innings. Recompute it at query time from summed components. Do not average the column |
| `batting_match_factor` | number, nullable | measure, **per match only**. For a period, use the pooled metric (see the Match Factor section) | |

### `fact_bowling`

Grain: bowler × team-innings × match.

| Column | Type | Role | Notes |
|---|---|---|---|
| `match_id` | FK → `dim_match` | dimension | |
| `player_id` | FK → `dim_player` | dimension | bowler |
| `team_id` | FK → `dim_team` | dimension | bowling team |
| `opposition_team_id` | FK → `dim_team` | dimension | batting team |
| `team_innings_number` | int (1 or 2) | dimension | |
| `match_innings_sequence` | int (1–4) | dimension | see the `fact_batting` note above |
| `spell_recency_rank` | int | dimension | 1 = the most recent bowling innings of the player in this format, across all their teams and seasons. `spell_recency_rank <= 5` gives the last five spells |
| `overs` | number | measure, **not summable as stored** | stored as overs.balls: `7.4` means 7 overs + 4 balls, not a decimal fraction. Convert it to total balls before any arithmetic |
| `balls_bowled` | number | measure, **summable** | exact balls bowled (`7.4` overs = 46 balls) |
| `maidens` | number, nullable | measure, **summable** | formats other than `T20`, `T20I` and `HUNDRED` (`TEST`, `FC_LEAGUE`, `ODI`, `LIST_A`) |
| `dots_bowled` | number, nullable | measure, **summable** | `T20`, `T20I` and `HUNDRED` only. A different stat from `maidens`: do not combine the two |
| `runs_conceded` | number | measure, **summable** | |
| `wickets` | number | measure, **summable** | |
| `economy` | number | measure, **non-additive** | `runs_conceded / overs_as_decimal`. Recompute it from summed components. Do not average the column |
| `pct_of_team_innings_wickets` | number | measure, **non-additive** | `wickets / int_innings_totals.wickets_lost` for the innings of the opposition. Recompute it at query time. Do not average the column |
| `bowling_match_factor` | number, nullable | measure, **per match only**. For a period, use the pooled metric | blended own average. NULL for wicketless matches (see the Match Factor section) |

### `fact_fow`

Grain: wicket × team-innings × match.

| Column | Type | Role |
|---|---|---|
| `match_id` | FK → `dim_match` | dimension |
| `team_id` | FK → `dim_team` | dimension |
| `team_innings_number` | int (1 or 2) | dimension |
| `match_innings_sequence` | int (1–4) | dimension |
| `wicket_number` | int (1–10) | dimension |
| `cumulative_score` | number | measure, non-additive across wickets (the value is cumulative). The partnership derivation uses it |

### `fact_partnership` (implemented: wicket stands)

Grain: wicket stand × team-innings × match. Each row holds the runs added
for one wicket. There is also a row for the stand after the final wicket,
if one exists. The model reports stands by wicket ("the second-wicket stand
of 155"), **without batter names**.

**The reason for no names.** The scorecard lists the runs of each batter
and the score at each wicket. It does not show the batter who was out at
each wicket, so the pair in a stand must be inferred. The first version
assumed that the lower batting position is out first, so that the Nth stand
is positions N and N+1. That assumption is wrong if the higher position is
out first.

In the 16 Jul 2026 ODI, Jaiswal (No. 2) was out for 13 at 42. Thus Gill and
Kohli made the 155 second-wicket stand. The model said Jaiswal and Kohli,
which is not possible (13 + 100 + 5 extras = 118).

A search checked each dismissal order that agrees with the scorecard:

- The runs of each batter fit the score while that batter was in.
- The two batters of each stand, plus extras, cover the stand.
- The not-out batters are the batters left at the end.

The search showed that the old pairing was wrong for at least 1,295 of
5,382 stands. For about 38% of stands, more than one pair was possible, and
the scorecard cannot decide between them. Thus the model reports stands by
wicket only, and the agent instructions tell the agent not to name the
batters in a stand.

**The last stand.** A stand exists after the final wicket in two cases:

- Two batters finished not out (`is_unbroken`: a declaration, the target
  reached, or the overs used up).
- The team added runs before a batter retired hurt with no batter left.
  Examples: the 9-wicket innings in the 3 Jul 2026 WI v SL Test and in the
  19 Jun 2026 Ssx v Ham match.

The model detects the last stand from the not-outs. It does not use batting
positions or names, because two different batters can share a scorecard
name. For example, both of Sri Lanka's "K Mendis" played in the 25 Jun 2026
Test. They are two players, not a retired-hurt return.

The stands of each innings sum to the innings total. The test
`assert_wicket_stands_sum_to_innings_total` checks this on each build. At
the time of the build of this model, the test covered all 632 innings.

| Column | Type | Role | Notes |
|---|---|---|---|
| `match_id` | FK → `dim_match` | dimension | |
| `team_id` | FK → `dim_team` | dimension | |
| `team_innings_number` | int (1 or 2) | dimension | |
| `match_innings_sequence` | int (1–4) | dimension | |
| `partnership_number` | int (1–10) | dimension | the wicket the stand was for. 1 = opening stand |
| `is_unbroken` | boolean | dimension | the stand continued to the end of the innings (two batters not out) |
| `partnership_runs` | number | measure, **summable** | `cumulative_score` at wicket *n* minus the score at wicket *n-1*. For the last stand: the total minus the score at the last wicket |

### `fact_fielding` (implemented)

Grain: one row per catch or stumping dismissal event. dbt builds it from
`int_fielding_dismissals`. The model has no run-outs, because this source
format does not credit a fielder for them.

**Discoveries during implementation.** The original design did not expect
these items:

- The fielder/bowler credit text gives the **surname only** ("c Westley b
  Harmer"). The rest of this project uses the "Initial Surname" format. The
  model resolves the full identity from the full match roster of the
  fielding team.
- **"c & b {bowler}"** is the standard cricket notation for "caught and
  bowled": the fielder and the bowler are the same person (62 real
  occurrences). A `caught_and_bowled` boolean column (not in the original
  design) makes this explicit. Without it, the parse would try to resolve
  "&" as a name and fail with no error.
- The same surname can have **different abbreviations** in different
  fixed-width columns. For example, "R Vasconcelos" in the main tables is
  "V'oncelos" in the narrower dismissal-detail column. If an apostrophe is
  present, the model matches on the fragment after it.
- About 59 cases are **ambiguous**: two teammates with the same surname,
  for example Tom and Sam Curran. The model leaves them `NULL` and does not
  guess.

The test `assert_bowler_wickets_reconcile_with_dismissal_types`
cross-validates the dismissals against `fact_bowling`. Catches, stumpings,
bowled and LBW dismissals together equal the total wickets in
`fact_bowling`. The test leaves out run-outs, because a run-out does not
count to the wickets of the bowler.

| Column | Type | Role | Notes |
|---|---|---|---|
| `match_id` | FK → `dim_match` | dimension | |
| `team_id` | FK → `dim_team` | dimension | fielding team (the opposition of the batting team) |
| `team_innings_number` | int (1 or 2) | dimension | |
| `match_innings_sequence` | int (1–4) | dimension | |
| `fielder_id` | FK → `dim_player`, nullable | dimension | the credited catcher or stumper. Null if the surname did not resolve to one roster player |
| `bowler_id` | FK → `dim_player`, nullable | dimension | the bowler who took the wicket. Same null rule |
| `batter_id` | FK → `dim_player` | dimension | the batter dismissed |
| `dismissal_type` | string enum | dimension | `CAUGHT` or `STUMPED` only |
| `caught_and_bowled` | boolean | dimension | not in the original design. Added after the discovery of "c & b" |

The row count is the measure here: `COUNT(*)` filtered by `dismissal_type`
gives catches or stumpings. The model needs no separate numeric column.

### `fact_player_match_summary` (implemented)

Grain: one row per player per match, with batting, bowling and fielding
together. The model reads the marts `fact_batting`, `fact_bowling` and
`fact_fielding`, and not the `int_` layer. This is safe here, because no
model feeds back into this one. The Match Factor models are different (see
step 5 of the build order).

Milestone counts (`centuries`, `half_centuries`, `five_wicket_hauls`) apply
the threshold to each innings, and then sum the result across the innings
of the player in the match. They do not apply the threshold to the match
total. Validation example: L Dawson took 5 wickets across two innings (2+3),
but neither innings reached 5, so `five_wicket_hauls = 0`.

`is_man_of_the_match` is a plain boolean compare against
`dim_match.man_of_the_match_id`. The model has no invented "match-winning
knock" rule, because the game awards the MOTM and that award is already
objective. Validation against Ham v Glm: Middleton (175 = 69+106, 1 century
+ 1 half-century) and Gubbins (149 = 73+76, 2 half-centuries) are both
exact.

Count-style columns (`dismissals`, `centuries`, `five_wicket_hauls` and
others) are 0 if the player was active in that discipline but did not reach
the threshold. Raw sums (`total_wickets`, `total_runs_conceded`) stay
`NULL` if the player has no rows in that discipline (a `LEFT JOIN` miss).
Thus you can tell "did not bowl" from "bowled and took no wickets".

Selection columns:

- `batting_position` / `batting_order_role` (the slot in the first innings)
- `total_balls_bowled`
- `team_match_recency_rank` (1 = the latest match of the team in the
  format, so rank 1 gives its last XI)
- `player_match_recency_rank`
- `is_likely_keeper` (the player in the XI with the most stumpings that
  season, because the scorecards do not mark the keeper)

`form_weight` and the `mf_*_w` columns feed the form Match Factor (see
"Advanced metrics: Match Factor").

### `fact_player_format_profile` (implemented)

Grain: player × season × match format. The model gives:

- the usual batting position and role
- how often and how much the player bowls (`pct_of_team_balls_when_bowled`)
- the matches as likely keeper
- a derived `primary_role`

The `primary_role` values:

- `WICKETKEEPER`: likely keeper in half their matches or more.
- `ALL_ROUNDER`: a regular bowler who bats in the top seven.
- `BOWLER`: a regular bowler who bats at 8–11, or any player whose usual
  position is 9–11.
- `BATTER`: the other players.

A regular bowler bowled in half their matches and bowled at least 8% of the
balls of the side in those matches. The thresholds were checked against
England's Test side and Hampshire's T20 side. Patterson-White, a fifth Test
bowler, is near 10%. Part-time bowlers are at about 5–6%.

### `fact_team_match_summary` (implemented)

Grain: one row per team per match (346 rows = 173 × 2 at build time,
confirmed). `batted_first` comes from the team whose innings has
`match_innings_sequence = 1`. Each match has one such team, and the test
`assert_exactly_one_team_batted_first_per_match` enforces this.

`won` is `NULL` for a drawn or no-result match (not `FALSE`). The first
schema test draft got this wrong: 18 rows failed `not_null` (9 draws × 2
teams). The fix scoped the test to `result_type = 'WIN'` only. `NULL` is
more accurate than `FALSE` here, because in a draw neither team lost.

Validation against Ham v Glm: Hampshire scored 733 runs (376+357) and lost
19 wickets (10+9; the second innings was not all out). `runs_conceded` =
598 is the same as the Glamorgan total. `batted_first = true` agrees with
the file order.

**Rolling aggregates: no mart, by design.** The Open items decision for
Match Factor puts the rollup grain in the semantic layer. The same decision
applies to "top scorer this season", consistency/volatility (`STDDEV`) and
an all-rounder composite. Snowflake Semantic Views support `STDDEV` and
derived metrics in `METRICS`. Thus these aggregates are metrics in
`sv_cricket_scorecards` (step 8), not new physical tables. Milestones also
have no mart of their own. They are count columns in
`fact_player_match_summary`, because they have no independent grain.

**Known gaps.** The scorecard text has no toss data, no venue, and no
ball-by-ball or phase splits (powerplay/death overs). No modeling work can
get them from this source.

## Advanced metrics: Match Factor

**Implemented** as `int_batting_match_factor` / `int_bowling_match_factor`,
joined onto `fact_batting`/`fact_bowling`. Validation against the Ham v Glm
match:

- The totals agree across the rows of all players, for example
  149+861=1010 and 175+835=1010. Each row has the same match-wide top-6
  total, and each excludes the player of that row.
- The ratio math checks out by hand (74.5/41.00=1.817).
- Bowlers with zero wickets get `NULL`, not a value.
- The inverted orientation of the bowling ratio gives a *higher* factor for
  a *lower* average.

dbt calculates the factor **at match grain**, not as a career aggregate.
The calculation excludes the player from their own peer group. That
exclusion is simple to express only before the rollup across matches. The
rollup over a period (season, competition, career) occurs later, in the
semantic layer (see below). The mart has no pre-built rollup grain.

**Batting Match Factor** (per player, per match):
```
  (player's runs in this match ÷ player's dismissals in this match)
  ÷
  (sum of other top-6 batters' runs in this match, excluding the player
     ÷ sum of their dismissals, excluding the player)
```
- Peer group = the other top-6 batters in the *same match*. A match has one
  format, so the peer group has the same format.
- The calculation excludes the player from the peer-group denominator, to
  prevent circularity.
- Edge case: zero dismissals (the player was not out in each innings) →
  use total runs as the batting-average stand-in for that match.
- Edge case: the peer pool has no dismissals or no runs (each other top-6
  batter out for a duck) → **NULL**. The peer average is the divisor.

**Bowling Match Factor** (per player, per match):
```
  peer average = other bowlers' runs conceded in this match, excluding the player
                 ÷ their wickets, excluding the player

  (peer average)
  ÷
  ((player's runs conceded + peer average) ÷ (player's wickets + 1))
```
- Higher = better for both metrics. The ratio orientation is inverted
  between batting and bowling so that "higher is better" is true for both.
- **The reason for the blend:** the own average of the player gets one
  extra wicket at the peer average.
  - The original unblended ratio (peer average ÷ own average) divided by
    zero on a wickets-for-no-runs spell (J Fuller, 1-0-0-3).
  - It also made one cheap wicket an outlier (J Smith, 1 wicket for 3 runs,
    factor 13.4).
  - With the blend, Fuller's 3-0 rates 4.0, the best spell in the 2026
    season. A single cheap wicket gets about 2.
  - Across all bowling performances, the median changes little (1.10 →
    1.07), and the 95th percentile falls from 3.82 to 2.26.
  - The factor cannot be more than own wickets + 1.
  - A floor on the runs (for example 0.1) was rejected. It fixes only the
    zero-run case, and it makes Fuller about 400.
- Edge case: the player took zero wickets in the match → the factor is
  **NULL** for that match (undefined, not zero). The factor is also NULL if
  the peer pool took no wickets or conceded no runs.
- Discipline segmentation (pace vs. spin peer groups): **deferred for v1**.
  The scorecards do not give the bowling style. The `bowling_type` column in
  `seeds/player_attributes` can supply it, but you fill that seed by hand
  and the Match Factor models do not use it yet. Revisit the split if the
  mixed peer group gives too much noise.

**Over a period: pooled values.** An average of the per-match factors gives
a one-over cameo the same weight as a full workload. Instead,
`fact_player_match_summary` carries the ingredients of each match:

- `mf_bat_*`: own and peer runs and dismissals
- `mf_bowl_*`: own and peer runs conceded and wickets

The peer group still excludes the player, at match grain. The semantic view
pools the ingredients over the slice that a question implies (season,
competition, format, opposition, career):
```
  pooled bowling = P ÷ ((Σ own runs conceded + P) ÷ (Σ own wickets + 1)),
                   P = Σ peer runs conceded ÷ Σ peer wickets
  pooled batting = ((Σ own runs + Q) ÷ (Σ own dismissals + 1)) ÷ Q,
                   Q = Σ peer runs ÷ Σ peer dismissals
```
With the same +1 blend, a one-match period gives the per-match bowling
factor, and a period with one or two wickets stays finite. Over a season,
the effect of the blend becomes small. Pooled bowling is NULL if the period
has no wickets. It includes wicketless matches (their runs conceded). A
per-match average dropped those matches with no error.

The metrics are `pooled_batting_match_factor`,
`pooled_bowling_match_factor` and `all_rounder_composite` (their sum). The
`STDDEV` of the per-match factors stays as the consistency measure.

The per-match batting factor still uses the original stand-in for players
who were not dismissed. The decision to move it to the same blend is open
(see Open items).

### Form Match Factor

The season figure can hide a player whose form has dropped or improved. The
last five innings are too few to choose a player on. The form Match Factor
sits between the two. It uses the same pooled formula and +1 blend as the
season figure, with ingredients weighted by recency:

`form_weight = 0.5 ^ ((player_match_recency_rank - 1) / form_half_life_matches)`

With the default half-life of 5 matches, the latest match counts 1, the
match five back counts 0.5, and the match ten back counts 0.25. The count
goes back within one format and continues across seasons, so it does not
reset each April.

`form_half_life_matches` is a dbt var (default 5 in `dbt_project.yml`). A
lower value gives more weight to recent matches. A higher value moves the
figure towards the long run. The selector skill shows form next to the
season figure, and uses the gap between the two (rising, dipping) to judge
the player.

## Conventions

- **Materialization:** `dbt_project.yml` sets the materialization for each
  folder, so that most models need no config of their own.
  - Staging and intermediate models are `view`s. They cost little, show the
    latest raw data, and use no storage for annotation and reshape logic.
  - Marts are `table`s, because BI and Cortex Analyst query them many
    times.
  - The maintenance models in `models/maintenance` use the dbt default
    (`view`).
  - This is the standard dbt layering convention.
- **Surrogate keys:** a hash of the natural key of each model
  (`dbt_utils.generate_surrogate_key`), not a sequence. Thus keys stay
  stable across full refreshes and do not depend on load order.

## Testing strategy

The tests make the gaps-and-islands parse trustworthy beyond "looks right
on three sample files". Write them together with the models.

- **Row-count reconciliation:** the singular tests
  `assert_stg_blocks_row_count_matches_source` and
  `assert_stg_row_classification_row_count_matches_source` assert that the
  staging models keep the exact row count of `stg_scorecard_lines` for each
  file. Staging must not drop or duplicate raw lines. It only annotates
  them.
- **Standard dbt tests** on the marts: `unique`/`not_null` on surrogate and
  natural keys, and `relationships` tests for each FK → dimension.
- **Cross-validation test:** `assert_bowler_wickets_reconcile_with_dismissal_types`
  asserts that the total of `fact_bowling.wickets` equals the count of
  `CAUGHT`, `STUMPED`, `BOWLED` and `LBW` dismissals. Each wicket credited
  to a bowler must trace back to a dismissal type that credits the bowler.
  The test would find the retired-hurt or fielding-resolution problems
  noted above if they changed the counts.
- **Other singular tests:** `assert_fow_scores_never_decrease`,
  `assert_wicket_stands_sum_to_innings_total` and
  `assert_exactly_one_team_batted_first_per_match`.
- **Warn-level backlog tests:** `assert_no_new_player_name_clashes`,
  `assert_player_name_clashes_resolved` and
  `assert_player_attributes_coverage`. They report the seed backlog on each
  build and do not fail it.
- **Format-scoping test on Match Factor (planned, not built):** the peer
  group for a match must include only batters or bowlers *from that same
  match*. A test that asserts no cross-match leakage would find a join
  mistake early.

## Open items / known limitations

- The `dim_player` natural key is the resolved player name.
  `seeds/player_name_overrides.csv` splits the known shared names, one
  season at a time (see "Player identity"). Tests flag new shared names,
  but you must add the seed row by hand.
- The name collisions are real. For example, Sri Lanka's Kusal and Kamindu
  Mendis are both "K Mendis" on the scorecards (25 Jun 2026 Test).
  `seeds/player_name_overrides.csv` splits them by batting position, so
  their figures are separate.
- `seeds/player_attributes.csv` (bowling type, batting hand, England
  qualification) starts empty, and you fill it by hand.
  `models/maintenance/player_attributes_todo` lists the regulars with no
  row. You can fill game-generated youth players only from the game itself.
- The pace/spin discipline split for the bowling Match Factor is deferred
  (see above).
- The season/competition rollup grain for Match Factor (and other rolling
  aggregates) is in the semantic layer, by design. The semantic view pools
  Match Factor from the per-match ingredients (see above).
- Per-match batting Match Factor: decide if the same +1 blend as bowling
  must replace the stand-in for players who were not dismissed (total
  runs). Nothing breaks today. The change would align the per-match and
  pooled values.
- The `total_overs_naive`/`economy_rate` metrics are approximations (see
  "Semantic layer").
- The Snowflake role and grants for the semantic view are not built (see
  "Semantic layer").

## Build order (this doc's scope)

All steps below are complete. Write the tests (see Testing strategy above)
with each step, and not at the end. For example, the row-count
reconciliation test belongs to step 1. The `relationships` tests belong to
step 4, with each mart.

1. ~~`sources.yml` + `stg_scorecard_lines` + `stg_blocks` + `stg_row_classification`~~ ✅
2. ~~`int_match_header` + `int_result` + `int_innings_totals`~~ ✅
3. ~~`int_batting_rows` + `int_bowling_rows` + `int_fow_rows`~~ ✅
4. ~~Core marts: `dim_team`, `dim_player`, `dim_match`, `fact_batting`,
   `fact_bowling`, `fact_fow` (including contribution-to-team-% measures)~~ ✅
5. ~~Match Factor columns on `fact_batting` / `fact_bowling`~~ ✅ (through
   `int_batting_match_factor` / `int_bowling_match_factor`). These models
   calculate at match grain from `int_batting_rows`/`int_bowling_rows`, to
   prevent a circular dependency with the facts. dbt then joins
   them onto the facts by (source_file_name, player_name). The value
   repeats across the rows of a player with more than one innings.
   `sv_cricket_scorecards` exposes the two columns since step 8.
6. ~~`int_partnerships` + `int_fielding_dismissals` → `fact_partnership` +
   `fact_fielding`~~ ✅ (this step found real bugs and data features; see
   the `fact_partnership` and `fact_fielding` sections above)
7. ~~Player/team match-summary marts, milestones~~ ✅
   (`fact_player_match_summary`, `fact_team_match_summary`). The rolling
   aggregates are in the semantic layer and have no physical mart (see
   above).
8. ~~Semantic views for Cortex Analyst~~ ✅. The first pass came out of
   order, before steps 5–7. After steps 5–7, the semantic view got these
   additions:
   - the Match Factor columns
   - `fact_partnership` and `fact_fielding`
   - the two match-summary marts
   - the rolling-aggregate metrics (`STDDEV`, all-rounder composite)

   The first deployment used a manual `dbt run`. A spot check against the
   Ham v Glm numbers of the first pass gave exact results. Hampshire: 733
   runs/batted first/won. Glamorgan: 598. F Middleton: 175 runs/1 century.
   N Gubbins: 149 runs/0 centuries.
9. ~~Production deployment~~ ✅. The project runs in Snowflake as the
   `CC_SCORECARD_TRANSFORM` DBT PROJECT. `CRICKET_SCORECARDS_DBT_BUILD_TASK`
   builds it each day after the load task, and `dbt-deploy.yml` deploys it
   on merge to `main` (see `docs/cicd.md`).

## Semantic layer

dbt builds the semantic layer as a model
(`models/semantic/sv_cricket_scorecards.sql`) with the
`Snowflake-Labs/dbt_semantic_view` package. `materialized='semantic_view'`
runs native `CREATE SEMANTIC VIEW` DDL. The model body uses that syntax
(`TABLES`/`RELATIONSHIPS`/`FACTS`/`DIMENSIONS`/`METRICS`) and references
the marts through `ref()`, for normal dbt dependency tracking.

**Not defined in Terraform, by design.** The semantic view is data
modeling. dbt builds it on the column structure of the mart tables through
`ref()`, so it belongs in the tool that owns that structure (dbt). A
Terraform definition would hard-code the mart column names in a second
place, with no way to stay in sync after a mart changes. This agrees with
the existing split of the project:

- Terraform owns the infrastructure that dbt cannot manage (storage
  integration, warehouse reference, tasks).
- dbt owns the shape of the data, and the semantic view is part of it.

The Snowflake role and grants that control access to the semantic view do
belong in Terraform, because they are access-control infrastructure. The
README lists them as planned in
[Terraform resources](../README.md#terraform-resources). They are not built
yet.

**Clause order matters.** Examples alone do not make it clear. The formal
grammar is `TABLES → RELATIONSHIPS → FACTS → DIMENSIONS → METRICS`. FACTS
comes before DIMENSIONS, and it is easy to reverse them. Also, each logical
table must declare an explicit `PRIMARY KEY (...)` in `TABLES` before it can
be the referenced side of a `RELATIONSHIPS` entry. Without it, the creation
fails with a semantic error (not a syntax error).

**Role-playing dimensions:** the semantic view references `dim_team` and
`dim_player` more than once, under different aliases. The same physical
dimension has a different role in each relationship. Snowflake syntax
supports this. The aliases are:

- `dim_team`: `home_teams`, `away_teams`, `winning_teams`, `batting_teams`,
  `bowling_teams`, `summary_teams`, `summary_opposition_teams`,
  `profile_teams`
- `dim_player`: `batters`, `bowlers`, `motm_players`, `fielders`,
  `summary_players`, `profile_players`

**Validated:** the first pass queried `SEMANTIC_VIEW(...)`. It compared the
result with numbers checked by hand from the Ham v Glm sample file at the
start of the build. N Gubbins: 149 runs, 2 innings, average 74.5, exact
match. The bowling metrics got a spot check too.

**Known simplification from the marts:** the
`total_overs_naive`/`economy_rate` metrics sum `fact_bowling.overs` as a
plain decimal (7.4 means 7 overs + 4 balls, not 7.4 decimal overs). The
result is an approximation. Refine it later: convert to total balls bowled
before the aggregation. `fact_bowling.balls_bowled` and the
`total_balls_bowled` metric already give exact ball counts.

**Verified queries:** `AI_VERIFIED_QUERIES` holds curated `QUESTION`/`SQL`
pairs. They improve the accuracy of Cortex Analyst on the question shapes
that users ask. The clause comes after `METRICS`. Two rules apply. The
first pass broke both rules, and both are now fixed:

- The `SQL` references the **logical table names** declared in `TABLES`
  (`fact_batting`, `batters`, `winning_teams`, ...), not physical tables
  through `ref()`. Snowflake's semantic view docs give this rule. The `SQL`
  also does not use the `SEMANTIC_VIEW(...)` wrapper syntax of manual tests.
- The `QUESTION` names the same concrete values that the SQL filters on
  ("What is N Gubbins' batting average?"). A generic "a specific player"
  question teaches the wrong mapping.

The semantic view has 20 verified queries:

- The first nine: batting average, wickets/economy, match result + MOTM,
  batting and bowling Match Factor, partnerships, fielding, all-rounders,
  and team match totals.
- A tenth: series results by `series_name`.
- Ten later queries:
  - batting figures by position
  - middle-order and lower-order scoring
  - the No. 3 batters of a team
  - the last XI
  - the last five innings
  - the last five bowling figures
  - the bowling options of a team
  - the bowling workload over 14 days
  - form against the season
  - the openers of the latest match

Each query was validated with a run of its physical-table equivalent
against the dev marts. The dev marts hold the full 173-match season.
Thus career totals are different from the single-match Ham v Glm figures
above, for example N Gubbins 852 runs / 22 dismissals / 38.73. This validation
found two fixes:

- Partnerships needed `team_innings_number` as a dimension, because a
  first-class match has two partnership #1s for each team.
- The all-rounder ranking needed a minimum-sample filter
  (`HAVING COUNT(*) >= 5`). Without it, single-match outliers (bowling
  Match Factor 13+) held the top places.

The all-rounder query now uses pooled Match Factor (see "Advanced metrics:
Match Factor"), which removes those outliers at source. The five-match
minimum stays as a sample-size rule. It now counts the matches in which the
player batted and bowled. Add more queries when real usage shows new
question shapes.

The diagnostic macro `macros/run_sql.sql` came with this work. `dbt show`
adds a `LIMIT` clause to each query, and this breaks non-`SELECT`
statements such as `DESCRIBE SEMANTIC VIEW`. For a non-`SELECT` diagnostic
query, use `dbt run-operation run_sql --args '{sql: "..."}'`.

## Cortex Agent (separate from the semantic view)

The agent is a Snowflake object separate from the semantic view.
`CREATE AGENT` puts a model choice, tool references (the semantic view is
one), orchestration instructions and sample questions into one
schema-level object. Snowsight and the REST API send their requests to this
object.

**Terraform defines the agent**, unlike the semantic view. It uses
`snowflake_cortex_agent` in the `snowflakedb/snowflake` provider (a
**preview** feature, enabled in `providers.tf`). The reason that keeps the
semantic view out of Terraform does not apply here. The agent does not need
the mart column structure. It references the semantic view by name only,
which is a loose coupling of the infrastructure type. Its `specification`
is a YAML blob that Terraform renders from
`terraform/envs/prod/agent_spec.yaml.tftpl`.

Built: `CRICKET_SCORECARDS_ANALYST`, with these tools:

- Cortex Analyst over this semantic view
- web search for real-world context
- code execution for dashboards
- skills from `agent_skills/`

The agent instructions use the definitions in this doc: totals across all
the teams of a player, pooled Match Factor for periods, and minimum
samples. The README describes the agent and its evals.
`evals/cortex_agent/eval_cases.sql` holds the 33 eval cases (dataset
`CRICKET_AGENT_EVALSET`). To start a run, use
`evals/cortex_agent/run_eval.sh` or the manual GitHub workflow
`agent-evals.yml`. Each run uses Snowflake credits.
