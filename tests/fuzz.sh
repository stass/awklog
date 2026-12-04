#!/bin/sh
#
# awklog random differential test.
#
#	tests/fuzz.sh [count [first-seed]]	(default: 500 programs from seed 1)
#
# For each seed, tests/gen.awk writes a random safe, stratified program, and
# every awk found runs it under -D semi and -D naive: once with AWKLOG_DUMP
# set, which prints every relation, sorted, and, when that run succeeds,
# once with -s, which prints the queries' own rows -- sorted, because their
# order is an engine artefact.  Some programs fail at run time on purpose.
# Checked for each program:
#
#	- each run exits 0 with nothing on stderr, or exits 1 having reported
#	  an evaluation failure and nothing else, with nothing on stdout: the
#	  program is legal by construction, defines every predicate it reads
#	  and reads every predicate it derives, so any other diagnostic, a
#	  warning included, is a bug, and so is a run that exits 0 but writes
#	  to stderr;
#	- the two engines' output and exit status are byte-identical.  A run
#	  stops at the first failure it meets, and which one that is may
#	  differ between them, so the failure message is not compared;
#	- -D semi prints byte-identical unsorted query rows and exit status
#	  with its join indexes as without them (-I), since an index changes
#	  only the work a run does and not the order it finds rows in;
#	- every awk's output is byte-identical to the first awk's, which makes
#	  this a portability sweep over programs nobody wrote by hand;
#	- the dump of a run that succeeded is not empty, so that a broken hook
#	  cannot pass as agreement.
#
# A failure names its seed; awk -v seed=N -f tests/gen.awk reproduces the
# program under any awk, since the generator carries its own PRNG.
#
# Environment: AWKS, SWEEP, AWKLOG and AWKLOG_AWK as for tests/run.sh.

LC_ALL=C
export LC_ALL

