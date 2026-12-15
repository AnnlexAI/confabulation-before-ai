-- 04_misquote_trends_final.sql
-- Step 4 of 4: deduplicate findings, compute rates, print the results tables.
-- Final tables for the "confabulation before AI" study.
--
-- Inputs:  in the study schema (psql variable "schema", default research):
--          misquote_hits, misquote_verdicts (from steps 1 and 2), and
--          decisions_per_year (per-year decision counts; created by
--          sql/00_setup.sql, not by this script).
--          CourtListener tables search_court, search_opinioncluster, search_docket.
-- Outputs: tables court_types, decisions_by_ctype_era (cached: created only if
--          missing) and findings_final in the study schema; results tables 0 and
--          A-G printed to stdout. sql/export_public_data.sql writes them to CSV.
--
-- Connection: plain psql, which reads the PG* environment variables.
--
-- Run:
--   psql -f sql/04_misquote_trends_final.sql > trends_final.txt 2>&1
--   psql -v schema=my_schema -f sql/04_misquote_trends_final.sql
--
-- No model is called here. Verdicts come from TypeSafe jev-latest (jev-1.14.0
-- in this study); the second rater was claude-sonnet-5-5.
--
-- Unit of analysis: a unique ruling. A decision counts as a finding if any of
-- its hits got Jev verdict = 'yes'. Identical rulings filed in several dockets
-- (same court, same date, same text around the matches) are counted once.
--
-- Eras (whole calendar years, so findings and denominators line up):
--   pre_ai = through 2022, early_ai = 2023, ai_mainstream = 2024 onward.
-- "Era-neutral" excludes decisions found ONLY through AI-era vocabulary
-- ("hallucinated", "ChatGPT", ...), so both eras are measured with the same
-- phrases. Rates are per 10,000 decisions in the corpus.
--
-- Caveats to carry into the write-up:
--   * Denominators still contain duplicate filings (not deduplicated).
--   * The current year is partial.
--   * Role and pro se come from Jev; validation shows pro se is undercounted
--     in recent years, so the AI-era pro se share is a lower bound.

\set ON_ERROR_STOP on
\if :{?schema} \else \set schema research \endif
\echo 'Study schema:' :"schema"
\timing on
SET statement_timeout = 0;
SET work_mem = '256MB';

-- ---------------------------------------------------------------------------
-- 1. Court types (territorial and specialty courts placed with their peers)
-- ---------------------------------------------------------------------------
DROP TABLE IF EXISTS :"schema".court_types;
CREATE TABLE :"schema".court_types AS
SELECT id AS court_id,
       CASE jurisdiction
         WHEN 'F'   THEN 'federal appellate'
         WHEN 'FD'  THEN 'federal district'
         WHEN 'FB'  THEN 'federal bankruptcy'
         WHEN 'FBP' THEN 'federal bankruptcy'
         WHEN 'FS'  THEN 'federal special'
         WHEN 'S'   THEN 'state supreme'
         WHEN 'SA'  THEN 'state appellate'
         WHEN 'ST'  THEN 'state trial'
         WHEN 'SS'  THEN 'state specialty'
         WHEN 'SAG' THEN 'attorney general opinions'
         ELSE 'other'
       END AS court_type
FROM search_court;

UPDATE :"schema".court_types SET court_type = 'state supreme'
 WHERE court_id IN ('prsupreme', 'guam', 'nmariana');
UPDATE :"schema".court_types SET court_type = 'state trial'
 WHERE court_id IN ('superctguam');
UPDATE :"schema".court_types SET court_type = 'state specialty'
 WHERE court_id IN ('indtc', 'ortc', 'nyclaimsct', 'ncbizct');

-- ---------------------------------------------------------------------------
-- 2. Denominator by court type and era (one scan; cached between runs)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS :"schema".decisions_by_ctype_era AS
SELECT ct.court_type,
       CASE WHEN c.date_filed < '2023-01-01' THEN 'pre_ai'
            WHEN c.date_filed < '2024-01-01' THEN 'early_ai'
            ELSE 'ai_mainstream' END AS era,
       count(*) AS decisions
