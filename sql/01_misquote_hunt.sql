-- 01_misquote_hunt.sql
-- Step 1 of 4: regex search of the corpus.
--
-- Finds opinions where a court flags misquoted / mischaracterized authority,
-- and parks one row per (opinion, phrase) with a ~3,000-char snippet for LLM triage.
--
-- Inputs:  CourtListener tables search_opinion, search_opinioncluster, search_docket.
-- Outputs: in the study schema (psql variable "schema", default research):
--          misquote_patterns, misquote_candidates, misquote_hits.
--          WARNING: drops and recreates those tables, and drops misquote_jev
--          CASCADE (Jev scores and the misquote_verdicts view). Point it at a
--          fresh schema if you want to keep an earlier run.
--
-- Connection: plain psql, which reads PGHOST, PGPORT, PGDATABASE, PGUSER and
-- PGPASSWORD (see .env.example).
--
-- Run (the full scan over ~10.5M opinions can take a while):
--   psql -v sample=1   -f sql/01_misquote_hunt.sql   # dry run on ~1% of opinions
--   psql -v sample=100 -f sql/01_misquote_hunt.sql   # full run
--   psql -v schema=my_schema -v sample=1 -f sql/01_misquote_hunt.sql
--
-- Requires: PostgreSQL 15+ (regexp_instr), and a role that can CREATE in the
-- database (not a read-only role).
-- Assumes CourtListener's table names: search_opinion, search_opinioncluster,
-- search_docket. Check with \d search_opinion and adjust the text columns below
-- if yours differ.
--
-- No model is called in this step. Step 2 (scripts/02_jev_misquote_triage.py)
-- scores the hits with TypeSafe jev-latest (jev-1.14.0 in this study); step 3
-- uses claude-sonnet-5-5.

\set ON_ERROR_STOP on
\timing on
\if :{?sample}
\else
  \set sample 100
\endif
\if :{?schema} \else \set schema research \endif
\echo 'Study schema:' :"schema"

SET statement_timeout = 0;
SET max_parallel_workers_per_gather = 4;
SET work_mem = '256MB';

CREATE SCHEMA IF NOT EXISTS :"schema";

-- ---------------------------------------------------------------------------
-- 1. Phrase patterns (PostgreSQL regex, matched case-insensitively).
--    \m / \M are word boundaries. Edit/add rows here; the label travels with
--    each hit so noisy patterns can be filtered out later.
-- ---------------------------------------------------------------------------
DROP TABLE IF EXISTS :"schema".misquote_patterns;
CREATE TABLE :"schema".misquote_patterns (
  label   text PRIMARY KEY,
  family  text NOT NULL,   -- misquote | fabrication | ai_vocab
  pattern text NOT NULL
);

-- family:
--   misquote     = distorting real authority (era-neutral wording)
--   fabrication  = citing authority that doesn't exist (era-neutral wording)
--   ai_vocab     = wording that only exists in the AI era. Reported
--                  separately; NOT used for before/after trend lines, or the
--                  comparison would be biased toward finding more after 2022.
INSERT INTO :"schema".misquote_patterns (label, family, pattern) VALUES
  ('selectively_quoted',     'misquote',    '\mselectively quot(e|es|ed|ing)\M'),
  ('mischaracterized_auth',  'misquote',    '\mmischaracteri[sz](e|es|ed|ing) (\S+ ){0,3}(holding|decision|opinion|precedent|authority)'),
  ('misstated_auth',         'misquote',    '\mmisstat(e|es|ed|ing) (\S+ ){0,3}(holding|decision|precedent|authority)'),
  ('misrepresented_auth',    'misquote',    '\mmisrepresent(s|ed|ing)? (\S+ ){0,3}(holding|decision|precedent|authority)'),
  ('misquoted',              'misquote',    '\mmisquot(e|es|ed|ing|ation|ations)\M'),
  ('omitted_from_quotation', 'misquote',    '\momit(s|ted|ting) (\S+ ){0,4}from (the |its |a |their )?quot'),
  ('distorted_quote',        'misquote',    '\mdistort(s|ed|ing)? (\S+ ){0,2}(quot|authority|holding)'),
  ('cropped_quote',          'misquote',    '\mcropp?(ed|ing) (\S+ ){0,2}quot'),
  ('misleading_ellipsis',    'misquote',    '\mmisleading(ly)? (\S+ ){0,3}ellips'),
  ('ellipsis_misleading',    'misquote',    '\mellips(is|es) (\S+ ){0,6}mislead'),
  ('quote_out_of_context',   'misquote',    '\mquot(e|es|ed|ing|ation|ations) (\S+ ){0,3}out of context'),
  ('fake_authority',         'fabrication', '\m(non-?existent|fictitious|fictional|fake|phantom|made-up|fabricated|bogus|imaginary) (\S+ ){0,2}(case|cases|citation|citations|authority|authorities|quotation|quotations|opinion|opinions|decision|decisions|precedent)\M'),
  -- Requires something *cited/quoted* before "does not exist", so standard
  -- phrases like "a case or controversy does not exist" don't match.
  ('authority_not_exist',    'fabrication', '\m(cited|cites|citing|quoted|quotes|quoting|relied upon|relies upon|relied on|relies on) (\S+ ){0,6}(does|do|did) not (exist|appear)\M'),
  -- Requires "cited/quoted/relied" after the noun, so routine "we could not find
  -- any authority supporting X" (no fabrication) doesn't match.
  ('cannot_locate_auth',     'fabrication', '\m(unable to|could not|cannot|can not) (locate|find) (the |any |such )?(case|cases|citation|citations|authority|authorities|quotation|quoted language|decision|opinion)s? (\S+ ){0,4}(cited|quoted|relied)\M'),
  -- Requires a citation word nearby, so a person "hallucinating" (mental state,
  -- drug cases) doesn't match.
  ('hallucinated',           'ai_vocab',    '(\mhallucinat(e|ed|es|ing|ion|ions) (\S+ ){0,3}(case|cases|citation|citations|authority|authorities|quotation|quotations|opinion|opinions|precedent)\M|\m(case|cases|citation|citations|authority|authorities|quotation|quotations)\M (\S+ ){0,3}(was |were |are |is |been )?hallucinat)'),
  ('generative_ai',          'ai_vocab',    '\m(generative (AI|artificial intelligence)|ChatGPT|large language models?|AI[- ]generated|artificial intelligence (tool|program|platform)s?)\M');

