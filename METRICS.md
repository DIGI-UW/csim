# Metric definitions

The written source is the [11 March 2026 meeting with Zahra, Maria and Yao](https://uwdigi.atlassian.net/wiki/spaces/CSiM/pages/1145896961). It is a meeting note. No client sign-off on these formulas has been found.

`tx___1 = 1` means "none" was ticked, so `tx___1 = 0` counts as treated. `sign_symp = 0` means no symptoms.

| Metric | Numerator | Denominator | Source |
|---|---|---|---|
| Inappropriate UTI diagnosis | positive culture, no symptoms, treated | positive culture, treated | 11 March |
| Inappropriate UTI + ASPN diagnosis | the above, plus negative culture, positive urinalysis, no symptoms, treated | positive culture and treated, plus negative culture, positive urinalysis, no symptoms, treated | 11 March |
| ASB prevalence | positive culture, no symptoms | positive culture | 11 March and the dashboard text |
| ASB treatment rate | positive culture, no symptoms, treated | positive culture, no symptoms | 11 March and the dashboard text |
| Positive urinalysis | `urinalysis = 1` | all submissions | 11 March |
| Duration bands | treated patients with 3 days or fewer, over 3 to 5, over 5 to 7, over 7 | none, these are counts | [Requirements](https://uwdigi.atlassian.net/wiki/spaces/CSiM/pages/929890354) |
| Volume | submissions | none | Dashboard text |

State and cohort rates are averages of hospital rates, weighted by each hospital's submissions, positive and negative. Hospitals with no eligible patients are left out of both the sum and the weights. This differs slightly from pooling all patients.

Only completed forms count in the Current table (`qi_asb_complete = 2`). Hospitals missing from `CSiM Hospitals and States` are excluded from every chart.

## Not settled in writing

The tests record today's reading of these. Ask the client before relying on them.

| Question | Reading used here |
|---|---|
| Mean or median duration | Mean. The dashboard says "Average"; the older aggregate table holds medians. |
| Patients counted in duration | Everyone treated, per 11 March. An earlier heading said ASB and UTI only. |
| UTI + ASPN denominator | 11 March wording. Later dashboard text implied a wider group. |
| Top antibiotics | The three most prescribed in each month, quarter or year shown. The client's older table also kept three per hospital and month. |
| "Other" box on old forms | Old forms list the drug without ticking `tx___7`, so the drug tick alone counts. Confirm against the REDCap codebook. |
| Quarters and years | Recomputed from the patients in the period. |
| Latest month | Each hospital's newest month with any submission, even if no patient is eligible. |
| Neither "none" nor a drug ticked | Counts as treated. |

## Tests

`data/metric-cases.json` holds made-up records and answers worked out by hand. `scripts/test_metric_values.py` runs the saved SQL in each client package through every chart's own measure, grouping and filters, and compares the results.

```sh
bash scripts/run_metric_tests.sh
```

Work out an expected value from the definitions above, not from dashboard output. Known errors are listed under `knownFailures`; fixing one requires removing its entry.

The corrections to the reviewed dashboard are applied by `scripts/metric_corrections.rb` whenever a package is built. Rebuild all three with:

```sh
ruby scripts/prepare_client_update.rb
CSIM_CLIENT_BASELINE=test-september-2026 CSIM_UPDATE_PROFILE=client-update-test ruby scripts/prepare_client_update.rb
CSIM_CLIENT_BASELINE=beth-september-17-2026 CSIM_UPDATE_PROFILE=client-update-review ruby scripts/prepare_client_update.rb
```

`client-update` is for client production, `client-update-test` for the test instance and `client-update-review` for our review site. Older folders under `dashboard/` keep the uncorrected measures.
