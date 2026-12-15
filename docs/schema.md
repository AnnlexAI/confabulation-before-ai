# CourtListener tables and columns used

The study runs on stock CourtListener tables, loaded from CourtListener's bulk data into PostgreSQL. This page lists every CourtListener table and column the four scripts read, checked against CourtListener's Django models.

- **CourtListener model source:** `cl/search/models.py` in [freelawproject/courtlistener](https://github.com/freelawproject/courtlistener), commit [`16c937bda21211b5ce26e6aac1233961beb3347e`](https://github.com/freelawproject/courtlistener/blob/16c937bda21211b5ce26e6aac1233961beb3347e/cl/search/models.py) (2026-12-14).
- **Table names:** the models live in the `search` app (`cl.search`) and set no `db_table`, so Django names the tables `search_<model>`: `search_opinion`, `search_opinioncluster`, `search_docket`, `search_court`. Primary keys are `AutoField` (integer; `DEFAULT_AUTO_FIELD` in `cl/settings/django.py`), except `Court.id`, which is a `CharField`.
- **Bulk data:** loaded in fall 2026; the latest opinion in the study is dated September 23, 2026. The release date was not recorded, and the dev database has had later CourtListener updates loaded since, so the current counts there are not the study's.
- **Study tables** (everything else the scripts read or write) live in the study schema (`STUDY_SCHEMA`, default `research`) and are created by the scripts. `sql/00_setup.sql` creates the ones the four steps read but don't create; see "Setup tables" below.

## Columns

| Table | Column | Used by | In CourtListener model | CourtListener field type | Notes |
|---|---|---|---|---|---|
| search_opinion | id | 01 | Y | AutoField (integer) | Exported as `opinion_id` |
| search_opinion | cluster_id | 01 | Y | ForeignKey → OpinionCluster (`cluster`) | |
| search_opinion | plain_text | 01 | Y | TextField | Searched; never exported |
| search_opinion | html_with_citations | 01 | Y | TextField | Searched when `plain_text` is empty; never exported |
| search_opinioncluster | id | 01, 04 | Y | AutoField (integer) | Exported as `cluster_id` |
| search_opinioncluster | docket_id | 01, 04 | Y | ForeignKey → Docket (`docket`) | |
| search_opinioncluster | case_name | 01 | Y | TextField | |
| search_opinioncluster | case_name_full | — | Y | TextField | In the expected list, but no script reads it |
| search_opinioncluster | case_name_short | — | Y | TextField | In the expected list, but no script reads it |
| search_opinioncluster | date_filed | 01, 04 | Y | DateField | Also the denominator date (see below) |
| search_docket | id | 01, 04 | Y | AutoField (integer) | |
| search_docket | court_id | 01, 04 | Y | ForeignKey → Court (`court`) | |
| search_court | id | 04 | Y | CharField(max_length=15), primary key | |
| search_court | jurisdiction | 04 | Y | CharField(max_length=3), choices=`Court.JURISDICTIONS` | |

`02_jev_misquote_triage.py` and `03_sonnet_checker.py` read only study tables.

## Jurisdiction codes

`04_misquote_trends_final.sql` maps `search_court.jurisdiction` to a court type. Every code it maps is in `Court.JURISDICTIONS`:

| Code | CourtListener label | Study court type |
|---|---|---|
| F | Federal Appellate | federal appellate |
| FD | Federal District | federal district |
| FB | Federal Bankruptcy | federal bankruptcy |
| FBP | Federal Bankruptcy Panel | federal bankruptcy |
| FS | Federal Special | federal special |
| S | State Supreme | state supreme |
| SA | State Appellate | state appellate |
| ST | State Trial | state trial |
| SS | State Special | state specialty |
| SAG | State Attorney General | attorney general opinions |

Codes in `Court.JURISDICTIONS` that the mapping does not name, and which therefore fall into `other`: `TRS`, `TRA`, `TRT`, `TRX` (tribal), `TS`, `TA`, `TT`, `TSP` (territory), `MA`, `MT` (military), `C` (committee), `I` (international), `T` (testing). Some territory courts are moved out of `other` by the overrides below.

In the loaded data, two courts carry a jurisdiction value outside the list: `ohctapp1` has an empty value (as it does in CourtListener's API) and `njcirctsussex` has `St`. Both fall into `other`. Neither has a finding.

## Court ID overrides

These court IDs exist both in the loaded `search_court` table and in CourtListener's court list (checked through the CourtListener API, 2026-12-14), with the same jurisdiction code in both:

| Court ID | Court | Jurisdiction | Study court type |
|---|---|---|---|
| prsupreme | Supreme Court of Puerto Rico | TS | state supreme |
| guam | Supreme Court of Guam | TS | state supreme |
| nmariana | Supreme Court of the Commonwealth of the Northern Mariana Islands | TS | state supreme |
| superctguam | Superior Court of Guam | TA | state trial |
| indtc | Indiana Tax Court | SS | state specialty |
| ortc | Oregon Tax Court | SS | state specialty |
| nyclaimsct | New York Court of Claims | SS | state specialty |
| ncbizct | North Carolina Business Court | SS | state specialty |

The four `SS` overrides leave the type unchanged, since `SS` already maps to state specialty.

## Corpus counts

| Measure | Count | Source |
|---|---:|---|
| Decisions (clusters) with a filing date | 9,995,946 | `research.decisions_per_year`, all years |
| Decisions in the rate window (1950 on), Tables A–C and G | 7,899,094 | `research.decisions_per_year`, `yr >= 1950` |
| — pre-AI (through 2022) | 7,065,144 | |
| — early AI (2023) | 202,914 | |
| — AI mainstream (2024 on) | 631,036 | |
| Decisions in the rate window, by court type (Table D) | 7,927,094 | `research.decisions_by_ctype_era` |
| — pre-AI | 7,092,768 | |
| — early AI | 202,977 | |
| — AI mainstream | 631,349 | |
| Opinions searched | about 10.5 million | not recorded at the time; the study's figure |
| Opinions with at least one search match | 21,266 | `research.misquote_candidates` |
| Search hits (opinion × pattern) | 22,477 | `research.misquote_hits` |

Both denominator tables are cached: each script creates its table only if it is missing, so the counts reflect the corpus when the table was first built. The two were built at different times, which is why the totals for the same window differ by 28,000.

Table D's denominators by court type and era:

| Court type | Pre-AI | Early AI | AI mainstream |
|---|---:|---:|---:|
| attorney general opinions | 45,921 | 117 | 129 |
| federal appellate | 1,669,356 | 17,333 | 48,039 |
| federal bankruptcy | 75,372 | 1,688 | 4,338 |
| federal district | 777,729 | 107,452 | 316,519 |
| federal special | 143,179 | 2,712 | 14,866 |
| other | 32,398 | 1,151 | 9,224 |
| state appellate | 2,855,316 | 58,701 | 199,477 |
| state specialty | 47,285 | 387 | 1,520 |
| state supreme | 1,339,495 | 12,870 | 29,065 |
| state trial | 106,717 | 566 | 8,172 |

## Setup tables

`sql/00_setup.sql` creates the study inputs that the four steps read but don't create. Run it after step 1, because step 1 drops and recreates `misquote_hits`:

- **`decisions_per_year`** (`yr`, `decisions`): decisions (clusters) with a filing date, by year, from `search_opinioncluster`. Tables A, B, C and G of `04_misquote_trends_final.sql` read it. It is created only if missing.
- **`label_sample`** (`hit_id`, `verdict` = sampling stratum, `role` = Jev's role at the draw): the 50 hand-labeled hits. `03_sonnet_checker.py --set labeled` and `--set new` read it.
- **Hand-label columns on `misquote_hits`:** `truth` (adjudicated), `truth_original`, `true_role` and `reviewed`, loaded from `validation/hand_labels.csv`. Hits are matched on (`opinion_id`, `pattern`).

Run against the study's own tables, the loader gives back all 50 labels and the `label_sample` rows exactly.
