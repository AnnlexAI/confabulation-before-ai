-- export_public_data.sql
-- Exports the public data files for the Confabulation Before AI repository.
--
-- This script is read-only. It creates TEMP views only and writes nothing to the
-- study schema.
--
-- Run from the repository root, after sql/04_misquote_trends_final.sql:
--   psql -f sql/export_public_data.sql
--   Optional: -v schema=research   (the default)
-- Connection: plain psql, which reads the PG* environment variables.
--
-- Privacy rules applied here:
--   * No opinion text, snippet or context column is exported.
--   * Rows where any rater says the filer was pro se get empty name fields.
--   * No model's free-text reason is exported.
--   * Hit rows use a stable key (opinion_id, pattern). The internal hit_id
--     renumbers whenever step 1 is rerun. (opinion_id, match_pos) is NOT unique:
--     two patterns can match at the same position.
--   * Multi-line queries use COPY ... TO STDOUT \g <file>, which writes the file on
--     the client side exactly as \copy does (\copy only accepts one line).

\set ON_ERROR_STOP on
\if :{?schema} \else \set schema research \endif

-- Guard: the validated study data must be present.
SELECT count(*) = 50 AS labels_ok
FROM :"schema".misquote_hits WHERE truth IS NOT NULL \gset
\if :labels_ok
\else
  \echo 'STOP: expected 50 hand labels in misquote_hits. Wrong database?'
  \quit
\endif

\! mkdir -p data/results validation

---------------------------------------------------------------------------
-- 0. Clusters where ANY rater says the filer was pro se: Jev (role), Sonnet (who)
--    or the hand label (true_role). Names are withheld for these clusters in
--    every export.
---------------------------------------------------------------------------
CREATE TEMP VIEW x_pro_se_clusters AS
SELECT DISTINCT h.cluster_id
FROM :"schema".misquote_hits h
LEFT JOIN :"schema".misquote_verdicts v USING (hit_id)
LEFT JOIN :"schema".sonnet_checks s USING (hit_id)
WHERE v.role = 'pro_se' OR s.who = 'pro_se' OR h.true_role = 'pro_se';

---------------------------------------------------------------------------
-- 1. findings.csv: one row per deduplicated court finding
---------------------------------------------------------------------------
-- All years. Rows before 1950 (in_rate_window = false) are kept but are outside
-- the window the rates use, so the row count is Table A's
-- findings_incl_ai_wording total plus the pre-1950 rows.
CREATE TEMP VIEW x_findings AS
SELECT
  f.cluster_id,
  f.court_id,
  f.court_type,
  f.date_filed,
  f.yr                                       AS year,
  f.era,                                     -- pre_ai | early_ai | ai_mainstream
  (f.yr >= 1950)                             AS in_rate_window,  -- rates and results tables use 1950 on
  CASE WHEN ps.cluster_id IS NOT NULL THEN NULL ELSE f.case_name   END AS case_name,
  CASE WHEN ps.cluster_id IS NOT NULL THEN NULL ELSE f.first_party END AS first_party,
  (ps.cluster_id IS NOT NULL)                AS name_withheld,   -- some rater says pro se
  f.has_fabrication,
  f.has_misquote,
  f.ai_wording_only,                         -- found only through AI vocabulary; excluded from era-neutral rates
  f.sanctioned,
  f.ai_said_involved,
  f.role,
  f.pro_se,                                  -- Jev's pro se flag, as used in the results tables
  f.copies,                                  -- near-identical passages merged into this row
  (SELECT string_agg(DISTINCT h.label, ';' ORDER BY h.label)
     FROM :"schema".misquote_hits h
     JOIN :"schema".misquote_verdicts v USING (hit_id)
    WHERE h.cluster_id = f.cluster_id AND v.verdict = 'yes')   AS matched_patterns,
  'https://www.courtlistener.com/opinion/' || f.cluster_id || '/opinion/' AS courtlistener_url,
  'https://annlex.com/case/' || f.court_id || '/opinion/' || f.cluster_id AS annlex_url
FROM :"schema".findings_final f            -- one row per unique ruling (duplicates already removed)
LEFT JOIN x_pro_se_clusters ps USING (cluster_id);

\copy (SELECT * FROM x_findings ORDER BY date_filed, cluster_id) TO 'data/findings.csv' WITH (FORMAT csv, HEADER)

