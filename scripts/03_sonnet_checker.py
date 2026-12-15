#!/usr/bin/env python3
"""
03_sonnet_checker.py — step 3 of 4: second-rater check (validation only).

Sends passages from the study schema's misquote_hits table to Claude Sonnet via
the Message Batches API, with the same labeling rule used for the hand labels.
Sonnet sees only the passage and case metadata: never Jev's scores, never the
hand labels. Results go to sonnet_checks; agreement is reported against the
hand labels (misquote_hits.truth) and against Jev's verdict.

Inputs:  <schema>.misquote_hits, <schema>.misquote_verdicts (steps 1-2), and
         <schema>.label_sample (the 50 hand-labeled hits; created by sql/00_setup.sql).
Outputs: <schema>.checker_sample, <schema>.sonnet_checks; files
         sonnet_checker_last_batch.txt and checker_disagreements.csv in the
         current directory (both gitignored).
Model:   claude-sonnet-5-5.

Configuration (environment variables; see .env.example):
  ANTHROPIC_API_KEY  required except for --report
  DATABASE_URL       optional libpq connection string; empty or unset uses PG*
  STUDY_SCHEMA       schema holding the study tables (default: research)

Usage:
  # Step 1: check the checker on the 50 hand-labeled hits
  python3 scripts/03_sonnet_checker.py --set labeled

  # Step 2: draw a fresh stratified sample (default 100 per Jev pile) and check it
  python3 scripts/03_sonnet_checker.py --set new --per-pile 100

  # Step 3 (optional): adjudicate the whole "unsure" pile
  python3 scripts/03_sonnet_checker.py --set unsure

  # Report only (no API calls)
  python3 scripts/03_sonnet_checker.py --report

  # Resume waiting on a batch that was already submitted
  python3 scripts/03_sonnet_checker.py --resume msgbatch_...

Requires: pip install -r requirements.txt
"""

import argparse
import csv
import json
import os
import sys
import time

import anthropic
import psycopg2
import psycopg2.extras
from psycopg2 import sql

MODEL = "claude-sonnet-5-5"
SEED = "checker-2026-12"  # fixed, so the "new" sample is reproducible
SCHEMA = os.environ.get("STUDY_SCHEMA", "research")


def q(text):
    """Fill {schema} in a query with the study schema, quoted as an identifier."""
    return sql.SQL(text).format(schema=sql.Identifier(SCHEMA))

ROLES = ["prosecution", "criminal_defense", "government_civil", "plaintiff_side",
         "defendant_side", "pro_se", "judge", "other_or_unclear", "not_applicable"]
AUTHORITY_TYPES = ["binding_law", "agency_guidance", "secondary_source",
                   "private_document", "record_or_testimony", "none"]

RUBRIC = """You are labeling excerpts from U.S. court opinions for a research study on court findings that legal authority was misrepresented.

Decide whether the opinion you are reading contains a finding by the court that someone misquoted, mischaracterized, or cited nonexistent LEGAL AUTHORITY.

Label TRUE only if all three hold:
1. The court itself says it (not merely a party's accusation the court repeats).
2. It concerns legal authority: a case, statute, constitution, court rule, regulation, ordinance, or executive order. Official agency guidance (revenue rulings, advisory circulars, agency manuals) and secondary sources (treatises, law review articles) also count; mark authority_type accordingly.
3. The court agrees it happened. It does not reject the accusation.

Label FALSE if:
- the misquoted material is a private document (contract, lease, bylaws, insurance policy, handbook), the record, testimony, evidence, a jury instruction as given, or a court's own order in the same case;
- the court rejects the accusation or finds no misrepresentation;
- the matched phrase is used in an unrelated sense (e.g. "nonexistent in this case", "does not appear to be in point").

Special cases:
- If the matched phrase sits in a list citing OTHER cases' sanctions, judge the opinion you are reading: TRUE only if this opinion itself finds misrepresented authority.
- A court saying a party's reading "misstates" or "mischaracterizes" a holding counts as TRUE.
- A citation the court treats as an obvious typo for a real provision (wrong section number, wrong volume) is still TRUE, but fabricated_authority is false.

Label UNSURE only if the excerpt genuinely cannot settle it.

who = who made the misrepresentation: prosecution, criminal_defense, government_civil (a government party or lawyer in a civil/administrative case), plaintiff_side, defendant_side, pro_se (self-represented party, regardless of side), judge (any court, judge, dissent or concurrence), other_or_unclear. Use not_applicable when the label is FALSE.

fabricated_authority = true only if the court says the cited authority or quoted language does not exist at all (not merely misread or misquoted).

Record your answer with the record_label tool."""