-- Combine all patterns into one alternation for a single pass over the corpus.
SELECT string_agg('(' || pattern || ')', '|') AS combined
FROM :"schema".misquote_patterns
\gset

-- ---------------------------------------------------------------------------
-- 2. Candidate opinions: ONE scan of the corpus (the expensive step).
--    Keeps the raw text so step 3 never touches search_opinion again.
-- ---------------------------------------------------------------------------
DROP TABLE IF EXISTS :"schema".misquote_candidates;
CREATE TABLE :"schema".misquote_candidates AS
SELECT o.id         AS opinion_id,
       o.cluster_id,
       COALESCE(NULLIF(o.plain_text, ''), o.html_with_citations, '') AS body
FROM search_opinion o TABLESAMPLE SYSTEM (:sample)
WHERE o.plain_text          ~* :'combined'
   OR o.html_with_citations ~* :'combined';

SELECT count(*) AS candidate_opinions FROM :"schema".misquote_candidates;

-- ---------------------------------------------------------------------------
-- 3. Hits: one row per (opinion, pattern), snippet centered on the first match,
--    with HTML tags stripped and whitespace collapsed.
-- ---------------------------------------------------------------------------
-- Old Jev scores are keyed to old hit_ids, which are renumbered below, so they
-- must go too (this also drops the misquote_verdicts view). Re-run
-- jev_misquote_triage.py afterwards; it recreates both.
DROP TABLE IF EXISTS :"schema".misquote_jev CASCADE;
DROP TABLE IF EXISTS :"schema".misquote_hits CASCADE;
CREATE TABLE :"schema".misquote_hits AS
WITH c AS (
  SELECT opinion_id,
         cluster_id,
         regexp_replace(regexp_replace(body, '<[^>]+>', ' ', 'g'), '\s+', ' ', 'g') AS txt
  FROM :"schema".misquote_candidates
)
SELECT c.opinion_id,
       c.cluster_id,
       cl.case_name,
       cl.date_filed,
       d.court_id,
       p.label,
       p.family,
       m.pos                                          AS match_pos,
       substr(c.txt, m.pos, 120)                        AS match_text,
       substr(c.txt, greatest(m.pos - 1500, 1), 3000)   AS snippet
FROM c
JOIN :"schema".misquote_patterns p
  ON c.txt ~* p.pattern
CROSS JOIN LATERAL (
  SELECT regexp_instr(c.txt, p.pattern, 1, 1, 0, 'i') AS pos
) m
LEFT JOIN search_opinioncluster cl ON cl.id = c.cluster_id
LEFT JOIN search_docket d          ON d.id  = cl.docket_id;

-- Columns for the LLM triage pass and human review.
ALTER TABLE :"schema".misquote_hits
  ADD COLUMN hit_id         bigserial PRIMARY KEY,
  ADD COLUMN llm_verdict    text,      -- 'yes' | 'no' | 'unsure'
  ADD COLUMN llm_detail     jsonb,     -- misrepresented case, sanction, etc.
  ADD COLUMN llm_model      text,
  ADD COLUMN reviewed       boolean DEFAULT false,
  ADD COLUMN review_notes   text;

CREATE INDEX ON :"schema".misquote_hits (label);
CREATE INDEX ON :"schema".misquote_hits (date_filed);
CREATE INDEX ON :"schema".misquote_hits (llm_verdict);

-- ---------------------------------------------------------------------------
-- 4. Quick summary.
-- ---------------------------------------------------------------------------
SELECT label,
       count(*)                                         AS hits,
       count(*) FILTER (WHERE date_filed < '2022-11-30') AS pre_chatgpt
FROM :"schema".misquote_hits
GROUP BY label
ORDER BY hits DESC;

SELECT (extract(year FROM date_filed)::int / 10) * 10 AS decade,
       count(DISTINCT opinion_id)                    AS opinions
FROM :"schema".misquote_hits
GROUP BY 1
ORDER BY 1;
