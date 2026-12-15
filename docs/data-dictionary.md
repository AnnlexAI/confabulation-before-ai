# Data dictionary

Every column of every CSV in `data/` and `validation/`. Booleans are written `t` / `f`, as PostgreSQL exports them. An empty cell is NULL.

The scripts that produce these files are in `sql/` and `scripts/`, and `sql/export_public_data.sql` writes them. No file contains opinion text, snippets or surrounding context. Every finding links to the opinion instead.

**Name withholding.** Where any rater says the filer was pro se (Jev's `role`, Sonnet's `who` or the hand-assigned `true_role`, on any hit in the same cluster), `case_name` and `first_party` are left empty. The links stay. In Table F, `top_first_party` is withheld on the same rule, except for government parties (United States, State, People, Commonwealth). No model's free-text reason is published.

**Eras.** `pre_ai` = filed through 2022, `early_ai` = 2023, `ai_mainstream` = 2024 onward.

**Shared value lists**

- *Role* (`role`, `jev_role`, `true_role`, `misquoter_role`, `sonnet_who`): `prosecution`, `criminal_defense`, `government_civil` (a government party or lawyer in a civil or administrative case), `plaintiff_side`, `defendant_side`, `pro_se`, `judge` (any court, judge, dissent or concurrence), `other_or_unclear`. `sonnet_who` adds `not_applicable` for FALSE verdicts. `misquoter_role` never takes `pro_se`; Jev's pro se answer is the separate `misquoter_pro_se` score.
- *Pattern* (`pattern`, `matched_patterns`): the labels in `sql/01_misquote_hunt.sql`. **misquote family:** `selectively_quoted`, `mischaracterized_auth`, `misstated_auth`, `misrepresented_auth`, `misquoted`, `omitted_from_quotation`, `distorted_quote`, `cropped_quote`, `misleading_ellipsis`, `ellipsis_misleading`, `quote_out_of_context`. **fabrication family:** `fake_authority`, `authority_not_exist`, `cannot_locate_auth`. **ai_vocab family:** `hallucinated`, `generative_ai`.
- *Court type* (`court_type`): `federal appellate`, `federal district`, `federal bankruptcy`, `federal special`, `state supreme`, `state appellate`, `state trial`, `state specialty`, `attorney general opinions`, `other`. See `docs/schema.md` for the mapping.

## data/findings.csv

One row per court finding after deduplication, all years: 5,736 rows. The rates and results tables use only rows with `in_rate_window = t` (1950 on), which number 5,620. Table A's `findings_incl_ai_wording` is the same 5,620. Its era-neutral `findings` (5,508) also excludes `ai_wording_only` rows. The 116 rows outside the window are pre-AI findings from before 1950.

A cluster appears once. Near-identical rulings (same court, same date, same text around the matches) are merged into the row with the lowest `cluster_id`, and `copies` counts them.

| Column | Type | Meaning | Values |
|---|---|---|---|
| cluster_id | integer | CourtListener opinion cluster (decision) ID | |
| court_id | text | CourtListener court ID | |
| court_type | text | Study court type | Court type list |
| date_filed | date | Decision date (YYYY-MM-DD) | 1801-10-15 to 2026-09-23 |
| year | integer | Year of `date_filed` | |
| era | text | Era of `date_filed` | `pre_ai`, `early_ai`, `ai_mainstream` |
| in_rate_window | boolean | Filed in 1950 or later, the window the rates use | t / f |
| case_name | text | CourtListener case name; empty when withheld or missing | |
| first_party | text | Lowercased text before " v. " in `case_name`, used in Table F; empty when withheld | |
| name_withheld | boolean | Some rater says the filer was pro se, so the names are withheld | t / f |
| has_fabrication | boolean | A `yes` hit came from a fabrication-family pattern | t / f |
| has_misquote | boolean | A `yes` hit came from a misquote-family pattern | t / f |
| ai_wording_only | boolean | Every `yes` hit came from AI-era vocabulary; excluded from era-neutral rates | t / f |
| sanctioned | boolean | Jev's highest `sanction_or_reprimand` score for the cluster is ≥ 0.7 | t / f |
| ai_said_involved | boolean | Jev's highest `ai_generated` score for the cluster is ≥ 0.7 | t / f |
| role | text | Jev role of the most confident `yes` hit | Role list |
| pro_se | boolean | Any `yes` hit has Jev role `pro_se`; the flag the results tables use (a lower bound) | t / f |
| copies | integer | Near-identical rulings merged into this row | ≥ 1 |
| matched_patterns | text | `yes`-verdict patterns in this cluster, separated by `;` | Pattern list |
| courtlistener_url | text | The decision on CourtListener | |
| annlex_url | text | The decision on Annlex | |

