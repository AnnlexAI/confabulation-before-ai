#!/usr/bin/env python3
"""
02_jev_misquote_triage.py — step 2 of 4: classify each search hit with TypeSafe Jev.

Sends each row of the study schema's misquote_hits table to TypeSafe's Jev
(System One) as a "speculative fan-out": several narrow Noul (yes/no
probability) questions plus Choice questions, all in one request per snippet.
Raw answers are stored in misquote_jev; the final verdict is computed in SQL
(see the misquote_verdicts view at the bottom of SETUP_SQL) so thresholds can be
tuned without re-calling Jev.

Inputs:  <schema>.misquote_hits (from sql/01_misquote_hunt.sql).
Outputs: <schema>.misquote_jev (raw scores) and the <schema>.misquote_verdicts view.
Model:   jev-latest, which resolved to jev-1.14.0 for this study.

Configuration (environment variables; see .env.example):
  TYPESAFE_API_KEY   required
  DATABASE_URL       optional libpq connection string; empty or unset uses PG*
  STUDY_SCHEMA       schema holding the study tables (default: research)

Usage:
  python3 scripts/02_jev_misquote_triage.py --limit 5 --print     # smoke test
  python3 scripts/02_jev_misquote_triage.py                       # all unscored hits
  python3 scripts/02_jev_misquote_triage.py --concurrency 4 --rescore

Requires: pip install -r requirements.txt
"""

import argparse
import asyncio
import json
import os
import sys
import time

import httpx
import psycopg2
import psycopg2.extras
from psycopg2 import sql

API_URL = "https://api.typesafe.ai/v1/systemone"
MODEL = "jev-latest"
SCHEMA = os.environ.get("STUDY_SCHEMA", "research")


def q(text):
    """Fill {schema} in a query with the study schema, quoted as an identifier."""
    return sql.SQL(text).format(schema=sql.Identifier(SCHEMA))

# ---------------------------------------------------------------------------
# Questions. One narrow condition per Noul, phrased so "yes" = high value.
# IDs are ours; Jev never sees them.
# ---------------------------------------------------------------------------
QUESTIONS = {
    "about_legal_authority": {
        "type": "noul",
        "instructions": (
            "Does the court say that a quotation of, or statement about, legal "
            "authority (a court opinion, statute, rule, or regulation) was "
            "inaccurate, misquoted, cropped, taken out of context, or "
            "mischaracterized?"
        ),
        "criteria": {
            "true": "The inaccuracy concerns what a case, statute, rule, or "
                    "regulation says or holds.",
            "false": "The inaccuracy concerns something else (testimony, a "
                     "witness, a news report, a contract, the record), or no "
                     "inaccuracy is found.",
        },
    },
    "about_witness_or_press": {
        "type": "noul",
        "instructions": (
            "Is the misquotation being discussed about a witness, testimony, a "
            "deposition, a news report, or something a person said, rather "
            "than about legal authority?"
        ),
    },
    "attributed_to_counsel_or_party": {
        "type": "noul",
        "instructions": (
            "Does the court attribute the misquotation or mischaracterization "
            "to a lawyer, a party, or a party's brief, motion, or argument?"
        ),
    },
    "attributed_to_judge": {
        "type": "noul",
        "instructions": (
            "Does the court attribute the mischaracterization to another judge, "
            "a dissent, a concurrence, or a lower court?"
        ),
    },
    "court_agrees_it_happened": {
        "type": "noul",
        "instructions": (
            "Does the court itself conclude that the misquotation or "
            "mischaracterization actually occurred (rather than rejecting the "
            "accusation or merely reciting a party's claim)?"
        ),
    },
    "sanction_or_reprimand": {
        "type": "noul",
        "instructions": (
            "Did the court sanction, reprimand, refer for discipline, or "
            "formally rebuke counsel or a party for the misquotation or "
            "mischaracterization?"
        ),
    },
    "ai_generated": {
        "type": "noul",
        "instructions": (
            "Does the passage say the inaccurate citation or quotation was "
            "produced with generative AI (for example ChatGPT)?"
        ),
    },
    "misquoter_pro_se": {
        "type": "noul",
        "instructions": (
            "Was the misquotation or mischaracterization made by a party "
            "representing themselves without a lawyer (pro se)?"
        ),
    },
    "misquoter_role": {
        "type": "choice",
        "instructions": (
            "Who made the misquotation or mischaracterization of legal "
            "authority that the court discusses?"
        ),
        "criteria": {
            "prosecution": "A prosecutor or the government as the prosecuting "
                           "party in a criminal case (e.g., the State, the "
                           "People, the United States Attorney).",
            "criminal_defense": "A criminal defendant or their lawyer.",
            "government_civil": "A government party or government lawyer in a "
                                "civil or administrative case (e.g., the "
                                "Justice Department defending an agency, a "
                                "state attorney general, a city).",
            "plaintiff_side": "A private plaintiff, petitioner, claimant, or "
                              "their lawyer in a civil case.",
            "defendant_side": "A private defendant, respondent, or their "
                              "lawyer in a civil case.",
            "judge": "A judge or court: a trial court, a lower court, a "
                     "dissenting or concurring judge, or an agency "
                     "adjudicator.",
            "other_or_unclear": "Someone else (an expert, an amicus, a "
                                "commentator), or the passage does not make "
                                "clear who it was.",
        },
    },
    "how": {
        "type": "choice",
        "instructions": "How was the legal authority misrepresented?",
        "criteria": {
            "omitted_language": "Words, sentences, or qualifiers were left out "
                                "of a quotation, changing its meaning.",
            "wrong_holding": "The holding or rule of a case was stated "
                             "incorrectly or overstated.",
            "out_of_context": "Accurate words were used in a context that "
                              "changes their meaning (e.g., dicta presented as "
                              "a holding, or a different statute or setting).",
            "nonexistent": "The cited case or quotation does not exist.",
            "other": "None of the above, or legal authority is not involved.",
        },
    },
}

