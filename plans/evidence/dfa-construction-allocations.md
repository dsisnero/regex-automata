# Dense DFA construction allocation audit

The report in `../shards_issues/regex-automata.1.md` identifies repeated
transition-set and epsilon-closure allocations during the first use of lrama's
optional Logos grammar lexer. This audit reproduces the actual generated
`Lrama::Lexer::LogosToken.compile_dfa` method, including its combined DFA and
per-pattern prefix DFAs.

The baseline is regex-automata v0.2.1, commit
`d5c9ed47f8da084858131d60609f7ae3016fe58d`. The consumer source was copied from
lrama.cr at `67604946a7c1afd53b52c55c28c01e5c872b4977`, with its installed Logos
dependency pinned to `705b2d2f38f97b0192280d85d2363d6c6a88c43d`. Both builds
used the same consumer snapshot, dependency versions, Crystal 1.22.3, release
compilation and macOS arm64 host.

## Change and source contract

Rust `src/dfa/determinize.rs::Runner` owns reusable sparse sets and an epsilon
stack. Its ordered-state builder copies state data on insertion. The pinned
`src/util/determinize/mod.rs::epsilon_closure` includes its seed, even for
terminal or unsatisfied look states, and follows conditional epsilon edges
only when their assertion is satisfied.

Crystal `src/regex/automata/dfa.cr::Builder#build` previously allocated
`next_set` for each byte-class transition, then called
`NFA#epsilon_closure_with_look` solely to query the result's emptiness.
That closure starts with all seeds, so its emptiness is exactly the seed set's
emptiness. The final change reuses one build-local transition set and checks
it directly. State interning still computes its existing ordered closure and
takes an owned copy before scratch is cleared. Look predicates, match ordering,
quit transitions, EOI transitions and determinization order follow the existing
paths.

Crystal retains its existing insertion-ordered hash set representation for
transition scratch, where Rust uses bounded sparse sets. The scratch is local
to one build and introduces no shared mutable state or additional fields in
returned DFAs. It adds no work to the search path.

An initial experiment reused the unordered closure's set and stack as well.
It reduced allocation calls and GC bytes, but the final implementation removes
that unnecessary traversal entirely and requires no NFA API change.

## Reproduction

The optional harness is `scripts/bench_logos_dfa_construction.cr`. With
`-Dallocation_counts`, it counts calls to Crystal's GC allocation/reallocation
entry points. It also reads `GC.stats.total_bytes`. Omit the counting flag for
timing runs, which report blank allocation-call fields and process CPU time. Compilation finishes before measurement. It performs
four runs, discards run zero for warm averages, and separates repeated fresh
construction from searches on a previously built DFA. It also emits a digest
of all native DFA bytes and their summed `memory_usage`.

This setup uses the installed dependencies of a sibling `../lrama.cr` checkout.
All generated files and dependency symlinks live under this repository's
`temp/lrama-issue`. Run from the regex-automata root.

```bash
mkdir -p temp/lrama-issue/baseline-shard
git archive v0.2.1 src | tar -x -C temp/lrama-issue/baseline-shard
python3 - <<'PY'
from pathlib import Path
root = Path.cwd()
scratch = root / "temp/lrama-issue"
consumer = root.parent / "lrama.cr"
for label in ("baseline", "final"):
    libraries = scratch / f"{label}-lib"
    libraries.mkdir(exist_ok=True)
    targets = {dep.name: dep.resolve() for dep in (consumer / "lib").iterdir()}
    targets["lrama"] = consumer
    targets["regex-automata"] = scratch / "baseline-shard" if label == "baseline" else root
    for name, target in targets.items():
        link = libraries / name
        if not link.exists():
            link.symlink_to(target, target_is_directory=True)
PY
CRYSTAL_PATH="$PWD/temp/lrama-issue/baseline-lib:$(crystal env CRYSTAL_PATH)" \
  CRYSTAL_CACHE_DIR="$PWD/temp/lrama-issue/cache-benchmark" \
  crystal build --release -Duse_logos_lexer -Dallocation_counts scripts/bench_logos_dfa_construction.cr \
  -o temp/lrama-issue/baseline-measure
CRYSTAL_PATH="$PWD/temp/lrama-issue/final-lib:$(crystal env CRYSTAL_PATH)" \
  CRYSTAL_CACHE_DIR="$PWD/temp/lrama-issue/cache-benchmark" \
  crystal build --release -Duse_logos_lexer -Dallocation_counts scripts/bench_logos_dfa_construction.cr \
  -o temp/lrama-issue/final-measure
ITERATIONS=10 RUNS=4 temp/lrama-issue/baseline-measure > temp/lrama-issue/baseline.csv
ITERATIONS=10 RUNS=4 temp/lrama-issue/final-measure > temp/lrama-issue/final.csv
```

