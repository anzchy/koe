# CI speedup: RED contract and GREEN implementation plan

Historical R1 RED plan. Original starting commit `7dddb9eefb81663e83e203133843a7877cbbfc6a`,
branch `task/ci-speedup-owner-gates`, PR base `spec/35-local-library`.
The original RED phase changed only tests/documentation. Later implementation,
root verification and PR #49 review/fix rounds are recorded below. The latest
section describes the current prepared C2 merge; its index/commit remain root-owned.

## Evidence and limits

The supplied Koe timing snapshot inspected source `a6e14bb5000b5e5f5519859ea484c2f684ea7990`.
It covers 60 recent runs over approximately 22 hours,
52 successful workflows (mean 5.54 minutes), and 12 complete SHA groups (mean 7.99,
median 8.75, P90 9.63 minutes). Fourteen paired P1 push/PR heads consumed 112.9
macOS runner minutes on the push side. Apple-probe execution averaged 6.54 minutes.
Structured stage means: Python 77.97s, Kit 68.27s, App 62.39s, CLI tests 53.29s,
Probe 50.84s, iOS 39.23s. These are the integrator's measurements, parsed during
RED, across changing implementations. They are not a fixed-code causal experiment
or timings measured by this implementor.

The supplied Mado retrospective was read in full, including sections 4–7. Apply its
measurement, inventory, bounded-concurrency, policy-union and evidence-freshness
lessons. Its Node numbers do not establish Koe gains. Prechecks must use the same
scope as the full run. Artifact fanout and caching are separate later experiments.

## Coverage and ownership graph

```text
PR merged checkout / master push / spec/** integration push / manual
  -> always classifier (base + checked head policies, validated diff)
     -> Python contracts + broad tests discovery (Linux)
     -> P1 macOS: real helper -> CLI replay + no-Python-PATH replay
                  -> full Kit + Store and CLI tests, fresh domain reports
                  -> reporting integration fixtures, serial or measured two-process pilot
     -> P1 iOS: strict iOS 26 shared package + Store product compile
     -> delegator CI-only: Probe tests + native App build
                           + Linux-skipped native Python classes, serial
     -> independent command runtime job
     -> independent credential job (broad repository scan always selected)
  -> always final status: every selected lane succeeded for this checked head

C1 cold dependency probe -> unchanged independent host/iOS experiment
local check.py apple/auto -> unchanged full local receipt contract
```

Current duplication is executable routing, not a claim that the results are
interchangeable: `apple_ci.sh macos/ios` plus delegator `check.py --profile apple`
both arrange Kit/CLI/replay/iOS. The latter also reruns broad Python discovery.
Probe and native App are unique. Command/credential jobs remain independent;
their prerequisites may compile overlapping sources and are not removed as
duplicate acceptance domains. Store's true CLI helper prerequisite stays genuine.

Linux discovery preserves every existing test and its original platform skips.
Its skipped native coverage must have a macOS owner: `NativeLauncherTests` and
`BuilderIntegrationTests`, plus the three reporting integration test methods
(four Swift fixture executions). The builder tests share HEAD/business-file state
and stay serial. Mutable Swift fake tools remain per fixture. No launcher binary
reuse: the 17 historical constant sets are not byte-identical.

## RED paired controls

`tests/test_ci_speedup_contract.py` reads actual JSON workflows, local plan and
existing fixture inventory. All execution here is pure Python or mocks.

| Contract | Positive / preserved control | Negative / changed behavior |
| --- | --- | --- |
| A triggers | PR, master, nested spec integration, manual; default merged checkout and read-only token | ordinary feature push must not launch another P1 |
| B owners | Probe/App retained; native-only Python classes retained; local full plan retained; independent safety and broad Linux discovery | shared domains count one CI owner; remove delegator's duplicate full Python discovery |
| C scope | audited docs can omit native, credentials remain; base/head rules union in either direction | code/manifests/locks/scripts/workflow/contracts/fixtures/relevant tests, policy edits, unknown or malformed inputs run full |
| C comparison | injected Git returns valid merge-base, two policy blobs and NUL-separated changed paths | Git nonzero/exception/malformed merge-base cannot yield narrowed success; rename old/new paths included |
| C final | selected success plus unselected skip accepted | selected skip/cancel/fail/pending/neutral, missing/stale head, failed classifier, empty/unknown scope rejected |
| E pilot | exact three original method IDs and four fixture calls; two process slots; count and exits retained | zero/skipped/missing/duplicate/foreign results and failed processes rejected; no serial duplicate |

