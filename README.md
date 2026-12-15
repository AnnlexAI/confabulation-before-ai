# Confabulation Before AI

Data and code for a study of how often U.S. courts found that a filing misquoted, mischaracterized or invented legal authority, before and after generative AI.

- **Article:** https://annlex.com/research/confabulation-before-ai/
- **Full methodology:** https://annlex.com/research/confabulation-before-ai/methodology/
- **Author:** Doug Hall, Annlex Systems LLC

## What we found

Courts were catching lawyers misrepresenting the law long before ChatGPT. The study searched about 10.5 million opinions (about 10 million dated decisions) from CourtListener for passages where a court said a filing misquoted, mischaracterized or invented legal authority, then classified and validated every match.

| Findings per 10,000 decisions | Before 2023 | 2023 | 2024 onward |
|---|---:|---:|---:|
| All findings | 5.77 | 9.86 | 19.51 |

- **The pre-AI baseline.** Before 2023, courts made such a finding in about 1 of every 1,700 decisions. Citations to authority that doesn't exist were rare: about 3 per 100,000 decisions (0.31 per 10,000).
- **What changed.** From 2024 on, the overall rate is about 1 in 500 decisions, 3.4 times the baseline. Most of the increase is nonexistent authority, which rose from 0.31 to 10.98 per 10,000. Findings that real authority was misquoted or mischaracterized rose modestly, from 5.46 to 8.53.
- **How courts responded.** The share of findings with a sanction rose from 1.1% to 15.1%. In 2024 and later, courts said AI was involved in 22.3% of findings.
- **Who filed them.** Self-represented (pro se) filers went from 1.7% of findings to 30.7%, and that figure is a lower bound. Before 2023, judges made 1,049 of the 3,953 findings of misread or misquoted precedent (26.5%).

Every number above is computed by the scripts in this repository and appears in `data/results/`, except the judges figure, which counts the `pre_ai` rows of `data/findings.csv` with `has_fabrication` false, by `role`.

## What's in this repository

```
sql/01_misquote_hunt.sql            Step 1: regex search of the corpus
sql/00_setup.sql                    Setup, run after step 1: decision counts and the hand labels
scripts/02_jev_misquote_triage.py   Step 2: classify each hit (TypeSafe Jev)
scripts/03_sonnet_checker.py        Step 3: second-rater check (Claude Sonnet 5.5)
sql/04_misquote_trends_final.sql    Step 4: deduplicate, compute rates, build the results tables
sql/export_public_data.sql          Writes the CSV files below

data/findings.csv                   One row per court finding, after deduplication
data/hit_scores.csv                 All 22,477 search hits with their classifier scores and verdicts
data/results/                       The results tables (headline, by year, court type, role, sensitivity, ...)
validation/hand_labels.csv          50 blind hand labels, before and after adjudication
validation/sonnet_checks.csv        The second rater's verdicts
validation/recall.md                How the recall estimate is computed
docs/schema.md                      CourtListener tables and columns used, checked against CourtListener's models
docs/data-dictionary.md             Every column in every CSV
```

## How the study works

1. **Search.** PostgreSQL regular expressions find phrases such as "selectively quoted," "mischaracterized the holding," "nonexistent case" and "could not locate the cited authority." There are three pattern families: misquoting, nonexistent authority and AI vocabulary. All patterns are in `sql/01_misquote_hunt.sql`.
2. **Classify.** Each hit's surrounding passage goes to TypeSafe's Jev model with eight yes/no questions and two multiple-choice questions. These ask whether the passage concerns legal authority, whether the court agrees the error happened, who made it, whether there was a sanction, and whether AI was involved. Verdict thresholds live in a SQL view, so they can be changed without re-scoring.
3. **Count a finding only if:**
   - the court itself says it,
   - it concerns legal authority (cases, statutes, rules, agency guidance or secondary sources, not the record or private documents), and
   - the court agrees it happened.

   "Misstated the holding" counts. "The case doesn't support the argument" does not.
4. **Validate.** Hand labels on a stratified sample, a second model (Claude Sonnet 5.5) as an independent rater, and adjudication of disagreements, with the original labels kept.
5. **Deduplicate and count.** Near-identical passages in the same court on the same date are merged into one finding, and rates are computed per 10,000 decisions in each era.