here=${0%/*}
[ "$here" = "$0" ] && here=.
root=$(cd "$here/.." && pwd)

count=${1:-500}
first=${2:-1}

AWKLOG=${AWKLOG:-$root/awklog}
AWKLOG_AWK=${AWKLOG_AWK:-$root/awklog.awk}
export AWKLOG_AWK
unset AWKLOG_CELLS AWKLOG_CHECK AWKLOG_EXPORT AWKLOG_FORMAT AWKLOG_MODE \
	AWKLOG_QUERY AWKLOG_QUIET AWKLOG_SCAN AWKLOG_SCHEMA AWKLOG_SORT \
	AWKLOG_STDERR AWKLOG_STEPS AWKLOG_TYPED AWKLOG_VERBOSE AWKLOG_WERROR

me=fuzz.sh	# named in awks.sh's diagnostics
. "$here/awks.sh"

tmp=${TMPDIR:-/tmp}/awklog-fuzz.$$
mkdir -p "$tmp" || exit 2
trap 'rm -rf "$tmp"' 0
trap 'rm -rf "$tmp"; exit 1' 1 2 3 13 15

failed=0
rows=0
empty=0
failing=0
nawks=0
# Totals of the generator's own summary line, to show what the run covered.
tally="facts=0 rules=0 recursive=0 negations=0 comparisons=0 arithmetic=0 bits=0 text=0 aggregates=0 radix=0 numeric=0"

# The evaluation failures a generated program may meet: arithmetic and the
# bit operations on a bad operand or a result out of range.
evalfail=':[0-9]+:[0-9]+: error: (integer overflow|division by zero'
evalfail="$evalfail|((first|second) )?operand of|(value|count) of sh[lr])"

fail() {
	failed=$((failed + 1))
	echo "FAIL seed $seed [$1]: $2 (awk -v seed=$seed -f tests/gen.awk)"
	[ -n "$3" ] && sed 's/^/    | /' "$3"
}

seed=$first
last=$((first + count - 1))
while [ "$seed" -le "$last" ]; do
	awk -v seed="$seed" -f "$here/gen.awk" > "$tmp/prog.dl" || exit 2
	tally=$(sed -n 1p "$tmp/prog.dl" | awk -v tally="$tally" '{
		n = split(tally, t, " ")
		for (i = 1; i <= n; i++) {
			split(t[i], kv, "=")
			for (j = 2; j <= NF; j++)
				if (index($j, kv[1] "=") == 1)
					kv[2] += substr($j, length(kv[1]) + 2)
			printf "%s%s=%d", (i > 1 ? " " : ""), kv[1], kv[2]
		}
	}')
	ref=
	while IFS= read -r awkcmd; do
		[ -z "$awkcmd" ] && continue
		AWK=$awkcmd; export AWK
		for mode in semi naive; do
			AWKLOG_DUMP=1 "$AWKLOG" -D "$mode" "$tmp/prog.dl" \
				< /dev/null > "$tmp/dump.$mode" 2> "$tmp/err.$mode"
			status=$?
			if [ "$status" -eq 0 ]; then
				echo "--- query rows" >> "$tmp/dump.$mode"
				"$AWKLOG" -s -D "$mode" "$tmp/prog.dl" < /dev/null \
					>> "$tmp/dump.$mode" 2>> "$tmp/err.$mode"
				status=$?
			fi
			if [ "$status" -ne 0 ] && [ "$status" -ne 1 ]; then
				fail "$awkcmd -D $mode" "exit status $status" \
					"$tmp/err.$mode"
				continue 2
			fi
			if [ "$status" -eq 0 ] && [ -s "$tmp/err.$mode" ]; then
				fail "$awkcmd -D $mode" "exited 0 but wrote to stderr" \
					"$tmp/err.$mode"
				continue 2
			fi
			if [ "$status" -eq 1 ] && [ ! -s "$tmp/err.$mode" ]; then
				fail "$awkcmd -D $mode" "exited 1 and reported nothing"
				continue 2
			fi
			# gen.awk writes no constraints, so status 1 can only be an
			# evaluation failure, which prints nothing on stdout; a
			# violated constraint would exit 1 and still dump.
			if [ "$status" -eq 1 ] && [ -s "$tmp/dump.$mode" ]; then
				fail "$awkcmd -D $mode" "failed but wrote to stdout" \
					"$tmp/dump.$mode"
				continue 2
			fi
			# The location prefix holds the program's path, the same
			# for every run of this seed, so it is matched loosely.
			if grep -v -E "$evalfail" \
			    "$tmp/err.$mode" > "$tmp/other"; then
				fail "$awkcmd -D $mode" \
					"wrote a diagnostic other than an evaluation failure" \
					"$tmp/other"
				continue 2
			fi
			echo "--- exit status $status" >> "$tmp/dump.$mode"
		done
		if ! diff -u "$tmp/dump.naive" "$tmp/dump.semi" > "$tmp/diff"; then
			fail "$awkcmd" "naive and semi disagree" "$tmp/diff"
			continue
		fi
		for lookup in index scan; do
			engine="-D semi"
			[ "$lookup" = scan ] && engine="$engine -I"
			# shellcheck disable=SC2086
			"$AWKLOG" $engine "$tmp/prog.dl" < /dev/null \
				> "$tmp/run.$lookup" 2> "$tmp/err.$lookup"
			st=$?
			echo "--- exit status $st" >> "$tmp/run.$lookup"
			# A run that succeeds reports nothing, and one that
			# fails may fail at another binding under -I, so only
			# its exit status and its empty stdout are compared.
			if [ "$st" -eq 0 ]; then
				cat "$tmp/err.$lookup" >> "$tmp/run.$lookup"
			elif [ ! -s "$tmp/err.$lookup" ]; then
				fail "$awkcmd $engine" "exited $st and reported nothing"
				continue 2
			fi
		done
		if ! diff -u "$tmp/run.scan" "$tmp/run.index" > "$tmp/diff"; then
			fail "$awkcmd" "-D semi differs under -I" "$tmp/diff"
			continue
		fi
		if [ "$status" -eq 0 ] && ! grep -q '	#	' "$tmp/dump.semi"; then
			fail "$awkcmd" "exited 0 but dumped no relations"
			continue
		fi
		if [ -z "$ref" ]; then
			ref=$awkcmd
			cp "$tmp/dump.semi" "$tmp/dump.ref"
			[ "$status" -eq 1 ] && failing=$((failing + 1))
			# Derived rows: those of the p* predicates, less the
			# per-predicate size lines.  A few programs derive
			# nothing, and a run where most did would be no test.
			n=$(grep '^p' "$tmp/dump.ref" | grep -c -v '	#	')
			rows=$((rows + n))
			[ "$n" -eq 0 ] && empty=$((empty + 1))
		elif ! diff -u "$tmp/dump.ref" "$tmp/dump.semi" > "$tmp/diff"; then
			fail "$awkcmd" "dump differs from $ref's" "$tmp/diff"
		fi
	done <<AWKS_EOF
$AWKS
AWKS_EOF
	seed=$((seed + 1))
done

awk_list=$(echo "$AWKS" | tr '\n' ' ')
echo "fuzz: $count program(s) from seed $first, $failed failure(s); awk: $awk_list"
echo "fuzz: $rows derived row(s), $empty program(s) deriving none," \
	"$failing failing at run time; generated $tally"
if [ -n "$awks_missing" ]; then
	echo "fuzz.sh: warning: missing:$awks_missing; the portability sweep" \
		"is incomplete" >&2
fi
[ "$failed" -eq 0 ] || exit 1
exit 0
