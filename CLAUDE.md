# awklog

A tiny stratified Datalog interpreter in portable AWK. Two runtime files, no build
step: `awklog` (POSIX sh wrapper, does all CLI parsing) and `awklog.awk` (the whole
engine). `Makefile`, `tests/`, and `examples/` are convenience only.

`README.md` is the reference for the language, the CLI and the output formats,
and its Design section describes how the engine works. Comments in the code
explain the parts that are not obvious; keep them self-contained (no citations
to documents, no history such as "since M5" or "in v1").

## Workflow: one commit per change

Each self-contained change ends in its own commit, and is not done -- and must
not be committed -- until all of:

1. A change that adds or alters behaviour adds or updates cases in
   `tests/cases/` (`NAME.dl` plus `NAME.out`, and `NAME.err`/`NAME.status`/
   `NAME.args` as needed; see the header of `tests/run.sh`).
2. `make test` is green, and `make lint` and `make count` pass.
3. A review has been run on the staged diff (`/code-review`) and its findings are
   either fixed or explicitly dismissed with a reason.

Report test and review results honestly in the commit message and in chat; never
commit with a red harness or an unreviewed diff. If a change is blocked partway,
say what is left rather than committing half of it as if finished.

Commit messages: short imperative subject, then what the change covers and what
was tested.

## Commands

```sh
make test                 # tests/run.sh: every case x {semi, naive, semi -I} x every awk
                          # found, then tests/fuzz.sh on 25 generated programs
make sweep                # the same, but exit 2 unless all four awks are found
make fuzz                 # tests/fuzz.sh: 500 generated programs, naive vs semi vs semi -I vs awks
sh tests/run.sh NAME      # one case; VERBOSE=1 to list passes
make lint                 # sh -n, awk parse check, forbidden-construct grep
make count                # line count (informational)
./awklog -c -v file.dl    # check only, verbose diagnostics
```

`./awklog` runs uninstalled: it prefers the `awklog.awk` sitting beside it.
`AWK=mawk ./awklog ...` picks the interpreter. All four awks in the portability
matrix are installed here (BWK awk 20200816, mawk 1.3.4, gawk 5.4.1, `gawk --posix`),
and `tests/run.sh` runs every case under each of them, so the sweep is continuous.

## Constraints that bite

- **POSIX awk only.** No `gensub`, `asort`/`asorti`, `PROCINFO`, arrays of arrays,
  `switch`, `typeof`, indirect calls, `length(array)`, whole-array `delete`, or `\s`.
  Use `a[x, y]` with explicit `SUBSEP`, `(k in a)` for membership, `array_clear()` to
  empty an array. `make lint` greps for the forbidden set; keep it passing.
- **No autovivification.** `if (a[k])` creates `a[k]`; always test with `(k in a)`.
- **Encoding hazards.** `CONVFMT`/`OFMT` are pinned to `%.17g` and `SUBSEP` to `\034`
  in `init()`; numbers in tuple keys go through `number_text()` (`%d`, which
  is exact because every integer lies within +/-(2^53 - 1): the lexer
  refuses larger literals, and `int_exact()` guards every computed value, so
  anything new that produces an integer must call it), and `value_escape()`
  escapes `\` and `SUBSEP` inside strings.
  Changing any of these silently corrupts tuple identity.
- **Options travel through `ENVIRON`**, not `awk -v`, because `-v` processes escapes
  and would corrupt a query containing `\n`. The wrapper owns option parsing and
  validation; `awklog.awk` re-validates and also accepts `-v awklog_*` for direct use.
- **Everything runs in `END`.** Only option decoding lives in `BEGIN`; `die()` is only
  safe from `END`, and the `dying` flag covers the `BEGIN` path.
- **Readable over short.** Plain code, no golf; take a simplification where the code
  genuinely gets simpler, not to cut lines. `make count` is informational.
- Tests and the wrapper are POSIX `sh`, no bashisms. `LC_ALL=C` for byte-deterministic
  ordering.

## Style

Hard tabs for indentation, K&R braces, BSD-ish comment banners between function
groups. Comments explain *why* (the portability trap, the language rule), not what.