## Validation

| Measure | Result |
|---|---|
| Precision of "yes" verdicts | 96 to 98 of 100 (see below) |
| Recall among the 22,477 search hits | about 85% (84–87%; see `validation/recall.md`) |
| Second rater vs. adjudicated hand labels | 49 of 50 agree, Cohen's κ = 0.96 |
| Range of the headline ratio across sensitivity checks | 3.2× to 3.4× |

**Precision.** On 100 hits drawn at random from Jev's `yes` pile, Sonnet confirmed 96 as findings, rejected 2 and was unsure on 2. Those 4 were then reviewed by hand, and the study reported 98 of 100. The final call on each of the 4 was not recorded, so this repository can show only the range: 96 of 100 counting Sonnet's confirmations alone (95% CI 90.2–98.4%), 98 of 100 as reported (95% CI 93.0–99.4%).

Details are in `validation/README.md` and the methodology.

## Reproducing the study

**You need:**
- PostgreSQL 15 or later, with CourtListener's bulk data loaded for `search_opinion`, `search_opinioncluster`, `search_docket` and `search_court`
- Python 3.10 or later, and `pip install -r requirements.txt`
- A TypeSafe API key, for step 2
- An Anthropic API key, for step 3 (optional; validation only)

Copy `.env.example` to `.env` and fill it in. The scripts use the standard `PG*` environment variables, and the study tables go in the schema named by `STUDY_SCHEMA` (default `research`).

```bash
# 1. Search. Use -v sample=1 for a quick 1% rehearsal, or 100 for the full corpus.
psql -v sample=100 -f sql/01_misquote_hunt.sql

# Setup: decision counts and the hand labels (rerun it whenever you rerun step 1)
psql -f sql/00_setup.sql

# 2. Classify every hit
python scripts/02_jev_misquote_triage.py

# 3. Optional second-rater check (Anthropic Message Batches API)
python scripts/03_sonnet_checker.py --help

# 4. Results
psql -f sql/04_misquote_trends_final.sql
```

**Expect slightly different counts.** This study used CourtListener bulk data loaded in fall 2026; the latest opinion in the study is dated September 23, 2026: about 10.5 million opinions, about 10 million of them in decisions with a filing date (9,995,946). Table and column names were checked against CourtListener commit `16c937bda21211b5ce26e6aac1233961beb3347e` (see `docs/schema.md`). A newer release adds and corrects decisions, so counts will move a little, but the rates should not move much.

**Cost and time.** The full Jev pass over 22,477 hits used about 42.8 million input tokens and 7.0 million output tokens, and took about nine minutes at the default concurrency. The Sonnet validation batches cost a few dollars.

**Models used:** TypeSafe `jev-latest`, which resolved to `jev-1.14.0`, and Anthropic `claude-sonnet-5-5`.

## Limitations

The search finds only findings that courts wrote down in words the patterns match, so these are rates of *detected and reported* problems, not of all problems. CourtListener's coverage varies by court and year, especially for state trial courts. Rates in small categories, such as bankruptcy and state trial courts, rest on few findings. The full discussion is in the methodology.

## Privacy and corrections

Court opinions are public records. Even so, this repository does not list the names of self-represented filers, and it contains no opinion text. Each finding links to the opinion on CourtListener and Annlex instead. Findings are about cases, not individual lawyers. To report an error or ask for a change, open an issue or write to info@annlex.com.

## License

- Code: MIT (`LICENSE`)
- Data in `data/` and `validation/`: CC BY 4.0 (`LICENSE-DATA`)
- Court opinions come from [CourtListener](https://www.courtlistener.com), a project of Free Law Project.

## Citation

See `CITATION.cff`, or cite as:

> Doug Hall. *Confabulation Before AI: Court Findings of Misquoted and Nonexistent Legal Authority, 2000–2026.* Annlex Systems LLC, 2026. https://github.com/AnnlexAI/confabulation-before-ai

## About the author

Doug Hall builds [Annlex](https://annlex.com), a legal research tool grounded in CourtListener's case law that uses Claude. The author is not an attorney, and nothing here is legal advice.