TOOL = {
    "name": "record_label",
    "description": "Record the label for this excerpt.",
    "strict": True,
    "input_schema": {
        "type": "object",
        "properties": {
            "verdict": {"type": "string", "enum": ["true", "false", "unsure"]},
            "authority_type": {"type": "string", "enum": AUTHORITY_TYPES},
            "who": {"type": "string", "enum": ROLES},
            "fabricated_authority": {"type": "boolean"},
            "reason": {"type": "string", "description": "One sentence, under 30 words."},
        },
        "required": ["verdict", "authority_type", "who", "fabricated_authority", "reason"],
        "additionalProperties": False,
    },
}

SETUP_SQL = """
CREATE TABLE IF NOT EXISTS {schema}.checker_sample (
    hit_id  bigint PRIMARY KEY REFERENCES {schema}.misquote_hits(hit_id) ON DELETE CASCADE,
    stratum text NOT NULL,
    drawn_at timestamptz DEFAULT now()
);
CREATE TABLE IF NOT EXISTS {schema}.sonnet_checks (
    hit_id               bigint PRIMARY KEY REFERENCES {schema}.misquote_hits(hit_id) ON DELETE CASCADE,
    model                text,
    verdict              text,
    authority_type       text,
    who                  text,
    fabricated_authority boolean,
    reason               text,
    input_tokens         int,
    output_tokens        int,
    batch_id             text,
    error                text,
    checked_at           timestamptz DEFAULT now()
);
"""


def connect():
    return psycopg2.connect(os.environ.get("DATABASE_URL", ""))


def draw_new_sample(conn, per_pile):
    """Reproducible stratified draw, excluding the 50 hand-labeled hits and anything drawn before."""
    with conn.cursor() as cur:
        for pile in ("yes", "unsure", "no"):
            cur.execute(
                q("""
                INSERT INTO {schema}.checker_sample (hit_id, stratum)
                SELECT v.hit_id, v.verdict
                FROM {schema}.misquote_verdicts v
                WHERE v.verdict = %s
                  AND v.hit_id NOT IN (SELECT hit_id FROM {schema}.label_sample)
                  AND v.hit_id NOT IN (SELECT hit_id FROM {schema}.checker_sample)
                ORDER BY md5(v.hit_id::text || %s)
                LIMIT %s
                ON CONFLICT DO NOTHING
                """),
                (pile, SEED, per_pile),
            )
    conn.commit()


def fetch_rows(conn, which, recheck):
    where = {
        "labeled": "h.hit_id IN (SELECT hit_id FROM {schema}.label_sample)",
        "new": "h.hit_id IN (SELECT hit_id FROM {schema}.checker_sample)",
        "unsure": "h.hit_id IN (SELECT hit_id FROM {schema}.misquote_verdicts WHERE verdict = 'unsure')",
    }[which]
    if not recheck:
        where += (" AND NOT EXISTS (SELECT 1 FROM {schema}.sonnet_checks s "
                  "WHERE s.hit_id = h.hit_id AND s.error IS NULL)")
    with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute(q(f"""SELECT h.hit_id, h.case_name, h.date_filed, h.court_id,
                               h.match_text, h.snippet
                        FROM {{schema}}.misquote_hits h WHERE {where} ORDER BY h.hit_id"""))
        return cur.fetchall()


def build_request(row):
    user = (
        f"Case: {row['case_name'] or '(unnamed)'}\n"
        f"Court: {row['court_id']}\n"
        f"Date filed: {row['date_filed']}\n"
        f"Matched phrase (where the search hit): \"{row['match_text']}\"\n\n"
        f"Excerpt from the opinion:\n<excerpt>\n{row['snippet']}\n</excerpt>"
    )
    return {
        "custom_id": f"hit-{row['hit_id']}",
        "params": {
            "model": MODEL,
            "max_tokens": 1500,
            "system": [{"type": "text", "text": RUBRIC, "cache_control": {"type": "ephemeral"}}],
            "tools": [TOOL],
            "thinking": {"type": "between_tools"},
            "tool_choice": {"type": "auto"},
            "messages": [{"role": "user", "content": user}],
        },
    }


def submit(client, rows):
    batch = client.messages.batches.create(requests=[build_request(r) for r in rows])
    with open("sonnet_checker_last_batch.txt", "w") as f:
        f.write(batch.id + "\n")
    print(f"Submitted batch {batch.id} with {len(rows)} requests "
          f"(id saved to sonnet_checker_last_batch.txt).", flush=True)
    return batch.id