## Results

The table shows the mean per fresh lexer compilation from runs 1–3, with
ten compilations in each run. Each invocation directly calls `compile_dfa`.

| Measurement | v0.2.1 baseline | Initial scratch experiment | Final patch |
| --- | ---: | ---: | ---: |
| Allocation calls | 1,065,104 | 684,363 | 684,277 |
| Reallocation calls | 27,520 | 2,775 | 2,765 |
| GC-allocated bytes | 53,805,964 | 34,826,804 | 34,822,622 |
| Retained DFA bytes | 8,472 | 8,472 | 8,472 |

The final patch reduces construction allocation calls by 35.8%, reallocations
by 90.0%, and GC-allocated bytes by 35.3%. The final patch is confined to
the dense builder.

The digest of the combined and per-pattern native DFA bytes is identical for
all three implementations:

`d5c93df28fdbfc5084e064ba0e58cb901094441d7f6388a3b4bc9581259d51f7`.

The state-count checksum is 1,606 per lexer compile. Warmed searches use the
same built DFA and anchored `%token NUM` input, with 100 warmup searches and
10,000 measured searches per run. Both versions make about one allocation
per search, zero reallocations, and allocate approximately 16 GC bytes per
search. Their match-offset checksum is 60,000 per measured run.

The first, cold process run is retained in the CSV output. For ten lexer
compilations it recorded 10,651,093 allocation calls and 538,114,576 GC bytes on
the baseline, and 6,842,760 calls and 348,271,808 GC bytes on the final patch.
Raw process and warm wall-clock times varied across repeats. For example,
three-compilation baseline runs were 220–241 ms, while the initial scratch
experiment ranged from 601–1,110 ms under a different host load. Later
back-to-back ten-compilation runs averaged 3,166 ms for baseline and 2,061 ms
for the scratch experiment. The final ten-compilation runs averaged 1,162 ms.

The initial allocation-counting runs produced substantial timing variation
on this loaded host. Their elapsed times support no latency or steady-state
speedup claim. The follow-up timing comparison below uses counting-disabled
binaries and alternating runs. The allocation counters measure entry-point calls, including minor
runtime bookkeeping. GC bytes measure collector allocation traffic. The
reported retained DFA size covers the backing data counted by `memory_usage`.

## Timing confirmation

A follow-up comparison uses release binaries with allocation counting disabled.
Both binaries use this harness and the same copied consumer and dependencies.
The baseline uses the archived v0.2.1 sources and the final binary uses the
production change in `05d9cbf`. Four process pairs alternate baseline/final,
final/baseline, baseline/final, final/baseline. Each process runs four batches
of 50 fresh lexer compilations, discards batch zero for warm averages, and
then measures four batches of 1,000,000 warmed searches. Each variant contributes
600 measured fresh compilations and 12 measured search batches.

Wall time uses `Time.instant`; process CPU time sums the current process's
user and system CPU from `Process.times`. This includes process GC work.
Every process checks native DFA digest, retained DFA size and checksums. Blank
allocation-call fields confirm that the counting methods were compiled out.