FROM search_opinioncluster c
JOIN search_docket d ON d.id = c.docket_id
JOIN :"schema".court_types ct ON ct.court_id = d.court_id
WHERE c.date_filed >= '1950-01-01'
GROUP BY 1, 2;

-- ---------------------------------------------------------------------------
-- 3. Unique findings, deduplicated by text fingerprint
-- ---------------------------------------------------------------------------
DROP TABLE IF EXISTS :"schema".findings_final;
CREATE TABLE :"schema".findings_final AS
WITH yh AS (
  SELECT h.cluster_id, h.court_id, h.date_filed, h.case_name, h.family,
         v.sanction_or_reprimand, v.ai_generated, v.role, v.misquoter_role_confidence,
         md5(regexp_replace(lower(substr(h.snippet, greatest(h.match_pos - 300, 1), 900)),
                            '\s+', ' ', 'g')) AS txt
  FROM :"schema".misquote_hits h
  JOIN :"schema".misquote_verdicts v USING (hit_id)
  WHERE v.verdict = 'yes' AND h.date_filed IS NOT NULL
),
d AS (
  SELECT cluster_id,
         min(court_id)   AS court_id,
         min(date_filed) AS date_filed,
         min(case_name)  AS case_name,
         string_agg(DISTINCT txt, ',' ORDER BY txt) AS fp,
         bool_or(family = 'fabrication') AS has_fabrication,
         bool_or(family = 'misquote')    AS has_misquote,
         bool_and(family = 'ai_vocab')   AS ai_wording_only,
         max(sanction_or_reprimand) >= 0.7 AS sanctioned,
         max(ai_generated) >= 0.7          AS ai_said_involved,
         (array_agg(role ORDER BY misquoter_role_confidence DESC NULLS LAST))[1] AS role,
         bool_or(role = 'pro_se') AS pro_se
  FROM yh
  GROUP BY cluster_id
),
r AS (
  SELECT d.*,
         row_number() OVER (PARTITION BY court_id, date_filed, fp ORDER BY cluster_id) AS rn,
         count(*)     OVER (PARTITION BY court_id, date_filed, fp)                     AS copies
  FROM d
)
SELECT r.cluster_id, r.court_id, coalesce(ct.court_type, 'other') AS court_type,
       r.date_filed, extract(year FROM r.date_filed)::int AS yr,
       CASE WHEN r.date_filed < '2023-01-01' THEN 'pre_ai'
            WHEN r.date_filed < '2024-01-01' THEN 'early_ai'
            ELSE 'ai_mainstream' END AS era,
       r.case_name,
       lower(trim(split_part(coalesce(r.case_name, ''), ' v. ', 1))) AS first_party,
       r.copies, r.has_fabrication, r.has_misquote, r.ai_wording_only,
       r.sanctioned, r.ai_said_involved, r.role, r.pro_se
FROM r
LEFT JOIN :"schema".court_types ct USING (court_id)
WHERE r.rn = 1;

CREATE INDEX ON :"schema".findings_final (era);
CREATE INDEX ON :"schema".findings_final (yr);

\echo '=== 0. Deduplication effect: decisions with a yes finding vs unique rulings ==='
SELECT era, sum(copies) AS decisions, count(*) AS unique_rulings,
       round(100.0 * (1 - count(*)::numeric / sum(copies)), 1) AS pct_removed
FROM :"schema".findings_final WHERE yr >= 1950
GROUP BY era ORDER BY min(date_filed);

