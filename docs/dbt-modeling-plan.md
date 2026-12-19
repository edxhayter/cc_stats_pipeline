# dbt Modeling Plan — Cricket Scorecard Transform

Status: built — staging, intermediate, marts and the semantic view are
in place, and the Cortex Agent on top is live (see the README). This doc
started as the design agreed before any models were written; update it as
the design evolves rather than letting it drift from what's actually built.

## Source

`CRICKET_SCORECARDS_RAW.SCORECARD_LINES` — one row per raw text line from a
scorecard file, plus `source_file_name`, `source_file_row_number`, `loaded_at`.
Each file is one match. Format is consistent across match types, with two
known structural variants:

- **Limited overs (T20, ODI):** 2 innings blocks per file (one per team).
  Bowling column header is `O  D  R  W  Econ` — **D is Dots, not Maidens.**
- **First Class / Test:** 4 innings blocks per file (each team bats twice)
  — **except an innings-victory match, which only has 3** (the winning
  team's single innings outscored the opponent's two completed innings
  combined, so they never bat again — confirmed in 2 of 173 real files).
  Bowling column header is `O  M  R  W  Econ` (Maidens).

Competition/date line has seven known format variants (the first five
discovered by running against all 173 real files, not assumed up front):
`TEST`, `ODI`, `T20` (domestic "20 Over Trophy"), `T20I` (international
"20 Over International" — same bracketed `"{ordinal} {type} (of N)"`
structure as TEST/ODI, easy to miss since it reads like domestic T20 at
a glance), `FC_LEAGUE`, then from the Aug 2026 files `LIST_A` (domestic
50-over "Challenge Trophy") and `HUNDRED` ("100 Ball Trophy"). Hundred
scorecards count balls: the bowling header is `B  D  R  W  Econ` (balls,
dots, economy per 5 balls) and totals read "(7 wkts, 100 balls)". Both are
converted to overs.balls and economy per 6 balls in the intermediate
layer, so the marts' overs and economy compare across formats.

Other format notes:
- Block boundaries are marked by lines of `*` characters.
- Innings headers follow `"{Team} - {1st|2nd} Innings"`.
- Batting rows for players who didn't come in to bat have a name only, no
  stats — these are meaningful (squad visibility) and must be preserved,
  not dropped.
- Fall-of-wickets wraps onto a second line once more than ~5 wickets have
  fallen, and won't reach 10 entries if the innings didn't end all-out.
- Match results include an **innings victory** phrasing — "Sussex won by
  an innings and 83 runs" — distinct from a plain runs margin. A naive
  parse of "won by (\d+)" fails to match "an" and would silently produce
  a null margin while still misclassifying it as a RUNS result; confirmed
  in 2 of 173 files. `result_margin_type` has a dedicated `INNINGS` value
  for this (see Marts section).

## Layering

**Staging — strictly 1:1 grain with the source (one row per raw line).**
No reshaping happens here, only annotation. This was corrected from an
earlier draft that had staging models doing grain changes (one row per
batter/bowler) — that's intermediate-layer work, not staging.

- `stg_scorecard_lines` — light rename/cast pass-through of the source
- `stg_blocks` — adds `block_id` / `block_type` per line via gaps-and-islands
  (running-sum of marker-line count); `block_type` ∈ `match_header`,
  `batting`, `bowling`, `fall_of_wickets`, `result`
- `stg_row_classification` — adds `row_type` per line within a block
  (data row / divider / extras / total / header)

**Intermediate — this is where parsing/reshaping actually happens; grain
changes from "one row per line" to a structured row per entity.**

- `int_match_header` — one row per match: teams, date, competition name + variant
- `int_result` — one row per match: winning team, margin, man of the match
- `int_batting_rows` — one row per batter × innings × match (includes
  did-not-bat rows)
- `int_bowling_rows` — one row per bowler × innings × match
- `int_fow_rows` — one row per wicket × innings × match (handles the line-wrap)
- `int_innings_totals` — one row per team-innings × match: total runs,
  wickets lost, overs faced, extras (parsed from the `Extras:`/`TOTAL:`
  lines) — needed for the contribution-to-team-% measures below, and
  currently the only place those totals exist independent of summing
  `int_batting_rows` per innings (cheaper and avoids recomputation)
- `int_partnerships` — one row per wicket stand × team-innings × match:
  the runs added for each wicket, from consecutive fall-of-wickets deltas.
  **No batter names** — see `fact_partnership` below for why.
  Retired-hurt does occur (`dismissal_type = RETIRED_HURT`), and a
  retired batter returning would break any "next batter in order"
  simulation. In the data so far, each retired-hurt batter is listed once
  with "rtrd ht" as their final status, so none returned. (Sri Lanka's
  K Mendis appearing twice in one innings was first put down to a
  retired-hurt return; it is two players with the same printed name — see
  "Player identity" below.)
- `int_fielding_dismissals` — one row per catch/stumping event, parsed out
  of `dismissal_detail` (`"c Ingram b Kellaway"` → fielder `Ingram`;
  `"st Rizwan b Khan"` → keeper `Rizwan`). Run-outs in this source format
  don't credit a fielder, so this only ever produces `CAUGHT`/`STUMPED` rows