---------------------------------------------------------------------------
-- 2. hit_scores.csv: every search hit with its Jev scores and verdict (22,477 rows)
---------------------------------------------------------------------------
CREATE TEMP VIEW x_hit_scores AS
SELECT
  h.opinion_id,
  h.cluster_id,
  h.court_id,
  h.date_filed,
  h.match_pos,
  h.family,                                  -- misquote | fabrication | ai_vocab
  h.label                                    AS pattern,
  v.about_legal_authority,
  v.about_witness_or_press,
  v.attributed_to_counsel_or_party,
  v.attributed_to_judge,
  v.court_agrees_it_happened,
  v.sanction_or_reprimand,
  v.ai_generated,
  v.misquoter_pro_se,
  v.misquoter_role,
  v.misquoter_role_confidence,
  v.how,
  v.how_confidence,
  v.verdict,                                 -- yes | no | unsure (thresholds in the view)
  v.who,
  v.role
FROM :"schema".misquote_hits h
LEFT JOIN :"schema".misquote_verdicts v USING (hit_id);

\copy (SELECT * FROM x_hit_scores ORDER BY opinion_id, pattern) TO 'data/hit_scores.csv' WITH (FORMAT csv, HEADER)

---------------------------------------------------------------------------
-- 3. validation/hand_labels.csv: the 50 blind hand labels, before and after adjudication
---------------------------------------------------------------------------
CREATE TEMP VIEW x_hand_labels AS
SELECT
  h.opinion_id,
  h.cluster_id,
  h.match_pos,
  h.family,
  h.label                                    AS pattern,
  ls.verdict                                 AS stratum,       -- Jev pile the hit was drawn from: yes | unsure | no
  v.verdict                                  AS jev_verdict,
  v.role                                     AS jev_role,
  h.truth_original,
  h.truth                                    AS truth_adjudicated,
  h.true_role,
  h.reviewed
FROM :"schema".misquote_hits h
JOIN :"schema".label_sample ls USING (hit_id)
LEFT JOIN :"schema".misquote_verdicts v USING (hit_id)
WHERE h.truth IS NOT NULL;

\copy (SELECT * FROM x_hand_labels ORDER BY opinion_id, pattern) TO 'validation/hand_labels.csv' WITH (FORMAT csv, HEADER)

-- Review notes go to a gitignored draft for Doug to read. They are never committed as is.
-- (\copy does not expand psql variables, so it reads from a temp view.)
CREATE TEMP VIEW x_review_notes AS
SELECT h.opinion_id, h.label AS pattern, h.match_pos, h.review_notes
FROM :"schema".misquote_hits h WHERE h.review_notes IS NOT NULL;
\copy (SELECT * FROM x_review_notes ORDER BY 1, 2) TO 'validation/review_notes_DRAFT.csv' WITH (FORMAT csv, HEADER)

---------------------------------------------------------------------------
-- 4. validation/sonnet_checks.csv: the second rater's verdicts
---------------------------------------------------------------------------
-- sonnet_checks holds one row per hit (hit_id is its primary key), so a recheck
-- overwrites the earlier result; there are no duplicate runs to choose between.
-- settings_version is inferred from the batch (see validation/README.md):
--   v1 = forced tool_choice, max_tokens 400, no strict, no thinking
--   v2 = strict tool, thinking between_tools, tool_choice auto, max_tokens 1500
--        (the settings in scripts/03_sonnet_checker.py)
CREATE TEMP VIEW x_sonnet AS
SELECT
  h.opinion_id,
  h.cluster_id,
  h.match_pos,
  h.label                                    AS pattern,
  cs.stratum                                 AS sample_stratum, -- null = hand-labeled set
  v.verdict                                  AS jev_verdict,
  v.role                                     AS jev_role,
  h.truth                                    AS hand_truth,     -- null when not hand-labeled
  s.verdict                                  AS sonnet_verdict,
  s.authority_type,
  s.who                                      AS sonnet_who,
  s.fabricated_authority,
  CASE s.batch_id
    WHEN 'msgbatch_01QHLdummJCWbMSSnUYBJv4n' THEN 'v1'
    WHEN 'msgbatch_01Bu8QcpZR3e29Kp98uLoDji' THEN 'v1'
    WHEN 'msgbatch_01MVPLYS5ZzhQf3GHVvZmNio' THEN 'v2'
    WHEN 'msgbatch_016LA53wfaqrPQywm3kntefA' THEN 'v2'
  END                                        AS settings_version
  -- Sonnet's free-text reason is not exported: it can name real people.