SETUP_SQL = """
ALTER TABLE {schema}.misquote_hits ADD COLUMN IF NOT EXISTS truth boolean;  -- your hand labels

CREATE TABLE IF NOT EXISTS {schema}.misquote_jev (
    hit_id                         bigint PRIMARY KEY
                                   REFERENCES {schema}.misquote_hits(hit_id) ON DELETE CASCADE,
    about_legal_authority          real,
    about_witness_or_press         real,
    attributed_to_counsel_or_party real,
    attributed_to_judge            real,
    court_agrees_it_happened       real,
    sanction_or_reprimand          real,
    ai_generated                   real,
    how                            text,
    how_confidence                 real,
    raw                            jsonb,
    jev_model                      text,
    input_tokens                   int,
    output_tokens                  int,
    error                          text,
    scored_at                      timestamptz DEFAULT now()
);

-- Columns added for the "who" breakdown (safe to re-run).
ALTER TABLE {schema}.misquote_jev
  ADD COLUMN IF NOT EXISTS misquoter_pro_se          real,
  ADD COLUMN IF NOT EXISTS misquoter_role            text,
  ADD COLUMN IF NOT EXISTS misquoter_role_confidence real;

-- The view's column list changes, so drop and recreate it.
DROP VIEW IF EXISTS {schema}.misquote_verdicts;

-- Verdict lives in SQL so thresholds can change without re-scoring.
-- 0.7 / 0.3 follow Jev's suggested starting points for Noul values.
CREATE OR REPLACE VIEW {schema}.misquote_verdicts AS
SELECT h.hit_id, h.opinion_id, h.case_name, h.date_filed, h.court_id,
       h.label, h.match_text, h.truth,
       j.about_legal_authority, j.about_witness_or_press,
       j.attributed_to_counsel_or_party, j.attributed_to_judge,
       j.court_agrees_it_happened, j.sanction_or_reprimand, j.ai_generated,
       j.misquoter_pro_se, j.misquoter_role, j.misquoter_role_confidence,
       j.how, j.how_confidence, j.jev_model, j.error, j.scored_at,
       CASE
         WHEN j.error IS NOT NULL THEN 'error'
         WHEN j.about_legal_authority >= 0.7
          AND j.about_witness_or_press < 0.5
          AND j.court_agrees_it_happened >= 0.5            THEN 'yes'
         WHEN j.about_legal_authority <= 0.3
           OR j.about_witness_or_press >= 0.7              THEN 'no'
         ELSE 'unsure'
       END AS verdict,
       CASE
         WHEN j.attributed_to_counsel_or_party >= 0.6 THEN 'counsel_or_party'
         WHEN j.attributed_to_judge >= 0.6            THEN 'judge'
         ELSE 'unclear'
       END AS who,
       -- Fine-grained role; pro se overrides the side, low-confidence -> unclear.
       CASE
         WHEN j.misquoter_pro_se >= 0.7 THEN 'pro_se'
         WHEN j.misquoter_role_confidence < 0.4 THEN 'other_or_unclear'
         ELSE j.misquoter_role
       END AS role,
       -- Fact computed by code, not Jev: criminal caption heuristic.
       (h.case_name ~* '^(United States|USA|U\\.S\\.|State|People|Commonwealth)( of [A-Za-z ]+)? v\\.?\\M'
        OR h.case_name ~* '\\mv\\.? (United States|State|People|Commonwealth)$')
         AS caption_suggests_government_party
FROM {schema}.misquote_hits h
JOIN {schema}.misquote_jev j USING (hit_id);
"""