Missing new seams are deliberate assertion failures, not successful execution of
their paired branches. RED's machine receipt separates assertion failures from
errors, skips, successful methods and successful subtests. No test is waived or
marked expectedFailure. Native redaction/report proofs remain existing tests;
their pure parsers are exercised separately, real fixtures are requested below.
An additional preservation control directly executes the original three fixture
methods with only tool discovery/process execution mocked. All four scenarios
retain their actual assertions and fresh caches; this is explicitly not a native run.

Final RED execution: 28 test methods, 9 passed, 19 failed methods (31 assertion
failure events including subtests), 0 errors, 0 skips. Separate preservation run:
21 methods passed, 0 failures/errors/skips. The private execution history includes
earlier candidates and repetitions. Native execution and performance remain unrun.

## Proposed GREEN write set

| File | Intended change and boundary |
| --- | --- |
| `.github/workflows/koe-p1.yml` | Restrict push to master/spec/**; keep PR/manual, trusted read-only checkout, existing required names; add classifier and always final job; gate lanes using outputs; keep one fixture route, adopt two workers only after measurement |
| `.github/workflows/koe-delegator.yml` | Keep skills checks and unique Apple checks; replace full local Apple profile with CI-only wrapper; use same scope implementation; retain private redacted diagnostics |
| `tools/ci/ci_scope.py` (new) | Pure policy classifier, injected-Git comparison, final reducer and CLI; never execute policy code |
| `tools/ci/ci_scope_rules.json` (new) | Versioned allowlist of dependency closures; initially narrow only explicitly audited Markdown docs; unproven pure-tool changes stay full |
| `tools/ci/ci_plan.py` (new) | CI-only plan and strict execution wrapper; reuse execution utilities, retain Probe/App and explicitly selected native Python classes, omit shared domain reruns |
| `tools/ci/fixture_processes.py` (new) | Plan/run original method IDs as independent unittest subprocesses, bounded at two; inventory/result/exit validation and serial fallback |
| `tools/ci/ci_timing.py` (new) | Monotonic structured timing for actual resolve/build/test commands, exit preservation and sanitized metadata |
| `tools/ci/apple_ci.sh` (limited edit) | Add stage timing around real resolve/build/test/replay; preserve strict platform, package pins, fresh reports and no-Python-PATH replay |
| `tools/ci/apple_check_diagnostics.py` (limited edit) | Recognize CI-native Python row name and map to existing bounded Python diagnostic/bundle channel; preserve legacy local row support and artifact allowlist |
| `tools/ci/README.md` | Document owners, final required check, scope behavior and root-only native measurement procedure |
| `tests/test_ci_workflow.py`, `tests/test_apple_check_diagnostics.py` | Compatible assertion updates listed below; preserve guard strength |
| `.agents/skills/koe-delegator/scripts/test_check.py` | One workflow-route assertion update, coordinated with root because it is shared |
| `tests/test_ci_speedup_contract.py` | Keep RED controls; add meaningful implementation/error/mutation cases where necessary, never remove failures to obtain green |
| `docs/validation/ci-speedup-plan.md` | Append verified results and decisions |

No change is proposed to local `check.py`, production manifests/locks, security
semantics, platform requirements, test timeouts/skips, C1 probe or other worktrees.
If the existing execution utility cannot support isolated CI timing/native Python
receipts without change, send root a concrete shared-file proposal first.

### New behavior interfaces fixed by RED

- `ci_scope.classify(paths, *, base_policy, head_policy, comparison_ok)` returns
  `lanes`; always add credentials. Validate schema, lane names and canonical paths;
  union both policy evaluations. Sensitive/policy input changes override narrowing.
- `ci_scope.classify_git(repo, *, base, head, run)` validates merge-base, reads both
  policy blobs with Git, and consumes `git diff --name-only -z --no-renames` so
  additions and deletions both participate. Return `head`, `lanes`,
  `comparison_ok`. Comparison errors select full and mark failure. CLI fetch/checkout
  must make base/head available; use full history or explicit validated fetch.
- `ci_scope.final_status(plan, results, *, head)` accepts only success for every
  selected lane with matching checked head. Unselected skip is allowed. Final job
  uses `always()` and needs every other job; classifier has no job-level condition.
  Existing required job names remain unique; add final check to root's gate config
  before considering conditional skips mergeable. No old head receipts are reused.
- `ci_plan.plan_checks(repo, tools=...)` returns existing-style `checks` without
  executing native tools during planning. CLI must run strict-26 checks and fresh
  receipts, not just emit a plan. Native Python argv explicitly names both classes.
- `fixture_processes.plan_cases(repo, workers=2)` returns exact method `cases`,
  `workers=2`, `isolation=process`, `nested_workers=1`.
  `run_cases(ids, workers=2, popen=...)` fills at most two subprocess slots, retains
  each original ID and exit, and returns `passed` plus `results`. `summarize(ids, rows)`
  validates exact inventory, positive tests, zero skips and zero process exits.
  Workers use Python `-B -m unittest`, fresh fixture directories and no pool inside
  the fixture methods. Any outer owner execution is serial around this pilot so
  nested layers cannot multiply native concurrency. Root schedules its experiment.

### Exact existing assertions needing compatible updates

1. `WorkflowTests.test_jobs_are_independent_and_no_missing_package_skip_or_secrets`
   in `tests/test_ci_workflow.py`: the five-job exact set (line 18) must include
   classifier/final; blanket no-job-`if` (line 21) becomes explicit classifier/final
   and lane-gating controls, with paired selected/unselected outcomes. The exact
   serial report-discovery command (line 29) changes only if the pilot is adopted;
   replace it with pilot plus inventory guards, otherwise retain it exactly.
   Preserve no continue-on-error, secrets, missing-package skips, Python version,
   independent safety execution and iOS command assertions. Step `if` restrictions
   remain unless adding timing finalization, then allow only explicit `always()`.
2. `Checks.test_ci_routes_real_apple_sources_to_probe_and_app_checks` in shared
   `test_check.py`: lines 341–343 bind inspect's apple output and full local profile.
   Replace with actual shared classifier wiring and CI-only strict execution;
   preserve Probe/App presence and skills route (line 344).
3. `AppleCheckDiagnosticsTests.test_workflow_appends_failure_only_diagnostics_without_weakening_checks`
   in `tests/test_apple_check_diagnostics.py`: exact old invocation and positional
   indices at lines 253–268 must locate steps by identity and check the CI wrapper.
   Preserve strict execution, failure-only diagnostics, exact private hosted guard,
   upload success predicate, three-day retention and exact four-file allowlist.
   Add legacy/new Python row paired controls; do not broaden artifact globs.

No fixture test methods, assertions on actual reports, package pin controls or
local checker behavioral assertions need removal. No other existing assertion
change is currently justified; surface unexpected compatibility failures to root.

## Ordered GREEN steps and acceptance

1. **A (about 0.5 day):** trigger-only change; run event matrix and inspect actual
   PR merged checkout/master/spec/manual runs. Keep separate timing evidence.
2. **B (about 1 day):** CI wrapper/owner map, native-only Python selection and
   diagnostic compatibility. Prove current-vs-new test ID inventory union, true
   helper preparation, domain reports and failure propagation with mocks, then
   root runs real native acceptance. Coordinate shared test edit before writing.
3. **C (about 1 day):** shared classifier and always final status. Use both policies,
   fail closed on fetch/comparison/policy errors, test renames/deletions and malformed
   Git outputs. No new precheck lane. Audited pure tools can narrow only after
   proving their dependency closure. Verify workflow wiring and selected skipped
   jobs cannot pass final; document required-check transition for root.
4. **D (about 0.5 day):** instrument actual stages and preserve command exit codes;
   publish queue separately from execution and total runner minutes. Record exact
   candidate head, run/attempt, toolchain, OS/SDK, cold/warm and load. No sensitive
   arguments, raw compiler output or private paths in public timing records.
5. **E (about 0.5 day plus scheduled measurements):** pilot two process workers
   against the unchanged three-method/four-build fixture inventory. Mock scheduler
   proves bounds and exit preservation; root measures serial vs two-worker on
   otherwise identical pinned candidates. Root must explicitly schedule the bounded
   experiment; no implementor native work. Reject/defer E if gain is not supported.
   RED allows the existing serial workflow route so it cannot force adoption of
   an unproven optimization; helper pilot controls still require the bounded
   experiment to preserve behavior. Do not run both serial and pilot in CI.
6. **Acceptance (root):** native full Python regression, strict macOS 26/iOS 26,
   Kit/Store/CLI/replay including no-Python-PATH, Probe/App, independent safety,
   redaction, missing/stale/zero/skipped/failing reports, exact fresh domain proofs.
   C1 stays cold. No cached acceptance receipts. Native fixture mocks do not qualify.
7. **Measurement (root):** one pair at a time; at least three comparable serial vs
   two-worker fixture pairs, report median and individual results, cold/warm and
   load; at least ten representative successful PR groups per A/B stage before
   broad CI speed claims. Include failed/cancelled runs and rerun rate separately.
   Capture GitHub created/started/completed times, queue, execution, full check-group
   wall clock and summed macOS runner minutes. Check toolchain equality before
   interpreting gains. Historical baseline remains contextual. A five-minute target
   is experimental, never an acceptance claim without evidence.
8. **Delivery (root):** recheck head/write-set/baseline hashes; commit RED separately,
   implement/commit GREEN, run CI, open PR against `spec/35-local-library`, get
   independent Opus + Agy reviews and resolve findings. Drift requires fresh proof.

RED stop condition: handoff, baseline hashes and structured root build request are
saved; implementor stops writing. The handoff reports actual counts and limitations.

## R2A GREEN implementation

Task: `CI-SPEEDUP-R2A-GREEN`. Source parent: RED commit
`ce942092d89f93030a90f018dd25139cea59cd31`. The RED contract file remains byte-for-byte
frozen at SHA256 `47a06f6cabed8b083b9ee574a415cf545438dae62de1607bd8ff750db28db085`.
The earlier RED report above remains historical evidence; its failures are now
implemented behavior seams, not a current CI/native acceptance result.

- **A:** Both automatic workflow push policies explicitly cover `master` and
  `spec/**`; PR merged checkout/manual entry, read-only permissions and existing
  check names remain.
- **B:** `ci_plan.py` delegates execution to unchanged local utilities, selecting
  Probe, native App and serial native Python classes. Probe additionally requires
  fresh `KoeProbeTests` identities. Shared acceptance domains remain in P1. P1 calls
  already integrated PR46 bootstrap contracts with real build/current cache flags;
  partial or unsafe prerequisites block. C5's not-yet-integrated harness contract
  explicitly blocks rather than reusing a guessed binary. No other branch code was
  copied. Native Python diagnostics keep the existing bounded Python bundle channel.
- **C:** One shared classifier implementation runs in both workflows. Only six
  exact existing ADR paths narrow native scope, based on a source-reference search
  across tools/tests/delegator scripts/apps/workflows. New docs and all unproven
  inputs stay full. Both policy evaluations are unioned; malformed policy/comparison
  errors fail classification. Validated policy edits select full, including the
  bootstrap PR where the policy did not exist on base. Final jobs require actual
  selected job successes and post-execution checked-HEAD attestations.
- **D:** `ci_timing.py` measures real P1 command boundaries and CI-wrapper tool
  calls; only whitelisted metadata reaches stdout. Raw output remains private.
  An offline Actions cost calculator separates queue/execution/group wall/runner
  cost and rejects incomplete timestamps. No pipeline can turn a failed command
  into success through a trailing logger.
- **E:** A bounded process runner and exact inventory/result validation are
  implemented. CI retains the original serial entry. Three methods/four genuine
  Swift scenarios and their assertions are unchanged. Native pairing is root-only,
  with no measured benefit or adoption claimed yet.

New status names that root must explicitly check/configure before merge:

```text
P1 final status
Delegator final status
```

No branch-protection or required-check configuration was changed. The legacy
conditional native job names alone cannot establish scoped acceptance.

### Protected shared test compatibility patch

The filesystem rejected writing the authorized shared `test_check.py` path under
the protected `.agents` directory. The file remains unchanged. No alternate write
route or permission retry was used. The exact proposed patch and base/candidate
hashes are saved privately for root:

```text
.koe-evidence/ci-speedup-r2-green/protected-test-check.patch
.koe-evidence/ci-speedup-r2-green/protected-test-check.json
```

The original routing method still fails because it asserts the old full Apple
profile. The proposed method passes when evaluated in memory without modifying
the protected file. The other 32 shared pure/mock methods pass. This is an explicit
integration blocker, not an applied patch or a waived test. Root applies it
serially before committing GREEN and running the complete CI suite.

### Verification scope and pending native evidence

The implementor runs only explicit pure Python/mock suites with the authorized
Python. Full discovery, real Swift/Xcode/resolve/signing, native fixtures, native
App builds, actual workflow events and target-platform performance pairs remain
root's work. Final method counts and SHA256 manifests are in the private R2 handoff.
An actual pure-Python subprocess timing smoke is an instrumentation check only;
it establishes no native or CI speed improvement.

The earlier failed intermediate runs are retained in the execution history: an
interpreter/environment isolation issue in the helper adapter was fixed, a CLI
timing mock injection was corrected, and a new mock fixture's macOS canonical
temporary path was corrected. No existing test assertion was relaxed to fix them.
Protected-path rejection remains unresolved by this implementor.

Root collects actual native evidence on the final committed candidate, then observes
representative PR groups over time. Ten groups are a later observation target;
this PR does not require artificially triggering twenty production CI runs. No
wall-clock or runner-minute reduction is claimed without those measurements.

Final targeted verification of the executable implementation:

| Scope | Methods | Failures | Errors | Skips |
| --- | ---: | ---: | ---: | ---: |
| Frozen RED contracts | 28 | 0 | 0 | 0 |
| New GREEN controls | 35 | 0 | 0 | 0 |
| Existing selected preservation controls | 84 | 0 | 0 | 0 |
| Unchanged shared checker controls | 32 | 0 | 0 | 0 |
| Protected old routing method, actual unchanged source | 1 | 1 | 0 | 0 |
| Proposed routing patch evaluated in memory only | 1 | 0 | 0 | 0 |

Thus 179 actual-tree methods pass; one actual-tree method remains a root integration
blocker. The in-memory proposal is separate evidence, not an applied-source pass.
This is not full discovery or native/CI acceptance. Shell syntax, diff whitespace,
write-set/frozen-input hashes and unchanged existing test-method inventory are also
checked. Intermediate failed attempts remain recorded privately.

Two real pure-Python subprocess timing smoke samples preserve exits 0 and 7; they
measure only Python process launch/instrumentation. No target-platform improvement
is inferred. Pilot cancellation now kills the worker's isolated process group,
including native grandchildren; this was tested with mocks only. A FAILED unittest
verdict rejects even a spurious zero process exit. Overall pilot wall time is
separate from parent-observed per-case elapsed time. CLI path stdout is kept
separate from stderr warnings. Incidental bytecode from early mock shell tests was
removed, and the shell now suppresses bytecode generation for its Python helpers.

## R4: public execution summary

Task: `CI-SPEEDUP-R4-SUMMARY`. Parent checkpoint:
`ee2651ec7e59828f5eb2cc500ac6a97a49a2d684`.

The earlier protected-test blocker above is historical. Root reports that it applied
the exact compatibility patch, verified both hashes, and validated 250 skills
methods and 317 full Python methods without errors or skips. The native launcher
9 methods, builder 2 methods and reporting fixture 3 methods genuinely ran in that
root validation. Its actual host was macOS 27.0.1 / Xcode 27.3 / iOS SDK 27.3.
This is root-provided checkpoint evidence, not an implementor rerun and not target
26 CI evidence. No PR or target 26 CI/double-review result is claimed here.

The R4 gap was that successful `ci_plan.py` logs lacked the execution counts held
only in the private report. The wrapper now emits one independent line:

```text
koe-ci-execution {"schema":1,"head":"<actual checked SHA>","status":"passed|failed|blocked","checks":[...]}
```

The actual head is taken from the executor's `environment.head`, already checked by
the execution wrapper, never from a proposed plan or expected-domain list. Rows
publish only `name`, `status`, `kind`, `exit_code`, `executed`, `skipped` and actual
Swift `domains` when present. Current allowed names are `probe-tests`,
`native-app-build` and `python-native-regressions`. The only allowed Swift domain is
`KoeProbeTests`. Any future owner name/domain requires an explicit allowlist update.

Counts require actual nonnegative integers, rejecting booleans and coercion.
Successful rows require positive execution, zero skips and exit zero; successful
summaries require all three owners. Passed Swift counts must have the actual
nonempty domain receipt and match its counts. Build/static execution units retain
their kind and are never relabelled or aggregated as Swift test counts. A failed
Swift process without a verified domain receipt leaves domains absent; it cannot
borrow planned requirements. An unstarted blocked row may retain `exit_code: null`
only with zero executed/skipped, rather than inventing process success.

The projection discards command/argv, evidence paths, raw output, arbitrary reasons,
test names, private log hashes and all unknown fields. Invalid head, row/field type,
name/domain, missing data or inconsistent success fails before any success summary
is printed. The fixed safe format-failure reason is
`CI_EXECUTION_SUMMARY_INVALID`. Private result writing remains in its original
position, preserving existing failure diagnostics. Normal failed executions retain
their failed state and actual row exit code; the wrapper retains its aggregate
nonzero CLI exit. Timing lines and their field set are unchanged; counts are never
inserted into timing records. The general local checker is unchanged.

`tests/test_ci_speedup_summary.py` exercises the actual `main()` with a mocked
executor and captures stdout. The test file was fixed before implementation:

| Run | Methods | Assertion failures | Errors | Skips | main() calls |
| --- | ---: | ---: | ---: | ---: | ---: |
| Before fix, actual checkpoint CLI | 12 | 79 events across 12 methods | 0 | 0 | 79 |
| After fix | 12 | 0 | 0 | 0 | 79 |

There are 71 paired subtest controls within those methods; they are not additional
methods. A further 180 existing pure Python/mock methods pass, including all 28
frozen RED methods, the applied shared checker route and timing controls. Final
targeted total: 192 methods, zero failures/errors/skips. The 37 Probe and 11 native
Python counts used by the new mock fixture are illustrative executor inputs, not
new native execution evidence.

Only `ci_plan.py`, the new summary test and this append were changed. Workflow,
policy, timing module, local checker, existing assertions and production locks
remain frozen. Unselected-job reducer suggestions were not included. Red/green
logs, source hashes and root requests are saved privately under
`.koe-evidence/ci-speedup-r4-summary/`.

Implementor native, performance, full discovery and CI execution for R4 are all
`NOT_RUN`. Root next reproduces the new tests against the old checkpoint, verifies
the fixed candidate, and checks real target 26 success logs against actual private
executor counts before PR and independent reviews. No speed benefit is claimed.

## PR49 R3: full push verification and prepared C2 merge

Task: `CI-PR49-R3-GREEN`. Parent HEAD:
`4ee7e6a4b7db8749d0f5e7342b48ef46a7378203`. Root prepared MERGE_HEAD
`a6d844bc91404e8b1c944dbe829277cf3dd7280b`. The 41 automatically merged/staged C2
files are root-owned and frozen. This implementor does not stage, merge or commit.
PR #49 remains Draft according to the brief; no GitHub state was changed here.

For CI49R1-F1, the shared `event_scope` now checks the actual HEAD first, then selects
all lanes for every push and manual event. It never treats `event.before` as an
accepted integration baseline. Only PRs reach the existing merge-base/double-policy
classifier. Unknown events and HEAD/Git/policy failures retain their prior guards.
Feature branch push de-duplication in the workflow is unchanged. No status query,
receipt reuse, cache or network mechanism was added. The frozen ten-method push
regression now passes, including the code-A/docs-B final-status sequence.

The sole shell conflict was resolved by retaining the accepted C2 direct PR46Host
bootstrap block verbatim, under the existing timed `run_captured` boundary. The
duplicate CI adapter call was removed. Source presence/partial/symlink/dangling-link
and missing/symlink-bootstrap guards remain; the same bootstrap continues to verify
production pins, its own resolved lock, private paths and fresh executable. Replay,
no-Python-PATH replay, strict platform gates and Kit/Store/CLI tests are unchanged.
Conflict markers are gone from the working file, but the index intentionally still
records the unresolved merge until root stages the resolution.

`tests/test_ci_speedup_integration.py` supplies new pure/mock combination controls:
the actual Python bootstrap runs beneath the actual timing/shell code, while only
Swift/platform executables are synthetic. A complete feature resolves/builds its
host exactly once, before both test packages; host resolve/build/pin/missing-binary
failures reject with actual nonzero parent timing. Guard, owned-stale archive,
foreign/private-path and absent-feature controls retain the original boundaries.
No native performance result is inferred from these mocked timings.

Owner compatibility was checked through the actual C2 plan/execution paths, not
by adding a guessed filter. CI-only execution retains exactly Probe/App/native
Python and never calls the host builder, even with PR46 sources present. Its actual
result remains accepted by the frozen execution-summary allowlist. A paired full
local Kit run still invokes preparation and inserts one `pr46-host-build` build
row at execution time, with zero test-count contribution. `ci_plan.py` is unchanged;
no extra host owner name or C5 retention interface was introduced.

### Frozen C2 fixture dependency compatibility

One root-owned test setup is incompatible with the timed shell: the isolated
`PR46ShellApplicabilityTests` fixture copies the shell and four helper scripts but
omits the existing `ci_timing.py` dependency. Its four methods currently fail early
(nine assertion events), before the intended host behavior is reached. This is
reported separately from passing combination controls; no assertion was removed.

The exact proposed change only adds `ci_timing.py` to that fixture's copy tuple.
All four methods pass when that one-line candidate is evaluated in memory. The
actual frozen file is **NOT_APPLIED**, preserving root's automatic-merge hash:

```text
.koe-evidence/ci-pr49-r3-green/proposed-c2-fixture-dependency.patch
.koe-evidence/ci-pr49-r3-green/proposed-c2-fixture-dependency.json
```

Root must approve/apply that test setup compatibility change before full discovery.
This implementor does not expand the write set or alter any of the 41 frozen files.

### Evidence boundaries

The brief reports old-baseline PR49 target 26 CI as two runs / ten jobs green,
Kit237/CLI4/Probe180/native Python11/skills250, both final statuses and a single
317-second wall time. Incoming C2 has root-verified three runs / twelve jobs,
Swift331/CLI15/Probe180/Python272/skills250 and dual PASS reviews. These are separate
prior candidates, not proof of this combination or stable speed improvement.

Final per-suite counts, index/frozen-file hashes and build requests are recorded
under `.koe-evidence/ci-pr49-r3-green/`. Full discovery, actual Swift/Xcode/resolve,
signing/native fixtures, target 26 CI and performance measurements for this combined
candidate remain `NOT_RUN`; root schedules them serially after integration. No
device, App launch, recording, credential or permission operation was performed.

Final selected R3 results (methods, not loop scenarios):

| Scope | Methods | Passed | Failed methods | Assertion events | Errors | Skips |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Frozen push RED after fix | 10 | 10 | 0 | 0 | 0 | 0 |
| New integration controls | 9 | 9 | 0 | 0 | 0 | 0 |
| Existing pure/mock preservation | 192 | 192 | 0 | 0 | 0 | 0 |
| Frozen incoming C2 controls, actual file | 18 | 14 | 4 | 9 | 0 | 0 |
| Proposed C2 fixture setup, memory only | 4 | 4 | 0 | 0 | 0 | 0 |

Actual-tree selected total is 225 passed / 4 failed methods, zero errors/skips. The
four in-memory passes are separate and do not waive or replace the frozen failures.
An initial new stale-host fixture incorrectly created an intermediate directory
with non-private default mode; the new fixture now creates its own private parents
with the required mode. The production private-path guard and all old assertions
were retained, and the nine-method integration suite passed on rerun.