def wait(client, batch_id):
    while True:
        b = client.messages.batches.retrieve(batch_id)
        c = b.request_counts
        print(f"  {b.processing_status}: {c.succeeded} ok, {c.errored} errored, "
              f"{c.processing} processing", flush=True)
        if b.processing_status == "ended":
            return
        time.sleep(30)


def collect(client, conn, batch_id):
    n_ok = n_err = tin = tout = 0
    with conn.cursor() as cur:
        for res in client.messages.batches.results(batch_id):
            hit_id = int(res.custom_id.split("-", 1)[1])
            if res.result.type != "succeeded":
                n_err += 1
                cur.execute(
                    q("""INSERT INTO {schema}.sonnet_checks (hit_id, model, batch_id, error)
                       VALUES (%s, %s, %s, %s)
                       ON CONFLICT (hit_id) DO UPDATE SET error = EXCLUDED.error,
                         batch_id = EXCLUDED.batch_id, checked_at = now()"""),
                    (hit_id, MODEL, batch_id, res.result.type))
                continue
            msg = res.result.message
            if msg.stop_reason == "max_tokens":
                n_err += 1
                cur.execute(
                    q("""INSERT INTO {schema}.sonnet_checks (hit_id, model, batch_id, error)
                       VALUES (%s, %s, %s, 'max_tokens')
                       ON CONFLICT (hit_id) DO UPDATE SET error = EXCLUDED.error,
                         batch_id = EXCLUDED.batch_id, checked_at = now()"""),
                    (hit_id, MODEL, batch_id))
                continue
            block = next((b for b in msg.content if b.type == "tool_use"), None)
            if block is None:
                n_err += 1
                cur.execute(
                    q("""INSERT INTO {schema}.sonnet_checks (hit_id, model, batch_id, error)
                       VALUES (%s, %s, %s, 'no tool_use block')
                       ON CONFLICT (hit_id) DO UPDATE SET error = EXCLUDED.error, checked_at = now()"""),
                    (hit_id, MODEL, batch_id))
                continue
            d = block.input
            tin += msg.usage.input_tokens or 0
            tout += msg.usage.output_tokens or 0
            n_ok += 1
            cur.execute(
                q("""INSERT INTO {schema}.sonnet_checks
                     (hit_id, model, verdict, authority_type, who, fabricated_authority,
                      reason, input_tokens, output_tokens, batch_id, error)
                   VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,NULL)
                   ON CONFLICT (hit_id) DO UPDATE SET
                     model = EXCLUDED.model, verdict = EXCLUDED.verdict,
                     authority_type = EXCLUDED.authority_type, who = EXCLUDED.who,
                     fabricated_authority = EXCLUDED.fabricated_authority,
                     reason = EXCLUDED.reason, input_tokens = EXCLUDED.input_tokens,
                     output_tokens = EXCLUDED.output_tokens, batch_id = EXCLUDED.batch_id,
                     error = NULL, checked_at = now()"""),
                (hit_id, msg.model, d.get("verdict"), d.get("authority_type"), d.get("who"),
                 d.get("fabricated_authority"), d.get("reason"),
                 msg.usage.input_tokens, msg.usage.output_tokens, batch_id))
    conn.commit()
    # Batch pricing for Sonnet 5.5: $1 / $5 per million tokens (cache reads cheaper).
    est = tin / 1e6 * 1.0 + tout / 1e6 * 5.0
    print(f"Saved {n_ok} labels, {n_err} errors. Tokens in={tin:,} out={tout:,} "
          f"(about ${est:.2f} at batch list prices, before any cache discount).")


def kappa(pairs):
    """Cohen's kappa for binary pairs [(a, b), ...] with values True/False."""
    n = len(pairs)
    if n == 0:
        return None
    po = sum(a == b for a, b in pairs) / n
    pa = sum(a for a, _ in pairs) / n
    pb = sum(b for _, b in pairs) / n
    pe = pa * pb + (1 - pa) * (1 - pb)
    return None if pe == 1 else (po - pe) / (1 - pe)