-- ---------------------------------------------------------------------------
-- 4. Headline: rates by era
-- ---------------------------------------------------------------------------
\echo '=== A. Headline by era (per 10,000 decisions; era-neutral excludes AI-only wording) ==='
WITH den AS (
  SELECT CASE WHEN yr < 2023 THEN 'pre_ai' WHEN yr < 2024 THEN 'early_ai' ELSE 'ai_mainstream' END AS era,
         sum(decisions) AS decisions
  FROM :"schema".decisions_per_year WHERE yr >= 1950 GROUP BY 1
)
SELECT f.era, d.decisions,
       count(*) FILTER (WHERE NOT f.ai_wording_only)                                   AS findings,
       round(10000.0 * count(*) FILTER (WHERE NOT f.ai_wording_only) / d.decisions, 2) AS per_10k,
       count(*)                                                                        AS findings_incl_ai_wording,
       round(10000.0 * count(*) / d.decisions, 2)                                      AS per_10k_incl_ai_wording,
       round(100.0 * avg(f.sanctioned::int), 1)       AS pct_sanctioned,
       round(100.0 * avg(f.has_fabrication::int), 1)  AS pct_fabrication_wording,
       round(100.0 * avg(f.ai_said_involved::int), 1) AS pct_court_says_ai,
       round(100.0 * avg(f.pro_se::int), 1)           AS pct_pro_se_lower_bound
FROM :"schema".findings_final f JOIN den d USING (era)
WHERE f.yr >= 1950
GROUP BY f.era, d.decisions
ORDER BY min(f.date_filed);

\echo '=== B. Fabrication vs other misrepresentation, per 10,000 decisions, by era ==='
WITH den AS (
  SELECT CASE WHEN yr < 2023 THEN 'pre_ai' WHEN yr < 2024 THEN 'early_ai' ELSE 'ai_mainstream' END AS era,
         sum(decisions) AS decisions
  FROM :"schema".decisions_per_year WHERE yr >= 1950 GROUP BY 1
)
SELECT f.era,
       round(10000.0 * count(*) FILTER (WHERE f.has_fabrication) / d.decisions, 2)                         AS fabrication_per_10k,
       round(10000.0 * count(*) FILTER (WHERE NOT f.has_fabrication AND NOT f.ai_wording_only) / d.decisions, 2) AS other_per_10k,
       round(10000.0 * count(*) FILTER (WHERE f.sanctioned) / d.decisions, 2)                                AS sanctioned_per_10k
FROM :"schema".findings_final f JOIN den d USING (era)
WHERE f.yr >= 1950
GROUP BY f.era, d.decisions
ORDER BY min(f.date_filed);

\echo '=== C. Year-by-year series, 2000 onward (current year is partial) ==='
SELECT d.yr, d.decisions,
       count(f.cluster_id) FILTER (WHERE NOT f.ai_wording_only)                                    AS findings,
       round(10000.0 * count(f.cluster_id) FILTER (WHERE NOT f.ai_wording_only) / d.decisions, 2) AS per_10k,
       round(10000.0 * count(f.cluster_id) FILTER (WHERE f.has_fabrication) / d.decisions, 2)      AS fabrication_per_10k,
       round(10000.0 * count(f.cluster_id) FILTER (WHERE NOT f.has_fabrication AND NOT f.ai_wording_only) / d.decisions, 2) AS other_per_10k,
       count(f.cluster_id) FILTER (WHERE f.sanctioned)       AS sanctioned,
       count(f.cluster_id) FILTER (WHERE f.ai_said_involved) AS court_says_ai
FROM :"schema".decisions_per_year d
LEFT JOIN :"schema".findings_final f ON f.yr = d.yr
WHERE d.yr BETWEEN 2000 AND extract(year FROM now())::int
GROUP BY d.yr, d.decisions
ORDER BY d.yr;

\echo '=== D. Court type x era (compare each court type with itself over time) ==='
SELECT f.court_type, f.era,
       count(*) FILTER (WHERE NOT f.ai_wording_only)                                   AS findings,
       den.decisions,
       round(10000.0 * count(*) FILTER (WHERE NOT f.ai_wording_only) / den.decisions, 2) AS per_10k,
       round(100.0 * avg(f.sanctioned::int), 1) AS pct_sanctioned,
       round(100.0 * avg(f.pro_se::int), 1)     AS pct_pro_se