All reshaped innings-grain models carry both `team_innings_number` (1/2,
relative to that team) and `match_innings_sequence` (1–4, chronological
order across the whole match) — the latter is just the ordinal position of
each `batting`/`bowling` block pair among all such blocks in the match, so
it falls out of the same block segmentation `stg_blocks` already does; no
separate derivation logic needed.

**Marts — dimensional model + enrichment for BI and Cortex Analyst.**

Explicit column-level spec below, so the semantic layer (built later,
directly on top of these) can be equally explicit about what it exposes —
each measure is marked with how it's meant to be aggregated, since some
(strike rate, economy, Match Factor) are ratios that must not simply be
summed across rows.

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
| `bowling_type`, `bowling_arm`, `batting_hand`, `england_qualified` | string / boolean, nullable | real-world facts from `seeds/player_attributes`; NULL until recorded |

### `dim_match`

`match_format` lives flat on `dim_match` (not snowflaked into its own
dimension table) — every match has exactly one format, so there's no
reuse benefit to normalizing it out, only an extra join for every query.

| Column | Type | Notes |
|---|---|---|
| `match_id` | surrogate key | |
| `source_file_name` | string | natural key — guaranteed unique, avoids the collision risk a parsed date+teams+competition key would carry on a same-day doubleheader |
| `match_date` | date | |
| `home_team_id` | FK → `dim_team` | the team listed first in the source file name/header — by convention, the home team |
| `away_team_id` | FK → `dim_team` | |
| `competition_name` | string | e.g. "English FC League", "Challenge Trophy", "20 Over Trophy", "100 Ball Trophy", "One Day International", "Test Match", "20 Over International" |
| `competition_variant` | string | e.g. "D1", "Mid & West", "2nd Test Match (of 2)" |
| `match_format` | string enum | `TEST` / `ODI` / `T20` / `T20I` / `FC_LEAGUE` / `LIST_A` / `HUNDRED` — extracted directly from the competition line, not just derived from innings-block count. `T20I` is a real discovery (see Source section), not part of the original 4-value design |
| `innings_per_team` | int | `1` (limited overs) or `2` (Test/FC) — kept as a simple derived flag alongside `match_format` for downstream logic that just needs the count. Note an innings-victory FC match still has `innings_per_team = 2` here (that's the format's normal rule) even though one team's actual innings count for that specific match was only 1 — this column describes the format, not the realized per-match count |
| `winning_team_id` | FK → `dim_team`, nullable | null if drawn/no result |
| `result_type` | string enum | `WIN` / `DRAW` / `TIE` / `NO_RESULT` — `DRAW` confirmed present in real data (9 of 173 files); `NO_RESULT` covers "Match abandoned" (4 files by Dec 2026) |
| `result_margin_type` | string enum, nullable | `RUNS` / `WICKETS` / `INNINGS` — `INNINGS` is a real discovery ("won by an innings and N runs", see Source section), not part of the original design |
| `result_margin_value` | number, nullable | |
| `man_of_the_match_id` | FK → `dim_player`, nullable | |
| `series_id` | surrogate key, nullable | International matches only (`TEST`/`ODI`/`T20I`): same two teams, same format, no more than 30 days between consecutive matches. Derived, not parsed from `competition_variant`, because that label can be wrong — the first of three Zimbabwe v Bangladesh ODIs is labelled "Only". Null for domestic matches |
| `series_name` | string, nullable | First match's home v away, format and month, e.g. "England v New Zealand Test series, Jun 2026" |
| `series_match_number` | int, nullable | Position in the series |
| `series_matches_played` | int, nullable | Matches in the series so far in the data |
| `series_scheduled_matches` | int, nullable | Largest "(of N)" in the series, at least the matches played. Above `series_matches_played`, the data holds only part of the series — the rest may be to come or may not have produced a scorecard |

### `fact_batting`

Grain: batter × team-innings × match. Players who share a printed name are
separate `player_id`s (see "Player identity" below).

#### Player identity

Scorecards print only initial + surname, and `dim_player` keys on name, so
two real players with the same printed name would merge. The 2026 data has
eleven such names: two in the same side (Sri Lanka's K Mendis, Bangladesh's
S Islam, listed twice in one innings) and nine across teams, found because
the name played for two teams on the same date or for two countries (O
Robinson of Durham and of Sussex, C Green of Australia and of Lancashire,
and others). `seeds/player_name_overrides.csv` maps (printed name, team,
batting-position range, date range) to a distinct name, applied in
`int_batting_rows`, `int_bowling_rows` and `int_result`:

- Same-team pairs split by batting position (Kusal Mendis at 3, Kamindu at
  4–5) and are labelled with first names. Bowling figures go to the pair's
  `bowler` row and stumpings to its `keeper` row, since neither has a
  batting position.
- Cross-team pairs are labelled with the team they were first seen with,
  e.g. `O Robinson (Durham)`, and keep that label if they move. A player
  can map from several teams (`O Robinson (Sussex)` also plays for
  England).