## data/hit_scores.csv

Every search hit, one row per (opinion, pattern), with Jev's raw answers and the verdict computed from them: 22,477 rows. The key is (`opinion_id`, `pattern`). The verdict thresholds are in the `misquote_verdicts` view in `scripts/02_jev_misquote_triage.py`.

| Column | Type | Meaning | Values |
|---|---|---|---|
| opinion_id | integer | CourtListener opinion ID | |
| cluster_id | integer | CourtListener cluster ID | |
| court_id | text | CourtListener court ID | |
| date_filed | date | Decision date | 1796-05-05 to 2026-09-23 |
| match_pos | integer | Character position of the first match in the tag-stripped opinion text | |
| family | text | Pattern family | `misquote`, `fabrication`, `ai_vocab` |
| pattern | text | Pattern label | Pattern list |
| about_legal_authority | real | Jev probability that the inaccuracy concerns legal authority | 0–1 |
| about_witness_or_press | real | Jev probability that the misquotation concerns a witness, testimony or the press | 0–1 |
| attributed_to_counsel_or_party | real | Jev probability that the court attributes it to a lawyer or party | 0–1 |
| attributed_to_judge | real | Jev probability that the court attributes it to a judge or lower court | 0–1 |
| court_agrees_it_happened | real | Jev probability that the court itself concludes it happened | 0–1 |
| sanction_or_reprimand | real | Jev probability of a sanction, reprimand or referral | 0–1 |
| ai_generated | real | Jev probability that the passage says generative AI produced it | 0–1 |
| misquoter_pro_se | real | Jev probability that the misquoter was self-represented | 0–1 |
| misquoter_role | text | Jev's choice for who made it | Role list, without `pro_se` |
| misquoter_role_confidence | real | Jev's confidence in `misquoter_role` | 0–1 |
| how | text | Jev's choice for how authority was misrepresented | `omitted_language`, `wrong_holding`, `out_of_context`, `nonexistent`, `other` |
| how_confidence | real | Jev's confidence in `how` | 0–1 |
| verdict | text | `yes` if about_legal_authority ≥ 0.7, about_witness_or_press < 0.5 and court_agrees_it_happened ≥ 0.5; `no` if about_legal_authority ≤ 0.3 or about_witness_or_press ≥ 0.7; otherwise `unsure` | `yes`, `no`, `unsure` |
| who | text | `counsel_or_party` if attributed_to_counsel_or_party ≥ 0.6, else `judge` if attributed_to_judge ≥ 0.6, else `unclear` | `counsel_or_party`, `judge`, `unclear` |
| role | text | `pro_se` if misquoter_pro_se ≥ 0.7; `other_or_unclear` if misquoter_role_confidence < 0.4; otherwise misquoter_role | Role list |

## data/results/

Each file is one results table from `sql/04_misquote_trends_final.sql`, with the same columns. Rates are per 10,000 decisions. Percentages are shares of the findings in the row. Every table except C uses the 1950-on window.

