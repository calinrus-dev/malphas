# Record successful checks for the exact revision under review

## Observed behavior

In the sampled history, 118 of 128 merges had a successful pull request run visible before merge. Eight results updated later and two showed no prior success. Update time alone cannot reconstruct every earlier state.

## Acceptance criteria

1. Compare the pull request head to the tested head. Exercise a stale successful head, a failed job, a cancelled job and a fully successful run. Only the matching complete run qualifies.
2. Verify the checklist against the current workflow after renaming a job. Record the run URL and conclusion for each required check without treating a pending run as success.

## Source references

- [`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)
- [`.github/PULL_REQUEST_TEMPLATE.md`](../../.github/PULL_REQUEST_TEMPLATE.md)
- [`CONTRIBUTING.md`](../../CONTRIBUTING.md)
- [Verification guide](../../docs/CI.md)