- Rows cover one season (`valid_from` / `valid_to`, April to March).
  Players change teams between seasons and nobody tracks every move, so
  rather than carrying last season's mapping forward (and silently
  crediting a player who moved to the wrong namesake), every shared name
  goes unresolved when a new season starts until rows are added from that
  season's evidence. Use the same label when it's clearly the same player,
  so their record continues; uniquely named players keep one record across
  seasons regardless.
- What can't be resolved stays NULL rather than guessed: a catch credited
  by surname when both namesakes played, and a man-of-the-match award
  when both played in the same match.

`models/maintenance/player_name_clashes_todo` lists what needs a seed row:
`NEW_CLASH` (a name for two teams on one date, or for two countries) and
`UNRESOLVED` (a seeded name on a team or date no row covers). Two
warn-level tests, `assert_no_new_player_name_clashes` and
`assert_player_name_clashes_resolved`, read it, so every build reports the
backlog. The procedure is in the README ("Keeping reference data up to
date").

| Column | Type | Role | Notes |
|---|---|---|---|
| `match_id` | FK → `dim_match` | dimension | |
| `player_id` | FK → `dim_player` | dimension | |
| `team_id` | FK → `dim_team` | dimension | batting team |
| `opposition_team_id` | FK → `dim_team` | dimension | denormalized convenience |
| `team_innings_number` | int (1 or 2) | dimension | which innings **for that team** |
| `match_innings_sequence` | int (1–4) | dimension | overall chronological order of the innings **within the match** — team A's 1st = 1, team B's 1st = 2, team A's 2nd = 3, team B's 2nd = 4. Distinct from `team_innings_number`; useful for follow-on/declaration-order analysis that per-team numbering alone can't answer |
| `batting_position` | int (1–11) | dimension | order in the scorecard listing for that innings; did-not-bat rows keep their listed position |
| `batting_order_role` | string enum | dimension | `OPENER` (1–2) / `TOP_ORDER` (3) / `MIDDLE_ORDER` (4–6) / `LOWER_ORDER` (7–11). Middle order stops at 6 to match the batting Match Factor's top-six peer group |
| `dismissal_type` | string enum | dimension | `CAUGHT` / `BOWLED` / `LBW` / `RUN_OUT` / `STUMPED` / `NOT_OUT` / `DID_NOT_BAT` / `RETIRED_HURT` — same vocabulary as `fact_fielding.dismissal_type` for the overlapping values, since a caught dismissal is the same event in both places. `RETIRED_HURT` is a real discovery (see Source section) |
| `dismissal_detail` | string, nullable | dimension | raw dismissal text (bowler/fielder) |
| `did_not_bat` | boolean | dimension | |
| `runs` | number | measure — **summable** | |
| `balls_faced` | number | measure — **summable** | |
| `fours` | number | measure — **summable** | |
| `sixes` | number | measure — **summable** | |
| `strike_rate` | number | measure — **non-additive** | `runs / balls_faced × 100`; must be recomputed from summed runs/balls at query time, never summed/averaged directly across rows |
| `pct_of_team_innings_runs` | number | measure — **non-additive** | `runs / int_innings_totals.total_runs` for that team-innings; recompute at query time from summed components, don't average the column |
| `batting_match_factor` | number, nullable | measure — **per match only**; over a period use the pooled metric (see Match Factor section) | |

### `fact_bowling`

Grain: bowler × team-innings × match.

| Column | Type | Role | Notes |
|---|---|---|---|
| `match_id` | FK → `dim_match` | dimension | |
| `player_id` | FK → `dim_player` | dimension | bowler |
| `team_id` | FK → `dim_team` | dimension | bowling team |
| `opposition_team_id` | FK → `dim_team` | dimension | batting team |
| `team_innings_number` | int (1 or 2) | dimension | |
| `match_innings_sequence` | int (1–4) | dimension | see `fact_batting` note above |
| `overs` | number | measure — **not simply summable** | stored as e.g. `7.4` meaning 7 overs + 4 balls, not a decimal fraction — needs conversion to total balls before any arithmetic |
| `maidens` | number, nullable | measure — **summable** | FC/Test/ODI only |
| `dots_bowled` | number, nullable | measure — **summable** | T20 only — never blended with `maidens`, different stat |
| `runs_conceded` | number | measure — **summable** | |
| `wickets` | number | measure — **summable** | |
| `economy` | number | measure — **non-additive** | `runs_conceded / overs_as_decimal`; recompute from summed components, don't average the column directly |
| `pct_of_team_innings_wickets` | number | measure — **non-additive** | `wickets / int_innings_totals.wickets_lost` for the opposition's innings; recompute at query time, don't average the column |
| `bowling_match_factor` | number, nullable | measure — **per match only**; over a period use the pooled metric | blended own average; NULL for wicketless matches, see Match Factor section |

### `fact_fow`

Grain: wicket × team-innings × match.

| Column | Type | Role |
|---|---|---|
| `match_id` | FK → `dim_match` | dimension |
| `team_id` | FK → `dim_team` | dimension |
| `team_innings_number` | int (1 or 2) | dimension |
| `match_innings_sequence` | int (1–4) | dimension |
| `wicket_number` | int (1–10) | dimension |
| `cumulative_score` | number | measure — non-additive across wickets (it's already cumulative); useful for partnership derivation |

### `fact_partnership` — implemented (wicket stands)

Grain: wicket stand × team-innings × match — the runs added for each
wicket, plus the stand after the final wicket when there is one. Reported
by wicket ("the second-wicket stand of 155"), **without batter names**.

**Why no names.** The scorecard lists each batter's runs and the score at
each wicket, but not who was out at each wicket, so the pair in a stand has
to be inferred. The first version assumed the lower batting position is
always out first, making the Nth stand positions N and N+1. That's wrong
whenever the higher position goes first: in the 16 Jul 2026 ODI, Jaiswal
(No. 2) was out for 13 at 42, so the 155 second-wicket stand was Gill and
Kohli — the model said Jaiswal and Kohli, which can't be (13 + 100 + 5
extras = 118). Searching every dismissal order consistent with the
scorecard (each batter's runs fit the score while they were in; each stand
is covered by its two batters plus extras; the not-out batters are the ones
left) showed the old pairing was certainly wrong for at least 1,295 of
5,382 stands, and that about 38% of stands could have been more than one
pair — the scorecard simply doesn't settle it. Rather than guess, stands
are reported by wicket only, and the agent is told never to name the
batters in a stand.

**The last stand.** After the final wicket there's a stand if two batters
finished not out (`is_unbroken` — declaration, target reached, overs up) or
if runs were added before a batter retired hurt with nobody left (the
9-wicket innings in the 3 Jul 2026 WI v SL Test and 19 Jun 2026 Ssx v
Ham). Detected from not-outs, not batting positions or names: two
different batters can share a scorecard name (both of Sri Lanka's "K
Mendis" in the 25 Jun 2026 Test — two players, not a retired-hurt return).

Every innings' stands sum to its total
(`assert_wicket_stands_sum_to_innings_total`), checked across all 632
innings.

| Column | Type | Role | Notes |
|---|---|---|---|
| `match_id` | FK → `dim_match` | dimension | |
| `team_id` | FK → `dim_team` | dimension | |
| `team_innings_number` | int (1 or 2) | dimension | |
| `match_innings_sequence` | int (1–4) | dimension | |
| `partnership_number` | int (1–10) | dimension | the wicket the stand was for; 1 = opening stand |
| `is_unbroken` | boolean | dimension | still going when the innings closed (two batters not out) |
| `partnership_runs` | number | measure — **summable** | `cumulative_score` at wicket *n* − at wicket *n-1*; for the last stand, the total − the last wicket's score |

### `fact_fielding` — implemented

Grain: one row per catch/stumping dismissal event. Built from
`int_fielding_dismissals`. Run-outs aren't included — this source format
doesn't credit a fielder for them.

**Three real discoveries during implementation**, none anticipated in the
original design:
- The fielder/bowler credit text is **surname only** ("c Westley b
  Harmer"), not the "Initial Surname" format used everywhere else in this
  project. Resolved back to full identity by matching against the
  fielding team's full match roster.
- **"c & b {bowler}"** is cricket's standard "caught and bowled" notation
  — the fielder and bowler are the same person (62 real occurrences).
  Added a `caught_and_bowled` boolean column (not in the original design)
  to make this explicit rather than silently resolving "&" and failing.
- The same player's surname can be **abbreviated differently** depending
  on which fixed-width column it lands in (e.g. "R Vasconcelos" in the
  main tables vs. "V'oncelos" in the tighter dismissal-detail column) —
  matched on the fragment after the apostrophe when present.
- ~59 cases are **genuinely ambiguous** (two same-surname teammates, e.g.
  Tom & Sam Curran) and correctly left `NULL` rather than guessed.

Cross-validated exactly against `fact_bowling`: catches + stumpings +
bowled + LBW dismissals sum to precisely `fact_bowling`'s total wickets
(run-outs correctly excluded from the bowler's credit) — see
`assert_bowler_wickets_reconcile_with_dismissal_types`.

| Column | Type | Role | Notes |
|---|---|---|---|
| `match_id` | FK → `dim_match` | dimension | |
| `team_id` | FK → `dim_team` | dimension | fielding team (opposition of the batting team) |
| `team_innings_number` | int (1 or 2) | dimension | |
| `match_innings_sequence` | int (1–4) | dimension | |
| `fielder_id` | FK → `dim_player`, nullable | dimension | the credited catcher/stumper; null if the surname didn't resolve to exactly one roster player |
| `bowler_id` | FK → `dim_player`, nullable | dimension | bowler who took the wicket; same nullability caveat |
| `batter_id` | FK → `dim_player` | dimension | batter dismissed |
| `dismissal_type` | string enum | dimension | `CAUGHT` or `STUMPED` only |
| `caught_and_bowled` | boolean | dimension | not in the original design — added when "c & b" was discovered |

Row count itself is the measure here (`COUNT(*)` filtered by
`dismissal_type` gives catches or stumpings) — no separate numeric column needed.

### `fact_player_match_summary` — implemented

Grain: one row per player per match — batting + bowling + fielding
combined (via `fact_batting`/`fact_bowling`/`fact_fielding`, not the
`int_` layer — safe to source from other marts here since nothing feeds
back into this one, unlike the Match Factor circularity). Milestone
counts (`centuries`, `half_centuries`, `five_wicket_hauls`) use a
per-innings threshold summed across a player's innings in the match, not
a match-total threshold — validated: L Dawson took 5 wickets total across
two innings (2+3) but neither innings alone reached 5, correctly showing
`five_wicket_hauls = 0`. `is_man_of_the_match` is a plain boolean compare
against `dim_match.man_of_the_match_id` — no invented "match-winning
knock" heuristic, since MOTM is already an objective, game-awarded signal.
Validated against Ham v Glm: Middleton (175 = 69+106, 1 century + 1
half-century) and Gubbins (149 = 73+76, 2 half-centuries) both exact.

Count-style columns (`dismissals`, `centuries`, `five_wicket_hauls`, etc.)
default to 0 when the player has activity in that discipline but didn't
hit the threshold. Raw sums (`total_wickets`, `total_runs_conceded`) stay
`NULL` when the player has no rows in that discipline at all (natural
`LEFT JOIN` miss) — "never bowled" stays distinguishable from "bowled and
took nothing".

Selection columns: `batting_position` / `batting_order_role` (first-innings
slot), `total_balls_bowled`, `team_match_recency_rank` (1 = the team's
latest match in the format, so rank 1 is its last XI),
`player_match_recency_rank`, and `is_likely_keeper` (the player in the XI
with the most stumpings that season — the scorecards don't mark the
keeper). `form_weight` and the `mf_*_w` columns feed the form Match Factor
(see "Advanced metrics: Match Factor").

### `fact_player_format_profile` — implemented

Grain: player × season × match format. Usual batting position and role,
how often and how much they bowl (`pct_of_team_balls_when_bowled`), matches
as likely keeper, and a derived `primary_role`: WICKETKEEPER (likely keeper
in half their matches), ALL_ROUNDER (regular bowler batting in the top
seven), BOWLER (regular bowler batting 8–11, or anyone usually at 9–11),
BATTER. A regular bowler bowled in half their matches and took at least 8%
of the side's balls when they did; checked against England's Test side and
Hampshire's T20 side (Patterson-White, a fifth Test bowler, sits near 10%;
part-timers around 5–6%).

### `fact_team_match_summary` — implemented

Grain: one row per team per match (346 rows = 173 × 2, confirmed exactly).
`batted_first` derived from whichever team's innings has
`match_innings_sequence = 1` (always exactly one — enforced by
`assert_exactly_one_team_batted_first_per_match`). `won` is `NULL` (not
`FALSE`) for a drawn/no-result match — a real thing the first schema test
draft got wrong (18 rows failed `not_null`, exactly 9 draws × 2 teams)
before scoping the test to `result_type = 'WIN'` only; `NULL` is more
accurate than `FALSE` here since a draw means neither team truly lost.
Validated against Ham v Glm: Hampshire 733 runs (376+357), 19 wickets
lost (10+9, second innings not all out), `runs_conceded` = 598 exactly
mirrors Glamorgan's total, `batted_first = true` matches file order.

**Rolling aggregates deliberately not built as a mart.** Per the Open
Items decision already made for Match Factor ("rollup grain... is
intentionally left to the semantic layer, not fixed here"), the same
applies to "top scorer this season," consistency/volatility (`STDDEV`),
and an all-rounder composite — Snowflake Semantic Views support `STDDEV`
and arbitrary derived metrics natively in `METRICS`, so these are
`sv_cricket_scorecards` extensions once it's revisited (step 8), not new
physical tables. Milestones also didn't need their own mart — folded
into `fact_player_match_summary` as count columns instead of a separate
object, since there was no independent grain to justify one.

**Known gaps, not solvable from this source regardless of modeling effort:**
no toss data, no venue, no ball-by-ball or phase splits (powerplay/death
overs) — none of it exists in the scorecard text.

## Advanced metrics: Match Factor

**Implemented** as `int_batting_match_factor` / `int_bowling_match_factor`,
joined onto `fact_batting`/`fact_bowling`. Validated against the Ham v Glm
match: totals reconcile consistently across every player's row (e.g.
149+861=1010 and 175+835=1010 — same match-wide top-6 total each time,
correctly excluding whichever player's own row it's computed for), the
ratio math checks out by hand (74.5/41.00=1.817), zero-wicket bowlers
correctly get `NULL` rather than a value, and the bowling ratio's inverted
orientation correctly rewards a *lower* average with a *higher* factor.

Computed **at match grain** (not a career aggregate) — this is required
because the calculation excludes the player from their own peer group,
which can only be expressed cleanly before rolling up across matches.
Rollup over any period (season, competition, career) happens later, in
the semantic layer (see below), not by pre-baking a rollup grain into the mart.

**Batting Match Factor** (per player, per match):
```
  (player's runs in this match ÷ player's dismissals in this match)
  ÷
  (sum of other top-6 batters' runs in this match, excluding the player
     ÷ sum of their dismissals, excluding the player)
```
- Peer group = other top-6 batters in the *same match* (naturally scoped
  to the same format, since a match is one format).
- Player excluded from the peer-group denominator to avoid circularity.
- Edge case: player not out in every innings they played (zero dismissals)
  → use total runs as the batting-average stand-in for that match.
- Edge case: peer pool has no dismissals, or no runs (every other top-6
  batter out for a duck) → **NULL**; the peer average is the divisor.

**Bowling Match Factor** (per player, per match):
```
  peer average = other bowlers' runs conceded in this match, excluding the player
                 ÷ their wickets, excluding the player

  (peer average)
  ÷
  ((player's runs conceded + peer average) ÷ (player's wickets + 1))
```
- Higher = better for both metrics (ratio orientation is inverted between
  batting and bowling specifically so "higher is better" holds for both).
- **Why the blend:** the player's own average gets one extra wicket at the
  peer average. The original unblended ratio (peer average ÷ own average)
  divided by zero on a wickets-for-no-runs spell (J Fuller, 1-0-0-3) and
  turned one cheap wicket into an outlier (J Smith, 1 wicket for 3 runs,
  factor 13.4). With the blend, Fuller's 3-0 rates 4.0 — the best spell in
  the 2026 season — and a single cheap wicket lands near 2. Across all
  bowling performances the median barely moves (1.10 → 1.07) while the 95th
  percentile falls from 3.82 to 2.26. The factor can't exceed own
  wickets + 1. Flooring the runs (e.g. 0.1) was rejected: it fixes only the
  zero-run case and makes Fuller ~400.
- Edge case: player took zero wickets in the match → **NULL** the factor
  for that match (undefined, not zero). Also NULL if the peer pool took no
  wickets or conceded no runs.
- Discipline segmentation (pace vs. spin peer groups) — **deferred for v1**.
  Not present in source data; would need a maintained seed CSV mapping
  player → bowling style. Revisit if the undifferentiated peer group proves
  too noisy.

**Over a period: pooled, not averaged.** Averaging the per-match factors
lets a one-over cameo count as much as a full workload. Instead,
`fact_player_match_summary` carries each match's ingredients (`mf_bat_*`:
own/peer runs and dismissals; `mf_bowl_*`: own/peer runs conceded and
wickets — the peer group still excludes the player, at match grain), and
the semantic view pools them over whatever slice a question implies
(season, competition, format, opposition, career):
```
  pooled bowling = P ÷ ((Σ own runs conceded + P) ÷ (Σ own wickets + 1)),
                   P = Σ peer runs conceded ÷ Σ peer wickets
  pooled batting = ((Σ own runs + Q) ÷ (Σ own dismissals + 1)) ÷ Q,
                   Q = Σ peer runs ÷ Σ peer dismissals
```
The same +1 blend means a one-match period reproduces the per-match bowling
factor and a period of a wicket or two stays finite; over a season its
effect fades. Pooled bowling is NULL with no wickets in the period, and it
counts wicketless matches (their runs conceded), which a per-match average
silently dropped. Metrics: `pooled_batting_match_factor`,
`pooled_bowling_match_factor`, and `all_rounder_composite` (their sum).
`STDDEV` of the per-match factors stays as the consistency measure.

The per-match batting factor still uses the original stand-in for
never-dismissed players; whether to move it onto the same blend is open
(see Open items).

### Form Match Factor

The season figure can hide a player who has fallen away or come on
strongly, and the last five innings are too few to pick on. The form
Match Factor sits between them: the same pooled formula and +1 blend as
the season figure, over ingredients weighted by recency —
`form_weight = 0.5 ^ ((player_match_recency_rank - 1) / form_half_life_matches)`,
so with the default half-life of 5 matches the latest match counts 1, five
back 0.5 and ten back 0.25. It counts back within one format and carries
across seasons, so it isn't reset each April. `form_half_life_matches` is a
dbt var: lower leans on recent matches, higher towards the long run. The
selector skill shows form beside the season figure and reads the gap
between them (rising, dipping) rather than either alone.

## Conventions

- **Materialization:** staging and intermediate models as `view`s (cheap,
  always reflect the latest raw data, no storage cost for what's really
  just annotation/reshaping logic); marts as `table`s (queried repeatedly
  by BI/Cortex Analyst, worth materializing physically). Standard dbt
  layering convention, set via `dbt_project.yml` rather than per-model
  config where possible.
- **Surrogate keys:** generated via a hash of each model's natural key
  (e.g. `dbt_utils.generate_surrogate_key`) rather than a sequence, so
  keys are stable across full-refreshes and don't depend on load order.

## Testing strategy

Not an afterthought — tests are what make the gaps-and-islands parsing
approach trustworthy rather than "looks right on three sample files":

- **Row-count reconciliation:** a singular test asserting `stg_blocks`
  preserves the exact row count of `stg_scorecard_lines` per file (staging
  must never drop or duplicate raw lines, only annotate them)
- **Standard dbt tests** on every mart: `unique`/`not_null` on surrogate
  and natural keys, `relationships` tests for every FK → dimension
- **Cross-validation test:** `fact_fielding`'s catch/stumping counts per
  bowler, summed per match, should reconcile against `fact_bowling.wickets`
  for that same bowler (every caught/stumped wicket must trace back to a
  credited bowler) — this is exactly the kind of check that would catch
  the retired-hurt/partnership-pairing risk noted above, if it exists in
  a larger sample
- **Format-scoping test on Match Factor:** peer group for a given match
  should only ever include batters/bowlers *from that same match* — a
  test asserting no cross-match leakage would catch a join mistake early

## Open items / known limitations

- `dim_player` natural key is the resolved player name. Known shared names
  are split by `seeds/player_name_overrides.csv` (see "Player identity"),
  one season at a time; new ones are flagged by tests but need a seed row
  added by hand.
- `seeds/player_attributes.csv` (bowling type, batting hand, England
  qualification) starts empty and is filled by hand; game-generated youth
  players can only be filled from the game itself.
- Bowling Match Factor's pace/spin discipline split is deferred (see above).
- Season/competition rollup grain for Match Factor (and other rolling
  aggregates) is intentionally left to the semantic layer, not fixed here.
  Match Factor is pooled there from per-match ingredients (see above).
- Per-match batting Match Factor: decide whether to replace the
  never-dismissed stand-in (total runs) with the same +1 blend as bowling.
  Nothing breaks today; it would align the per-match and pooled values.
- `dim_player` name collisions are real, not hypothetical: Sri Lanka's
  Kusal and Kamindu Mendis are both "K Mendis" on the scorecards (25 Jun
  2026 Test), so their figures are merged into one player. Not yet solved.

## Build order (this doc's scope)

Tests (see Testing strategy above) get written alongside each step, not
bolted on at the end — e.g. the row-count reconciliation test belongs to
step 1, `relationships` tests belong to step 4 as each mart is built.

1. ~~`sources.yml` + `stg_scorecard_lines` + `stg_blocks` + `stg_row_classification`~~ ✅
2. ~~`int_match_header` + `int_result` + `int_innings_totals`~~ ✅
3. ~~`int_batting_rows` + `int_bowling_rows` + `int_fow_rows`~~ ✅
4. ~~Core marts: `dim_team`, `dim_player`, `dim_match`, `fact_batting`,
   `fact_bowling`, `fact_fow` (including contribution-to-team-% measures)~~ ✅
5. ~~Match Factor columns on `fact_batting` / `fact_bowling`~~ ✅ (via
   `int_batting_match_factor` / `int_bowling_match_factor`, computed at
   match grain from `int_batting_rows`/`int_bowling_rows` — not from the
   facts themselves, to avoid a circular dependency — then joined onto
   the facts by (source_file_name, player_name), repeating across a
   multi-innings player's rows as expected. `sv_cricket_scorecards` still
   needs extending to expose these two new columns as facts/metrics)
6. ~~`int_partnerships` + `int_fielding_dismissals` → `fact_partnership` +
   `fact_fielding`~~ ✅ (surfaced real bugs/discoveries along the way —
   see the fact_partnership/fact_fielding sections above)
7. ~~Player/team match-summary marts, milestones~~ ✅ (`fact_player_match_summary`,
   `fact_team_match_summary`) — rolling aggregates deliberately deferred
   to the semantic layer instead of a physical mart, see above
8. ~~Semantic views for Cortex Analyst~~ ✅ (first pass done out of order,
   ahead of steps 5-7; extended once 5-7 landed to cover Match Factor
   columns, `fact_partnership`, `fact_fielding`, the two match-summary
   marts, and the rolling-aggregate metrics (`STDDEV`, all-rounder
   composite). Deployed via `dbt run` and spot-checked against the same
   Ham v Glm numbers as the first pass — Hampshire 733 runs/batted
   first/won, Glamorgan 598, F Middleton 175 runs/1 century, N Gubbins
   149 runs/0 centuries, all reconciling exactly)

## Semantic layer

Built as a dbt model (`models/semantic/sv_cricket_scorecards.sql`) using
the `Snowflake-Labs/dbt_semantic_view` package — `materialized='semantic_view'`
executes native `CREATE SEMANTIC VIEW` DDL, with the model body written
directly in that syntax (`TABLES`/`RELATIONSHIPS`/`FACTS`/`DIMENSIONS`/`METRICS`),
referencing the existing marts via `ref()` for normal dbt dependency tracking.

**Deliberately not defined in Terraform.** The semantic view is data
modeling — it's built directly on the mart tables' column structure via
`ref()`, so it belongs in the same tool that owns that structure (dbt).
Defining it in Terraform would mean hardcoding mart column names in a
second place that has no mechanism to stay in sync when a mart changes.
This matches the project's existing split: Terraform owns infrastructure
dbt doesn't/can't manage (storage integration, warehouse reference,
tasks); dbt owns everything about the shape of the data, semantic view
included. What *does* belong in Terraform: the Snowflake role + grants
controlling who/what can query the semantic view — that's access-control
infrastructure, already listed under "Snowflake — planned, not yet built"
in the Terraform resources section above. Not yet built.

**Clause order matters and isn't obvious from examples alone**: the formal
grammar is `TABLES → RELATIONSHIPS → FACTS → DIMENSIONS → METRICS` — FACTS
before DIMENSIONS, which is easy to get backwards. Also: every logical
table needs an explicit `PRIMARY KEY (...)` declared in `TABLES` before it
can be the referenced side of any `RELATIONSHIPS` entry — omitting it
fails with a semantic (not syntax) error at creation time.

**Role-playing dimensions**: `dim_team` and `dim_player` are each
referenced multiple times under different aliases (`home_teams`,
`away_teams`, `winning_teams`, `batting_teams`, `bowling_teams`; `batters`,
`bowlers`, `motm_players`) since the same physical dimension plays
different roles depending on which relationship is in view. Confirmed
supported directly by Snowflake's own syntax.

**Validated**, not just compiled: queried `SEMANTIC_VIEW(...)` directly
and cross-checked against numbers manually verified from the Ham v Glm
sample file at the very start of this build — N Gubbins: 149 runs, 2
innings, average 74.5, exact match. Bowling metrics spot-checked too.

**Known simplification carried over from the marts**: `fact_bowling.overs`
is summed as a naive decimal in the `total_overs_naive`/`economy_rate`
metrics (7.4 means 7 overs + 4 balls, not 7.4 decimal overs) — an
approximation, not exact. Refine later by converting to total balls
bowled before aggregating.

**Verified queries**: `AI_VERIFIED_QUERIES` — curated `QUESTION`/`SQL`
pairs that improve Cortex Analyst's accuracy on the question shapes users
actually ask. Clause sits after `METRICS`. Two rules, both got wrong in
the first pass and since corrected:

- The `SQL` references the **logical table names** declared in `TABLES`
  (`fact_batting`, `batters`, `winning_teams`, ...), not physical tables
  via `ref()` — per Snowflake's semantic view docs. It is also not the
  `SEMANTIC_VIEW(...)` wrapper syntax used for manual testing.
- The `QUESTION` names the same concrete values the SQL filters on
  ("What is N Gubbins' batting average?"), not a generic "a specific
  player" — otherwise the pair teaches the wrong mapping.

Nine seeded (batting average, wickets/economy, match result + MOTM,
batting and bowling Match Factor, partnerships, fielding, all-rounders,
team match totals), plus a tenth since for series results by
`series_name`. Each was validated by running its physical-table
equivalent against the dev marts (full 173-match season, so career totals
differ from the single-match Ham v Glm figures above — e.g. N Gubbins
852 runs / 22 dismissals / 38.73). Two fixes surfaced along the way:
partnerships needed `team_innings_number` exposed as a dimension (a
first-class match has two partnership #1s per team), and the all-rounder
ranking needed a minimum-sample filter (`HAVING COUNT(*) >= 5`) — without
it the top spots were single-match outliers (bowling Match Factor 13+).
The all-rounder query has since moved to pooled Match Factor (see Advanced
metrics: Match Factor), which removes those outliers at source; the
five-match minimum stays as a sample-size rule.
More should be added as real usage surfaces the question shapes people
actually ask.

A small diagnostic macro (`macros/run_sql.sql`) was added alongside this
— `dbt show` always appends a `LIMIT` clause, which breaks non-`SELECT`
statements like `DESCRIBE SEMANTIC VIEW`. `dbt run-operation run_sql
--args '{sql: "..."}'` is the workaround, worth knowing about for any
future non-`SELECT` diagnostic query.

## Cortex Agent (separate from the semantic view)

The agent is a distinct Snowflake object from the semantic view:
`CREATE AGENT` bundles a model choice, tool references (including the
semantic view), orchestration instructions, and sample questions into one
schema-level object that Snowsight/the REST API actually talks to.

**This one *does* belong in Terraform**, unlike the semantic view itself
— via `snowflake_cortex_agent` in the `snowflakedb/snowflake` provider (a
**preview** feature, enabled in `providers.tf`). The reasoning that kept
the semantic view out of Terraform doesn't apply here: the agent doesn't
need to know mart column structure, it just references the semantic view
by name — a loose, infrastructure-shaped coupling, not a data-modeling
one. Its `specification` is a YAML blob, rendered from
`terraform/envs/prod/agent_spec.yaml.tftpl`.

Built: `CRICKET_SCORECARDS_ANALYST`, with Cortex Analyst over this
semantic view, web search for real-world context, code execution for
dashboards, and skills from `agent_skills/`. Its instructions lean on this
doc's definitions — totals across all of a player's teams, pooled Match
Factor for periods, minimum samples. The README covers the agent and its
evals; `evals/cortex_agent/` holds the cases.