| Pair and order | Baseline wall ms/build | Final wall ms/build | Baseline CPU ms/build | Final CPU ms/build |
| --- | ---: | ---: | ---: | ---: |
| 0, baseline first | 27.194 | 25.526 | 29.562 | 27.101 |
| 1, final first | 28.132 | 27.344 | 30.250 | 28.137 |
| 2, baseline first | 29.386 | 25.462 | 31.050 | 26.943 |
| 3, final first | 30.331 | 26.972 | 32.324 | 28.331 |
| Mean | 28.761 | 26.326 | 30.796 | 27.628 |

Fresh lexer construction takes 8.5% less wall time and 10.3% less process CPU
on this fixture. Both measures improve in every pair. The result establishes a
construction improvement for the lrama/Logos workload. Warmed-search wall time
varies across pairs, including a small increase in pair 2; this audit makes no
matching-speed claim. The initial allocation-counting timings above remain a
record of their different measurement conditions.

The [timing TSV](dfa-construction-timing.tsv) records each process's warm means
and first-batch wall/CPU times. The first batch includes 50 fresh compilations
or 1,000,000 searches, as indicated by the `iterations` field. To reproduce
with the dependency symlinks prepared above, compile without `-Dallocation_counts`.
Run after both builds have finished so compilation does not overlap measurement.

```bash
CRYSTAL_PATH="$PWD/temp/lrama-issue/baseline-lib:$(crystal env CRYSTAL_PATH)" \
  CRYSTAL_CACHE_DIR="$PWD/temp/lrama-issue/cache-speed" \
  crystal build --release -Duse_logos_lexer scripts/bench_logos_dfa_construction.cr \
  -o temp/lrama-issue/baseline-speed
CRYSTAL_PATH="$PWD/temp/lrama-issue/final-lib:$(crystal env CRYSTAL_PATH)" \
  CRYSTAL_CACHE_DIR="$PWD/temp/lrama-issue/cache-speed" \
  crystal build --release -Duse_logos_lexer scripts/bench_logos_dfa_construction.cr \
  -o temp/lrama-issue/final-speed
for pair in 0 1 2 3; do
  if [ $((pair % 2)) -eq 0 ]; then
    order=(baseline final)
  else
    order=(final baseline)
  fi
  for variant in "${order[@]}"; do
    ITERATIONS=50 RUNS=4 SEARCH_ITERATIONS=1000000 \
      "temp/lrama-issue/$variant-speed" > "temp/lrama-issue/speed-$pair-$variant.csv"
  done
done
```

## Correctness checks

- Existing dense state-cache specs check owned keys and stable serialized bytes
  across repeated builds using one builder. Focused representation, dense,
  transformation and host regression specs pass all 91 examples.
- The final source passes all 16,848 cross-engine comparisons with pinned Rust.
- The copied lrama consumer passes 129 specs with `-Duse_logos_lexer`, and the
  original expression-grammar smoke case computes six LR states.
- The copied Logos dependency passes all 306 specs. Both the v0.2.1 baseline
  and final patch pass the full 23,404-spec shard suite with zero failures,
  errors or pending examples.
- Install, format, lint, inventory, format-check, type-check and diff checks pass
  using the inventory tooling described below. The benchmark script also passes
  its own lint and format checks.

## Verification tooling

The installed parity checker now requires a newer symbol-reference syntax
and rejects pre-existing ledger entries on the v0.2.1 baseline. The Crystal
Forge checker at commit
`472c645003a8235cb1efe99b3dbfe25813bd078d` accepts the existing inventory format.
The audit runs that version via the supported `PARITY_SKILL_DIR` override.
The pinned Rust source remains regex-automata 0.4.18 at
`72d650cb0a880a01ab6dc2137c0888e8f89740f7`.

```bash
mkdir -p temp/lrama-issue/parity-tools
git -C ~/.agents/skills/crystal_forge archive \
  472c645003a8235cb1efe99b3dbfe25813bd078d skills/cross-language-crystal-parity |
  tar -x -C temp/lrama-issue/parity-tools
make parity PARITY_SKILL_DIR="$PWD/temp/lrama-issue/parity-tools/skills/cross-language-crystal-parity"
```