def report(conn):
    with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        # 1. Sonnet vs your hand labels
        cur.execute(q("""
            SELECT h.hit_id, h.truth, h.true_role, s.verdict, s.who, s.fabricated_authority
            FROM {schema}.misquote_hits h
            JOIN {schema}.sonnet_checks s USING (hit_id)
            WHERE h.truth IS NOT NULL AND s.error IS NULL"""))
        rows = cur.fetchall()
        print("\n=== Sonnet vs your hand labels ===")
        if rows:
            decided = [r for r in rows if r["verdict"] in ("true", "false")]
            pairs = [(r["truth"], r["verdict"] == "true") for r in decided]
            agree = sum(a == b for a, b in pairs)
            k = kappa(pairs)
            print(f"labeled hits checked: {len(rows)}; Sonnet unsure on {len(rows) - len(decided)}")
            if decided:
                print(f"agreement: {agree}/{len(decided)} = {100 * agree / len(decided):.1f}%   "
                      f"Cohen's kappa = {k:.2f}" if k is not None else "kappa undefined")
            for t in (True, False):
                for v in ("true", "false", "unsure"):
                    c = sum(1 for r in rows if r["truth"] == t and r["verdict"] == v)
                    print(f"  you={'T' if t else 'F'} sonnet={v:<6} {c}")
            both_true = [r for r in rows if r["truth"] and r["verdict"] == "true" and r["true_role"]]
            if both_true:
                ra = sum(r["true_role"] == r["who"] for r in both_true)
                print(f"role agreement where both said True: {ra}/{len(both_true)} "
                      f"= {100 * ra / len(both_true):.1f}%")
        else:
            print("no overlap yet (run --set labeled first)")

        # 2. Sonnet vs Jev, by Jev pile
        cur.execute(q("""
            SELECT v.verdict AS jev, s.verdict AS sonnet, count(*) AS n
            FROM {schema}.sonnet_checks s
            JOIN {schema}.misquote_verdicts v USING (hit_id)
            WHERE s.error IS NULL
            GROUP BY 1, 2 ORDER BY 1, 2"""))
        print("\n=== Sonnet vs Jev (all checked hits) ===")
        for r in cur.fetchall():
            print(f"  jev={r['jev']:<7} sonnet={r['sonnet']:<7} {r['n']}")

        # 3. Disagreements to review by hand (new sample only, excluding your labeled 50)
        cur.execute(q("""
            SELECT h.hit_id, v.verdict AS jev, s.verdict AS sonnet, h.case_name, h.date_filed,
                   h.court_id, h.cluster_id, s.who, s.reason, h.match_text
            FROM {schema}.sonnet_checks s
            JOIN {schema}.misquote_verdicts v USING (hit_id)
            JOIN {schema}.misquote_hits h USING (hit_id)
            WHERE s.error IS NULL
              AND h.hit_id IN (SELECT hit_id FROM {schema}.checker_sample)
              AND h.truth IS NULL
              AND (s.verdict = 'unsure'
                   OR (v.verdict = 'yes' AND s.verdict = 'false')
                   OR (v.verdict = 'no'  AND s.verdict = 'true'))
            ORDER BY v.verdict, h.hit_id"""))
        dis = cur.fetchall()
        if dis:
            with open("checker_disagreements.csv", "w", newline="") as f:
                w = csv.DictWriter(f, fieldnames=list(dis[0].keys()) + ["truth", "role", "notes"])
                w.writeheader()
                for r in dis:
                    w.writerow({**r, "truth": "", "role": "", "notes": ""})
            print(f"\n{len(dis)} disagreements in the new sample written to checker_disagreements.csv")
        else:
            print("\nNo disagreements in the new sample to review (or no new sample checked yet).")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--set", choices=["labeled", "new", "unsure"])
    ap.add_argument("--per-pile", type=int, default=100)
    ap.add_argument("--recheck", action="store_true", help="re-run hits already checked")
    ap.add_argument("--resume", help="batch id to wait for and collect")
    ap.add_argument("--report", action="store_true", help="only print the agreement report")
    args = ap.parse_args()

    conn = connect()
    with conn.cursor() as cur:
        cur.execute(q(SETUP_SQL))
    conn.commit()

    if args.report:
        report(conn)
        return

    if not os.environ.get("ANTHROPIC_API_KEY"):
        sys.exit("ANTHROPIC_API_KEY is not set")
    client = anthropic.Anthropic()

    if args.resume:
        batch_id = args.resume
    else:
        if not args.set:
            sys.exit("choose --set labeled | new | unsure (or --report / --resume)")
        if args.set == "new":
            draw_new_sample(conn, args.per_pile)
        rows = fetch_rows(conn, args.set, args.recheck)
        if not rows:
            print("Nothing to check (all already done; use --recheck to redo).")
            report(conn)
            return
        print(f"{len(rows)} passages to check with {MODEL}.")
        batch_id = submit(client, rows)

    wait(client, batch_id)
    collect(client, conn, batch_id)
    report(conn)


if __name__ == "__main__":
    main()
