-- 00_setup.sql
-- Setup: creates the tables the study scripts read but do not create. No study
-- logic: no patterns, no verdicts, no thresholds.
--
-- RUN IT AFTER STEP 1. 01_misquote_hunt.sql drops and recreates misquote_hits,
-- which removes the hand-label columns this script adds. If you rerun step 1,
-- run this script again. The order is: 01, 00_setup, 02, 03, 04.
--
-- Creates, in the study schema (psql variable "schema", default research):
--   decisions_per_year  per-year count of decisions (clusters) with a filing
--                       date; the denominator for Tables A, B, C and G of
--                       04_misquote_trends_final.sql. Kept if it already exists,
--                       so the counts reflect the corpus when it was first built.
--   label_sample        the 50 hand-labeled hits (hit_id, verdict = sampling
--                       stratum, role = Jev's role at the time of the draw), read
--                       by 03_sonnet_checker.py --set labeled and --set new.
--   misquote_hits.truth, truth_original, true_role, reviewed
--                       the hand labels, loaded from validation/hand_labels.csv.
--
-- Hits are matched on (opinion_id, pattern), the stable key; hit_id renumbers
-- whenever step 1 is rerun. On a different CourtListener release some labeled
-- hits may not be found; the script prints how many matched.
--
-- Connection: plain psql, which reads the PG* environment variables.
-- Run from the repository root (the CSV path is relative):
--   psql -f sql/00_setup.sql
--   psql -v schema=my_schema -f sql/00_setup.sql

\set ON_ERROR_STOP on
\if :{?schema} \else \set schema research \endif
\echo 'Study schema:' :"schema"

SELECT to_regclass(format('%I.misquote_hits', :'schema')) IS NOT NULL AS have_hits \gset
\if :have_hits
\else
  \echo 'misquote_hits does not exist in this schema. Run sql/01_misquote_hunt.sql first.'
  \quit
\endif

---------------------------------------------------------------------------
-- 1. Denominator: decisions per year in the corpus.
---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS :"schema".decisions_per_year AS
SELECT extract(year FROM date_filed)::int AS yr,
       count(*)                           AS decisions
FROM search_opinioncluster
WHERE date_filed IS NOT NULL
GROUP BY 1;

---------------------------------------------------------------------------
-- 2. Hand labels: load validation/hand_labels.csv.
---------------------------------------------------------------------------
CREATE TEMP TABLE x_hand_labels (
  opinion_id         integer,
  cluster_id         integer,
  match_pos          integer,
  family             text,
  pattern            text,
  stratum            text,
  jev_verdict        text,
  jev_role           text,
  truth_original     boolean,
  truth_adjudicated  boolean,
  true_role          text,
  reviewed           boolean
);
\copy x_hand_labels FROM 'validation/hand_labels.csv' WITH (FORMAT csv, HEADER)

ALTER TABLE :"schema".misquote_hits
  ADD COLUMN IF NOT EXISTS truth          boolean,
  ADD COLUMN IF NOT EXISTS truth_original boolean,
  ADD COLUMN IF NOT EXISTS true_role      text,
  ADD COLUMN IF NOT EXISTS reviewed       boolean DEFAULT false;

UPDATE :"schema".misquote_hits h
SET truth          = x.truth_adjudicated,
    truth_original = x.truth_original,
    true_role      = x.true_role,
    reviewed       = x.reviewed
FROM x_hand_labels x
WHERE h.opinion_id = x.opinion_id AND h.label = x.pattern;

DROP TABLE IF EXISTS :"schema".label_sample;
CREATE TABLE :"schema".label_sample AS
SELECT h.hit_id, x.stratum AS verdict, x.jev_role AS role
FROM x_hand_labels x
JOIN :"schema".misquote_hits h ON h.opinion_id = x.opinion_id AND h.label = x.pattern;

SELECT (SELECT count(*) FROM x_hand_labels)              AS hand_labels_in_csv,
       (SELECT count(*) FROM :"schema".label_sample)     AS matched_to_hits;