FROM :"schema".sonnet_checks s
JOIN :"schema".misquote_hits h USING (hit_id)
LEFT JOIN :"schema".checker_sample cs USING (hit_id)
LEFT JOIN :"schema".misquote_verdicts v USING (hit_id)
WHERE s.error IS NULL;

\copy (SELECT * FROM x_sonnet ORDER BY opinion_id, pattern) TO 'validation/sonnet_checks.csv' WITH (FORMAT csv, HEADER)

---------------------------------------------------------------------------
-- 5. data/results/*.csv: one \copy per results table in 04_misquote_trends_final.sql
---------------------------------------------------------------------------
-- One file per results table (0 and A-G) in sql/04_misquote_trends_final.sql.
-- Each reads the tables 04 built; none of them writes.

-- 0. Query copied unchanged from sql/04_misquote_trends_final.sql.
COPY (
SELECT era, sum(copies) AS decisions, count(*) AS unique_rulings,
       round(100.0 * (1 - count(*)::numeric / sum(copies)), 1) AS pct_removed
FROM :"schema".findings_final WHERE yr >= 1950
GROUP BY era ORDER BY min(date_filed)
) TO STDOUT WITH (FORMAT csv, HEADER) \g data/results/0_deduplication.csv

-- A. Query copied unchanged from sql/04_misquote_trends_final.sql.
COPY (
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
ORDER BY min(f.date_filed)
) TO STDOUT WITH (FORMAT csv, HEADER) \g data/results/A_headline.csv

-- B. Query copied unchanged from sql/04_misquote_trends_final.sql.
COPY (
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
ORDER BY min(f.date_filed)
) TO STDOUT WITH (FORMAT csv, HEADER) \g data/results/B_fabrication_vs_other.csv

-- C. Query copied unchanged from sql/04_misquote_trends_final.sql.
COPY (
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
ORDER BY d.yr
) TO STDOUT WITH (FORMAT csv, HEADER) \g data/results/C_by_year.csv

-- D. Query copied unchanged from sql/04_misquote_trends_final.sql.
COPY (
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
ORDER BY f.court_type, CASE f.era WHEN 'pre_ai' THEN 1 WHEN 'early_ai' THEN 2 ELSE 3 END
) TO STDOUT WITH (FORMAT csv, HEADER) \g data/results/D_court_type_by_era.csv

-- E. Query copied unchanged from sql/04_misquote_trends_final.sql.
COPY (
SELECT era, coalesce(CASE WHEN pro_se THEN 'pro_se' ELSE role END, 'unknown') AS role,
       count(*) AS findings,
       round(100.0 * count(*) / sum(count(*)) OVER (PARTITION BY era), 1) AS pct_of_era
FROM :"schema".findings_final
WHERE yr >= 1950
GROUP BY era, 2
ORDER BY CASE era WHEN 'pre_ai' THEN 1 WHEN 'early_ai' THEN 2 ELSE 3 END, findings DESC
) TO STDOUT WITH (FORMAT csv, HEADER) \g data/results/E_role.csv

-- F. F lists first parties. The query is wrapped, unchanged, so that a row's
--    top_first_party is withheld when any finding behind it is pro se by any rater,
--    unless the party is a government (United States, State, People, Commonwealth).
--    Only private persons are withheld.
COPY (
SELECT f.court_type, f.era, f.findings, f.distinct_first_parties,
       CASE WHEN EXISTS (SELECT 1 FROM :"schema".findings_final ff
                          JOIN x_pro_se_clusters ps USING (cluster_id)
                         WHERE ff.yr >= 1950 AND ff.court_type = f.court_type
                           AND ff.era = f.era AND ff.first_party = f.top_first_party)
             AND f.top_first_party !~* '^(the )?(united states|state|people|commonwealth|government)( of .*)?$'
            THEN NULL ELSE f.top_first_party END AS top_first_party,
       f.top_n, f.top_share_pct
FROM (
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
LIMIT 25
) f
) TO STDOUT WITH (FORMAT csv, HEADER) \g data/results/F_concentration.csv

-- G. Query copied unchanged from sql/04_misquote_trends_final.sql.
COPY (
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
ORDER BY CASE den.era WHEN 'pre_ai' THEN 1 WHEN 'early_ai' THEN 2 ELSE 3 END
) TO STDOUT WITH (FORMAT csv, HEADER) \g data/results/G_sensitivity.csv

\echo 'Export complete. Check the row counts against the expected counts in the brief.'