def build_state(row):
    return {
        "case": row["case_name"],
        "court": row["court_id"],
        "date_filed": str(row["date_filed"]) if row["date_filed"] else None,
        "matched_phrase": row["match_text"],
        "passage_from_opinion": row["snippet"],
    }


def parse_answers(payload):
    answers = payload.get("answers", {})
    out = {}
    for qid, q in QUESTIONS.items():
        a = answers.get(qid, {})
        if q["type"] == "noul":
            out[qid] = a.get("noul")
        else:
            out[qid] = a.get("choice")
            out[f"{qid}_confidence"] = a.get("confidence")
    usage = payload.get("usage", {})
    out["jev_model"] = payload.get("model")
    out["input_tokens"] = usage.get("input_tokens")
    out["output_tokens"] = usage.get("output_tokens")
    return out


async def score_one(client, sem, row, retries=5):
    body = {"model": MODEL, "state": build_state(row), "questions": QUESTIONS}
    async with sem:
        delay = 2.0
        for attempt in range(retries):
            try:
                r = await client.post(API_URL, json=body)
                if r.status_code in (429, 500, 502, 503, 504):
                    raise httpx.HTTPStatusError(
                        f"retryable {r.status_code}", request=r.request, response=r)
                r.raise_for_status()
                payload = r.json()
                return row["hit_id"], parse_answers(payload), payload, None
            except (httpx.HTTPError, ValueError) as e:
                status = getattr(getattr(e, "response", None), "status_code", None)
                retryable = status in (None, 429, 500, 502, 503, 504)
                if attempt < retries - 1 and retryable:
                    await asyncio.sleep(delay)
                    delay *= 2
                    continue
                detail = str(e)
                if getattr(e, "response", None) is not None:
                    detail += " | " + e.response.text[:500]
                return row["hit_id"], {}, None, detail