| File | Table | Columns |
|---|---|---|
| `0_deduplication.csv` | 0. Decisions with a `yes` finding vs. unique rulings, by era | era, decisions (before deduplication), unique_rulings, pct_removed |
| `A_headline.csv` | A. Headline rates by era | era, decisions (denominator), findings (era-neutral), per_10k, findings_incl_ai_wording, per_10k_incl_ai_wording, pct_sanctioned, pct_fabrication_wording, pct_court_says_ai, pct_pro_se_lower_bound |
| `B_fabrication_vs_other.csv` | B. Fabrication vs. other misrepresentation | era, fabrication_per_10k, other_per_10k (era-neutral, no fabrication wording), sanctioned_per_10k |
| `C_by_year.csv` | C. Year-by-year series, 2000 on (the last year is partial) | yr, decisions, findings (era-neutral), per_10k, fabrication_per_10k, other_per_10k, sanctioned (count), court_says_ai (count) |
| `D_court_type_by_era.csv` | D. Court type × era | court_type, era, findings (era-neutral), decisions, per_10k, pct_sanctioned, pct_pro_se. The percentages are over all the row's findings, including AI-wording-only ones. |
| `E_role.csv` | E. Who made the misrepresentation, by era | era, role (Jev role; `pro_se` overrides), findings, pct_of_era |
| `F_concentration.csv` | F. Is one filer driving a row? (rows with 5+ findings, top 25 by share) | court_type, era, findings, distinct_first_parties, top_first_party (empty when withheld or when the cases have no first party; government parties are never withheld), top_n, top_share_pct |
| `G_sensitivity.csv` | G. Sensitivity: counting Jev `unsure` as findings too | era, yes_only_per_10k, yes_plus_unsure_per_10k |

## validation/hand_labels.csv

The 50 hand-labeled hits. See `validation/README.md`.

| Column | Type | Meaning | Values |
|---|---|---|---|
| opinion_id | integer | CourtListener opinion ID | |
| cluster_id | integer | CourtListener cluster ID | |
| match_pos | integer | Character position of the match | |
| family | text | Pattern family | `misquote`, `fabrication`, `ai_vocab` |
| pattern | text | Pattern label | Pattern list |
| stratum | text | Jev pile the hit was drawn from | `yes`, `unsure`, `no` |
| jev_verdict | text | Jev's verdict | `yes`, `unsure`, `no` |
| jev_role | text | Jev's role | Role list |
| truth_original | boolean | The hand label as first given | t / f |
| truth_adjudicated | boolean | The hand label after adjudication; the one used for agreement | t / f |
| true_role | text | Hand-assigned role; empty when none was assigned (16 hits) | Role list |
| reviewed | boolean | The hit was reviewed by hand | t |

## validation/sonnet_checks.csv

The second rater's verdicts: 350 rows, one per checked hit. Rows where the request errored are excluded; there were none.

| Column | Type | Meaning | Values |
|---|---|---|---|
| opinion_id | integer | CourtListener opinion ID | |
| cluster_id | integer | CourtListener cluster ID | |
| match_pos | integer | Character position of the match | |
| pattern | text | Pattern label | Pattern list |
| sample_stratum | text | Jev pile the hit was drawn from in the 300-hit sample; empty for the 50 hand-labeled hits | `yes`, `unsure`, `no`, empty |
| jev_verdict | text | Jev's verdict | `yes`, `unsure`, `no` |
| jev_role | text | Jev's role | Role list |
| hand_truth | boolean | Adjudicated hand label; empty when not hand-labeled | t / f / empty |
| sonnet_verdict | text | Sonnet's label | `true`, `false`, `unsure` |
| authority_type | text | What was misrepresented, per Sonnet | `binding_law`, `agency_guidance`, `secondary_source`, `private_document`, `record_or_testimony`, `none` |
| sonnet_who | text | Who made it, per Sonnet | Role list plus `not_applicable` |
| fabricated_authority | boolean | Sonnet says the cited authority or quotation doesn't exist at all | t / f |
| settings_version | text | Checker settings that produced the row; see `validation/README.md` | `v1`, `v2` |