FROM :"schema".findings_final f
JOIN :"schema".decisions_by_ctype_era den USING (court_type, era)
WHERE f.yr >= 1950
GROUP BY f.court_type, f.era, den.decisions
ORDER BY f.court_type, CASE f.era WHEN 'pre_ai' THEN 1 WHEN 'early_ai' THEN 2 ELSE 3 END;

\echo '=== E. Who: role share within each era (Jev roles; pro se is a lower bound) ==='
SELECT era, coalesce(CASE WHEN pro_se THEN 'pro_se' ELSE role END, 'unknown') AS role,
       count(*) AS findings,
       round(100.0 * count(*) / sum(count(*)) OVER (PARTITION BY era), 1) AS pct_of_era
FROM :"schema".findings_final
WHERE yr >= 1950
GROUP BY era, 2
ORDER BY CASE era WHEN 'pre_ai' THEN 1 WHEN 'early_ai' THEN 2 ELSE 3 END, findings DESC;

\echo '=== F. Concentration check: is any one filer driving a row? (rows with 5+ findings) ==='
WITH p AS (
  SELECT court_type, era, first_party, count(*) AS n
  FROM :"schema".findings_final WHERE yr >= 1950
  GROUP BY 1, 2, 3
),
t AS (
  SELECT court_type, era, sum(n) AS findings, count(*) AS distinct_first_parties, max(n) AS top_n
  FROM p GROUP BY 1, 2
)
SELECT t.court_type, t.era, t.findings, t.distinct_first_parties,
       (SELECT p.first_party FROM p
         WHERE p.court_type = t.court_type AND p.era = t.era
         ORDER BY p.n DESC LIMIT 1) AS top_first_party,
       t.top_n,
       round(100.0 * t.top_n / t.findings, 1) AS top_share_pct
FROM t
WHERE t.findings >= 5
ORDER BY top_share_pct DESC
LIMIT 25;

\echo '=== G. Sensitivity: counting Jev "unsure" as findings too (deduplicated) ==='
WITH yh AS (
  SELECT h.cluster_id, h.court_id, h.date_filed, h.family, v.verdict,
         md5(regexp_replace(lower(substr(h.snippet, greatest(h.match_pos - 300, 1), 900)),
                            '\s+', ' ', 'g')) AS txt
  FROM :"schema".misquote_hits h
  JOIN :"schema".misquote_verdicts v USING (hit_id)
  WHERE v.verdict IN ('yes', 'unsure') AND h.date_filed >= '1950-01-01'
),
d AS (
  SELECT cluster_id, min(court_id) AS court_id, min(date_filed) AS date_filed,
         string_agg(DISTINCT txt, ',' ORDER BY txt) AS fp,
         bool_and(family = 'ai_vocab') AS ai_only,
         bool_or(verdict = 'yes') AS any_yes
  FROM yh GROUP BY cluster_id
),
u AS (
  SELECT DISTINCT ON (court_id, date_filed, fp) *
  FROM d ORDER BY court_id, date_filed, fp, cluster_id
),
den AS (
  SELECT CASE WHEN yr < 2023 THEN 'pre_ai' WHEN yr < 2024 THEN 'early_ai' ELSE 'ai_mainstream' END AS era,
         sum(decisions) AS decisions
  FROM :"schema".decisions_per_year WHERE yr >= 1950 GROUP BY 1
)
SELECT den.era,
       round(10000.0 * count(*) FILTER (WHERE u.any_yes AND NOT u.ai_only) / den.decisions, 2) AS yes_only_per_10k,
       round(10000.0 * count(*) FILTER (WHERE NOT u.ai_only) / den.decisions, 2)               AS yes_plus_unsure_per_10k
FROM u
JOIN den ON den.era = CASE WHEN u.date_filed < '2023-01-01' THEN 'pre_ai'
                           WHEN u.date_filed < '2024-01-01' THEN 'early_ai'
                           ELSE 'ai_mainstream' END
GROUP BY den.era, den.decisions
ORDER BY CASE den.era WHEN 'pre_ai' THEN 1 WHEN 'early_ai' THEN 2 ELSE 3 END;