def save(conn, hit_id, parsed, payload, error):
    cols = ["about_legal_authority", "about_witness_or_press",
            "attributed_to_counsel_or_party", "attributed_to_judge",
            "court_agrees_it_happened", "sanction_or_reprimand", "ai_generated",
            "misquoter_pro_se", "misquoter_role", "misquoter_role_confidence",
            "how", "how_confidence", "jev_model", "input_tokens", "output_tokens"]
    vals = [parsed.get(c) for c in cols]
    with conn.cursor() as cur:
        cur.execute(
            q(f"""
            INSERT INTO {{schema}}.misquote_jev (hit_id, {", ".join(cols)}, raw, error)
            VALUES (%s, {", ".join(["%s"] * len(cols))}, %s, %s)
            ON CONFLICT (hit_id) DO UPDATE SET
              {", ".join(f"{c} = EXCLUDED.{c}" for c in cols)},
              raw = EXCLUDED.raw, error = EXCLUDED.error, scored_at = now()
            """),
            [hit_id, *vals, json.dumps(payload) if payload else None, error],
        )
    conn.commit()


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--limit", type=int, default=None)
    ap.add_argument("--concurrency", type=int, default=4)
    ap.add_argument("--rescore", action="store_true",
                    help="re-score hits that already have a Jev result")
    ap.add_argument("--labels", nargs="*",
                    help="only these misquote_hits.label values")
    ap.add_argument("--print", action="store_true",
                    help="print each result as it arrives")
    args = ap.parse_args()

    key = os.environ.get("TYPESAFE_API_KEY")
    if not key:
        sys.exit("TYPESAFE_API_KEY is not set")

    conn = psycopg2.connect(os.environ.get("DATABASE_URL", ""))
    with conn.cursor() as cur:
        cur.execute(q(SETUP_SQL))
    conn.commit()

    where = ["TRUE"]
    params = []
    if not args.rescore:
        where.append("NOT EXISTS (SELECT 1 FROM {schema}.misquote_jev j "
                     "WHERE j.hit_id = h.hit_id AND j.error IS NULL)")
    if args.labels:
        where.append("h.label = ANY(%s)")
        params.append(args.labels)
    query = (f"SELECT hit_id, case_name, court_id, date_filed, match_text, snippet "
           f"FROM {{schema}}.misquote_hits h WHERE {' AND '.join(where)} "
           f"ORDER BY hit_id")
    if args.limit:
        query += f" LIMIT {int(args.limit)}"
    with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute(q(query), params)
        rows = cur.fetchall()

    print(f"{len(rows)} hits to score with {MODEL} "
          f"(concurrency {args.concurrency})", flush=True)
    if not rows:
        return

    headers = {"Authorization": f"Bearer {key}",
               "Content-Type": "application/json"}
    sem = asyncio.Semaphore(args.concurrency)
    t0 = time.time()
    done = errors = in_tok = out_tok = 0

    async with httpx.AsyncClient(headers=headers, timeout=60) as client:
        tasks = [asyncio.create_task(score_one(client, sem, r)) for r in rows]
        for fut in asyncio.as_completed(tasks):
            hit_id, parsed, payload, error = await fut
            save(conn, hit_id, parsed, payload, error)
            done += 1
            if error:
                errors += 1
                print(f"[{hit_id}] ERROR {error}", flush=True)
                if errors >= 5 and errors == done:
                    print("First 5 calls all failed; stopping. Check the key, "
                          "endpoint, and request format.", flush=True)
                    for t in tasks:
                        t.cancel()
                    break
            else:
                in_tok += parsed.get("input_tokens") or 0
                out_tok += parsed.get("output_tokens") or 0
                if args.print:
                    brief = {k: (round(v, 2) if isinstance(v, float) else v)
                             for k, v in parsed.items()
                             if k not in ("jev_model", "input_tokens", "output_tokens")}
                    print(f"[{hit_id}] {json.dumps(brief)}", flush=True)
            if done % 25 == 0:
                print(f"  {done}/{len(rows)} done, {errors} errors, "
                      f"{time.time() - t0:.0f}s", flush=True)

    print(f"\nFinished: {done} scored, {errors} errors, "
          f"{time.time() - t0:.0f}s, tokens in={in_tok} out={out_tok}")
    print(f"Results: SELECT verdict, who, count(*) FROM {SCHEMA}.misquote_verdicts "
          "GROUP BY 1, 2 ORDER BY 1, 2;")
    conn.close()


if __name__ == "__main__":
    asyncio.run(main())
