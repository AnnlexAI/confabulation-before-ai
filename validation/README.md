# Validation

Two checks on the Jev classifier (step 2): blind hand labels on a stratified sample, and a second model, Claude Sonnet 5.5 (`claude-sonnet-5-5`), labeling a larger sample under the same rule. Column definitions are in `docs/data-dictionary.md`.

## The labeling rule

A hit counts as a finding (TRUE) only if all three hold:

1. the court itself says it (not merely a party's accusation the court repeats);
2. it concerns legal authority: cases, statutes, constitutions, court rules, regulations, ordinances, executive orders, official agency guidance or secondary sources. It does not count when it concerns the record, testimony, evidence or a private document such as a contract;
3. the court agrees it happened.

"Misstated the holding" counts. "The case doesn't support the argument" does not. The full rubric Sonnet received is `RUBRIC` in `scripts/03_sonnet_checker.py`.

## Samples

**Hand-labeled sample (50 hits).** Stratified by Jev's verdict at the time of the draw: 20 from the `yes` pile, 15 from `unsure` and 15 from `no`. The labeler did not see Jev's scores. [Doug: how the 50 were drawn within each pile.]

**Second-rater sample (300 hits).** 100 hits from each Jev pile (`yes`, `unsure`, `no`), excluding the 50 hand-labeled hits. `03_sonnet_checker.py --set new` draws it reproducibly, ordering each pile by `md5(hit_id || 'checker-2026-12')`. Sonnet also labeled the 50 hand-labeled hits, so it checked 350 hits in all. Sonnet saw only the passage and case metadata: never Jev's scores and never the hand labels.

## Adjudication

Where Sonnet and the hand label disagreed, the passage was reread and the hand label corrected if it was wrong. [Doug: confirm this describes the adjudication.] The original hand label is kept in `truth_original` and the corrected one in `truth_adjudicated`. Adjudication changed 8 of the 50 labels, all from TRUE to FALSE: 34 hand labels were originally TRUE and 26 are TRUE after adjudication.

## Files

| File | Rows | What it is |
|---|---:|---|
| `hand_labels.csv` | 50 | The hand-labeled hits: stratum, Jev's verdict and role, the original and adjudicated labels, and the hand-assigned role |
| `sonnet_checks.csv` | 350 | Sonnet's verdict, authority type, role and fabricated-authority flag for every checked hit, with the Jev verdict and the hand label alongside |
| `recall.md` | | How the recall estimate is computed from `sonnet_checks.csv` and the pile sizes |

Review notes written during hand labeling are not published, and neither are Sonnet's one-sentence reasons: both are free text that can name real people. `sql/00_setup.sql` loads `hand_labels.csv` back into a study schema.

## Sonnet settings versions

The checker's request settings changed during the study, so `sonnet_checks.csv` has a `settings_version` column. Each row's version is inferred from its batch: every request in a batch is built by the same code, and a response can't exceed the batch's `max_tokens`.

- **v1** (319 rows: 48 hand-labeled, 271 from the new sample): `tool_choice` forced to `record_label`, `max_tokens` 400, no strict tool schema, no extended thinking. The largest response in these batches was 400 tokens.
- **v2** (31 rows: 2 hand-labeled, 29 from the new sample): strict tool schema, thinking `between_tools`, `tool_choice` auto, `max_tokens` 1500. These are the settings in `scripts/03_sonnet_checker.py`. 19 of these responses exceed 400 tokens, which v1 could not produce.

## Summary statistics

As they appear in the repository README:

| Measure | Result |
|---|---|
| Precision of "yes" verdicts | 96 to 98 of 100 |
| Recall among the 22,477 search hits | about 85% (84–87%) |
| Second rater vs. adjudicated hand labels | 49 of 50 agree, Cohen's κ = 0.96 |
| Range of the headline ratio across sensitivity checks | 3.2× to 3.4× |

## Precision

On the 100 hits from Jev's `yes` pile, Sonnet's verdicts are 96 TRUE, 2 FALSE and 2 UNSURE. The 4 hits Sonnet did not confirm were reviewed by hand, and the study reported precision of 98 of 100. The review sheet for those hits survives, but its final-call column was never filled in, and the calls were not stored in the database either. So the repository reports a range:

- **96 of 100** (95% Wilson interval 90.2–98.4%), counting only the hits Sonnet confirmed;
- **98 of 100** (93.0–99.4%), as reported after the hand review.

## Recall

About 86% (84–87%, depending on how Sonnet's UNSURE verdicts are counted), from the 300-hit second-rater sample weighted by pile size. The study reported "about 85%", which falls inside that range. The calculation and its uncertainty are in `recall.md`.

## Other figures

Sonnet agrees with the adjudicated hand label on 49 of 50 hits (κ = 0.960; Sonnet was unsure on none). The sensitivity range comes from `data/results/G_sensitivity.csv`.
