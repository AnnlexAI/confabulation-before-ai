# Recall of Jev's "yes" verdict

**Estimate: about 86% (84–87%, depending on how Sonnet's "unsure" verdicts are counted).**

Recall here is measured among the 22,477 search hits: of the hits that are true findings, the share Jev put in its `yes` pile. It does not measure what the regex search missed: passages no pattern matched never became hits.

## Inputs

- **Pile sizes** come from `data/hit_scores.csv` (column `verdict`): `yes` 7,578, `unsure` 3,170, `no` 11,729. Total 22,477.
- **True rate in each pile** comes from the 300-hit second-rater sample in `validation/sonnet_checks.csv`: the rows with a `sample_stratum`. That's 100 hits per pile, drawn at random within each pile. Sonnet is the reference. The 50 hand-labeled hits are left out because their strata were drawn in different proportions (20/15/15).

| Pile | Hits | Sonnet TRUE | FALSE | UNSURE |
|---|---:|---:|---:|---:|
| yes | 7,578 | 96 | 2 | 2 |
| unsure | 3,170 | 33 | 65 | 2 |
| no | 11,729 | 1 | 98 | 1 |

## Calculation

Estimated true findings in a pile = pile size × (Sonnet TRUE ÷ 100). Recall = estimated true findings in the `yes` pile ÷ estimated true findings in all three piles.

| Sonnet UNSURE counted as | yes pile | unsure pile | no pile | Recall |
|---|---:|---:|---:|---:|
| false everywhere | 7,274.9 | 1,046.1 | 117.3 | **86.2%** |
| true in `yes`, false elsewhere | 7,426.4 | 1,046.1 | 117.3 | 86.5% |
| false in `yes`, true elsewhere | 7,274.9 | 1,109.5 | 234.6 | 84.4% |
| true everywhere | 7,426.4 | 1,109.5 | 234.6 | 84.7% |

## Uncertainty

These are point estimates from samples of 100. The largest source of uncertainty is the `no` pile: it is the biggest pile, and its rate rests on 1 TRUE in 100. Suppose every pile sat at the edge of its own 95% Wilson interval in the direction that hurts recall most: `yes` at 90.2%, `unsure` at 42.7%, `no` at 5.4%. Recall would then be 77%. In the other direction it would be 90%. This is a rough bound, not a confidence interval.

Sonnet is itself an imperfect reference. It agreed with the adjudicated hand label on 49 of 50 hits; see `README.md` in this folder.

## Reproduce

```python
import csv, collections
N = collections.Counter(r["verdict"] for r in csv.DictReader(open("data/hit_scores.csv")))
s = [r for r in csv.DictReader(open("validation/sonnet_checks.csv")) if r["sample_stratum"]]
t = {k: N[k] * sum(r["sample_stratum"] == k and r["sonnet_verdict"] == "true" for r in s)
        / sum(r["sample_stratum"] == k for r in s) for k in N}
print(round(100 * t["yes"] / sum(t.values()), 1))   # 86.2
```
