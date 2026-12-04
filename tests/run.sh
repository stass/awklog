#!/bin/sh
#
# awklog test harness.
#
#	tests/run.sh [name ...]
#
# Each case in tests/cases is a set of files sharing one basename:
#
#	NAME.dl		the program (may contain embedded queries)
#	NAME.args	extra CLI arguments, one line	(default: none);
#			a file it names is relative to the repository
#			root, where make runs the harness
#	NAME.direct	present to run awk -f awklog.awk instead of the
#			wrapper; NAME.args then holds -v
#			awklog_* assignments rather than options
#	NAME.env	environment assignments for every run, one line,
#			such as LC_ALL=en_US.UTF-8; a case whose NAME.env
#			names a locale that is not installed is skipped
#	NAME.file	the name the program runs under, one line, in
#			which printf %b escapes such as \0033 spell bytes
#			a committed file name should not hold: a copy of
#			NAME.dl under that name, in a scratch directory
#			stripped from stderr like the case directory.
#			A name ending in "/" is made an empty directory
#			instead, for an operand the wrapper refuses.  The
#			name is the output of a command substitution, so
#			trailing newlines are dropped, a \c ends it early,
#			and it holds no other "/"
#	NAME.stdin	present to give the program on standard input
#			rather than as an operand
#	NAME.awks	the awk commands, one per line, that run the case
#			(default: every awk found), for a result that
#			only some awks are known to give
#	NAME.nodump	present when the case legitimately dumps no relations
#	NAME.nodiff	present to skip the differential run: NAME.args ends
#			in an operand, which the -D it appends cannot follow,
#			or in an option that would take that -D as its value,
#			or the case fails on a query row, which the dump
#			never prints, so its exit status would differ there,
#			or the case sets -L or -S at the edge of what a run
#			uses and crosses it on query rows, which a dump run
#			neither holds nor sorts (the dump itself is free)
#	NAME.out	expected stdout, byte-exact	(default: empty)
#	NAME.err	expected stderr, one pattern per line, each must match
#	NAME.stderr	expected stderr, byte-exact once the case directory is
#			stripped from file names; an empty file pins that
#			nothing is reported at all
#	NAME.status	expected exit status		(default: 0)
#	NAME.alt.status	present when a second outcome is also correct, with
#			NAME.alt.out, .alt.err and .alt.stderr as above: for
#			a result that rests on the awk itself, such as
#			whether it compares bytewise under a given locale,
#			or on the engine, such as which of two evaluation
#			failures a run meets first
#
# Every case runs under -D semi and -D naive, under every awk found, and both
# engines must produce NAME.out; so must -D semi -I, which turns the join
# indexes off, with the same exit status.  Each case is then run again per awk
# with AWKLOG_DUMP=1, which prints every relation, under -D semi, -D naive and
# -D semi -I, and the three dumps must be byte-identical: that compares the
# whole model, not only the rows the case's queries happen to ask for, and
# checks every indexed lookup against a plain scan.  A run that dies prints no
# dump, and the three need only agree on its exit status, each with empty
# stdout and a diagnostic.
#
# A case NAME.dl may be a symlink into examples/, so that every command an
# example documents is pinned by a case and the two cannot drift apart.
#
# Environment:
#	AWKS	newline-separated awk commands to test (default: those found)
#	AWKLOG	wrapper to test (default: the one beside this script)
#	SWEEP	set to 1 to fail unless all four awks of the portability
#		matrix are found (make sweep)
#	VERBOSE	set to 1 to print every passing case

LC_ALL=C
export LC_ALL

here=${0%/*}
[ "$here" = "$0" ] && here=.
root=$(cd "$here/.." && pwd)
cases=$root/tests/cases

AWKLOG=${AWKLOG:-$root/awklog}
AWKLOG_AWK=${AWKLOG_AWK:-$root/awklog.awk}
export AWKLOG_AWK

# The wrapper overwrites every setting it passes, but a direct case reaches
# awklog.awk without it, so a stray AWKLOG_QUIET in the caller's shell would
# otherwise silence that case's output.
unset AWKLOG_CELLS AWKLOG_CHECK AWKLOG_DUMP AWKLOG_EXPORT AWKLOG_FORMAT \
	AWKLOG_MODE AWKLOG_QUERY AWKLOG_QUIET AWKLOG_SCAN AWKLOG_SCHEMA \
	AWKLOG_SORT AWKLOG_STDERR AWKLOG_STEPS AWKLOG_TYPED AWKLOG_VERBOSE \
	AWKLOG_WERROR

if [ ! -x "$AWKLOG" ]; then
	echo "run.sh: $AWKLOG is not executable" >&2
	exit 2
fi

me=run.sh	# named in awks.sh's diagnostics
. "$here/awks.sh"

tmp=${TMPDIR:-/tmp}/awklog-test.$$
mkdir -p "$tmp" || exit 2
named=$tmp/named	# name_case's directory
trap 'rm -rf "$tmp"' 0
trap 'rm -rf "$tmp"; exit 1' 1 2 3 13 15

total=0
failed=0
skipped=0

# report_fail NAME AWKCMD MODE REASON
report_fail() {
	failed=$((failed + 1))
	echo "FAIL $1 [$2 -D $3]: $4"
}

# Compare actual stderr against NAME.err: every non-empty expected line must
# match somewhere in the output, so locations can be pinned without demanding
# byte-exact wording of everything else.
check_err() {
	expected=$1
	actual=$2
	missing=
	while IFS= read -r pattern; do
		[ -z "$pattern" ] && continue
		if ! grep -q "$pattern" "$actual"; then
			missing=$pattern
			break
		fi
	done < "$expected"
	if [ -n "$missing" ]; then
		echo "$missing"
		return 1
	fi
	return 0
}

# invoke NAME AWKCMD MODE WHEN [scan] -- run one case under the caller's
# redirections, with the case's arguments in $args and the program operand
# in $program (see name_case).  WHEN says where the engine is chosen: "first"
# puts it before those arguments, so that a case may pin its own, and "last"
# after them, so that it wins.  A direct case chooses
# it with -v, the one channel awk -f leaves it.  "scan" turns the join indexes
# off, as -I does, always before the case's arguments, so that a case that
# sets the switch itself keeps its own value.  stdin is /dev/null so that a
# case cannot reach the harness's own, whatever the program under test decides
# to read, unless NAME.stdin gives the program there.
#
# Globbing is off while $args and $inv_env are split: a query such as
# edge(X,Y)? is also a pattern, and a file in the caller's directory that
# matched it would silently take its place.
# shellcheck disable=SC2086
invoke() {
	inv_scan=
	inv_direct_scan=
	if [ "${5:-}" = scan ]; then
		inv_scan=-I
		inv_direct_scan="-v awklog_scan=1"
	fi
	inv_env=
	[ -f "$1.env" ] && inv_env=$(cat "$1.env")
	inv_operand=$program
	inv_input=/dev/null
	if [ -f "$1.stdin" ]; then
		inv_operand=
		inv_input=$program
	fi
	set -f
	if [ -f "$1.direct" ] && [ "$4" = first ]; then
		env $inv_env $2 $inv_direct_scan -v awklog_mode="$3" $args \
			-f "$AWKLOG_AWK" ${inv_operand:+"$inv_operand"} < "$inv_input"
	elif [ -f "$1.direct" ]; then
		env $inv_env $2 $inv_direct_scan $args -v awklog_mode="$3" \
			-f "$AWKLOG_AWK" ${inv_operand:+"$inv_operand"} < "$inv_input"
	elif [ "$4" = first ]; then
		env $inv_env "$AWKLOG" $inv_scan -D "$3" $args ${inv_operand:+"$inv_operand"} < "$inv_input"
	else
		env $inv_env "$AWKLOG" $inv_scan $args -D "$3" ${inv_operand:+"$inv_operand"} < "$inv_input"
	fi
	invoke_status=$?
	set +f
	return "$invoke_status"
}

# outcome_matches PREFIX -- whether the run just made meets PREFIX.status,
# PREFIX.out, PREFIX.err and PREFIX.stderr: its exit status is in $got_status,
# its stdout in $tmp/out, its stderr in $tmp/err and, as the stderr checks
# compare it, in $tmp/err.cmp.  On a mismatch $why says what differs and
# $tmp/why holds the evidence.
outcome_matches() {
	want_status=0
	[ -f "$1.status" ] && want_status=$(cat "$1.status")
	if [ "$got_status" -ne "$want_status" ]; then
		why="exit status $got_status, expected $want_status"
		cp "$tmp/err" "$tmp/why"
		return 1
	fi

	if [ -f "$1.out" ]; then
		want_out=$1.out
	else
		: > "$tmp/empty"
		want_out=$tmp/empty
	fi
	if ! diff -u "$want_out" "$tmp/out" > "$tmp/why" 2>&1; then
		why="stdout differs"
		return 1
	fi

	# An index changes only the work a run does, and two -v counters are
	# all that report it: the tuple scans and the indexes built.  Under -I
	# both the expected and the actual stderr lose those two (run_case has
	# done the actual, in $tmp/err.cmp), and the rest must match as it does
	# with the indexes on.
	want_err=$1.err
	want_stderr=$1.stderr
	if [ "$mode" = scan ]; then
		for f in err stderr; do
			[ -f "$1.$f" ] || continue
			counters_out < "$1.$f" > "$tmp/want.$f"
		done
		want_err=$tmp/want.err
		want_stderr=$tmp/want.stderr
	fi

	if [ -f "$1.err" ]; then
		if ! missing=$(check_err "$want_err" "$tmp/err.cmp"); then
			why="stderr does not match: $missing"
			cp "$tmp/err.cmp" "$tmp/why"
			return 1
		fi
	fi

	# The harness names every program by its absolute path, which no
	# expected file can spell, so the directory -- the case directory or
	# name_case's -- is stripped first.  It is matched as a fixed string,
	# since a path may hold regex characters, and in the two spellings
	# stderr gives a byte outside printable ASCII as well as raw: \xHH
	# from awklog.awk and "?" from the wrapper.
	if [ -f "$1.stderr" ]; then
		cases_dir="$cases/" named_dir="$named/" awk '
		BEGIN {
			for (code = 32; code < 127; code++)
				printable = printable sprintf("%c", code)
			for (code = 1; code < 256; code++)
				hex[sprintf("%c", code)] = sprintf("\\x%02x", code)
		}
		function spell(dir, wrapper,   i, c, out) {
			out = ""
			for (i = 1; i <= length(dir); i++) {
				c = substr(dir, i, 1)
				if (index(printable, c))
					out = out c
				else if (wrapper)
					out = out "?"
				else
					out = out hex[c]
			}
			return out
		}
		function strip(dir,   i) {
			while ((i = index($0, dir)) > 0)
				$0 = substr($0, 1, i - 1) substr($0, i + length(dir))
		}
		function strip_all(dir) {
			strip(dir)
			strip(spell(dir, 0))
			strip(spell(dir, 1))
		}
		{
			strip_all(ENVIRON["cases_dir"])
			strip_all(ENVIRON["named_dir"])
			print
		}' "$tmp/err.cmp" > "$tmp/err.rel"
		if ! diff -u "$want_stderr" "$tmp/err.rel" > "$tmp/why" 2>&1; then
			why="stderr differs"
			return 1
		fi
	fi
	return 0
}

# run_case DL AWKCMD MODE -- MODE is semi, naive, or scan, which is semi with
# the join indexes off.
run_case() {
	dl=$1
	awkcmd=$2
	mode=$3
	name=${dl%.dl}
	base=${name##*/}
	engine=$mode
	lookup=
	label=$mode
	if [ "$mode" = scan ]; then
		engine=semi
		lookup=scan
		label="semi -I"
	fi

	# No arguments by default: a case that prints rows pins the order the
	# evaluator produces them in.  That order is unspecified and differs
	# between the engines, so NAME.out has to be an order both agree on.
	# A case where they do not must either pin one engine in NAME.args,
	# the way eval-semi-scans and eval-naive-scans do, or pass -s, which
	# sorts each query's rows and leaves the two engines nothing to
	# disagree about.  What they must always agree on is the model, and
	# that is diff_case's job, not this one.
	args=
	[ -f "$name.args" ] && args=$(cat "$name.args")

	total=$((total + 1))
	AWK=$awkcmd; export AWK
	invoke "$name" "$awkcmd" "$engine" first $lookup > "$tmp/out" 2> "$tmp/err"
	got_status=$?
	if [ "$mode" = scan ]; then
		counters_out < "$tmp/err" > "$tmp/err.cmp"
	else
		cp "$tmp/err" "$tmp/err.cmp"
	fi

	# A case with a second correct outcome fails only when the run meets
	# neither, and is then reported against the first.
	if ! outcome_matches "$name"; then
		mv "$tmp/why" "$tmp/why.first"
		first_why=$why
		if [ ! -f "$name.alt.status" ] || ! outcome_matches "$name.alt"; then
			report_fail "$base" "$awkcmd" "$label" "$first_why"
			sed 's/^/    | /' "$tmp/why.first"
			return 1
		fi
	fi

	[ "${VERBOSE:-0}" = 1 ] && echo "ok   $base [$awkcmd -D $label]"
	return 0
}

# counters_out -- stdin to stdout without the -v counters an index changes:
# the tuple scans at the end of the evaluation line, and the line counting
# the indexes built.  It applies to expected patterns and actual stderr
# alike.
counters_out() {
	sed -e '/index(es) built$/d' -e 's/, [0-9]* tuple scan(s)$//'
}

# Differential check: the same program through both engines, and through the
# semi-naive one with its join indexes off, must leave every relation
# identical.  AWKLOG_DUMP prints those relations, sorted, and suppresses the
# queries' own rows, whose order is an engine artefact and would otherwise
# make two agreeing engines look like they diverged.
#
# -D comes after the case's own arguments so that it wins over any -D they
# carry: eval-semi-scans and its naive twin pin one engine each, and comparing
# an engine with itself would prove nothing.
#
# The exit statuses must agree too, and a case that exits 0 must dump
# something.  A case that dies does so under every engine and leaves empty
# dumps, which diff calls an agreement -- true, but it is an agreement about
# nothing, and without this guard a case that started failing for an unrelated
# reason would go on passing its differential check in silence.  A case that
# dies must leave stdout empty and report an error under each engine, which
# need not be the same error.  The check-only cases have no model to compare
# and are skipped by name.
diff_case() {
	dl=$1
	awkcmd=$2
	name=${dl%.dl}
	base=${name##*/}

	# getopts stops at the first operand, so a -D appended after one would
	# be taken for a file name (cli-stdin-dash passes "-").
	[ -f "$name.nodiff" ] && return 0

	args=
	[ -f "$name.args" ] && args=$(cat "$name.args")

	want_status=0
	[ -f "$name.status" ] && want_status=$(cat "$name.status")
	alt_status=
	[ -f "$name.alt.status" ] && alt_status=$(cat "$name.alt.status")

	total=$((total + 1))
	AWK=$awkcmd; export AWK
	AWKLOG_DUMP=1; export AWKLOG_DUMP
	invoke "$name" "$awkcmd" semi last > "$tmp/dump.semi" 2> "$tmp/err.semi"
	semi_status=$?
	invoke "$name" "$awkcmd" naive last > "$tmp/dump.naive" 2> "$tmp/err.naive"
	naive_status=$?
	invoke "$name" "$awkcmd" semi last scan > "$tmp/dump.scan" 2> "$tmp/err.scan"
	scan_status=$?
	unset AWKLOG_DUMP

	if [ "$semi_status" -ne "$naive_status" ]; then
		report_fail "$base" "$awkcmd" "naive/semi" \
			"exit status $naive_status under naive, $semi_status under semi"
		return 1
	fi
	if [ "$scan_status" -ne "$semi_status" ]; then
		report_fail "$base" "$awkcmd" "semi/semi -I" \
			"exit status $scan_status under -I, $semi_status without"
		return 1
	fi
	if [ "$semi_status" -ne "$want_status" ] &&
	   [ "$semi_status" != "$alt_status" ]; then
		report_fail "$base" "$awkcmd" "naive/semi" \
			"exit status $semi_status with AWKLOG_DUMP set, expected $want_status"
		return 1
	fi

	# A run that died has no model and prints nothing, and the engines may
	# stop at different failures, so only its outcome is compared: the
	# exit status above, empty stdout and a diagnostic.  A violated
	# constraint is not a death: evaluation finished, and the dump of it
	# is compared below like any other.
	if [ "$semi_status" -ne 0 ] && [ ! -s "$tmp/dump.semi" ]; then
		for run in semi naive scan; do
			if [ -s "$tmp/dump.$run" ] || [ ! -s "$tmp/err.$run" ]; then
				report_fail "$base" "$awkcmd" "naive/semi" \
					"under $run, a failed run must print nothing and report an error"
				sed 's/^/    | /' "$tmp/dump.$run" "$tmp/err.$run"
				return 1
			fi
		done
		[ "${VERBOSE:-0}" = 1 ] && echo "ok   $base [$awkcmd -D naive/semi]"
		return 0
	fi

	if ! diff -u "$tmp/dump.naive" "$tmp/dump.semi" > "$tmp/diff" 2>&1; then
		report_fail "$base" "$awkcmd" "naive/semi" \
			"the two engines disagree"
		sed 's/^/    | /' "$tmp/diff"
		return 1
	fi
	if ! diff -u "$tmp/dump.scan" "$tmp/dump.semi" > "$tmp/diff" 2>&1; then
		report_fail "$base" "$awkcmd" "semi/semi -I" \
			"indexed lookups and plain scans disagree"
		sed 's/^/    | /' "$tmp/diff"
		return 1
	fi

	# A run that succeeded has a model; an empty dump means the hook, not
	# the engines, has stopped working.  -c never evaluates, so it has
	# nothing to dump and is not asked to -- awklog_check=1 is its spelling
	# in a direct case -- nor does -d (awklog_schema=1), which checks as -c
	# does and, like -E, writes nothing under the dump, and a case that
	# declares NAME.nodump has no relations to begin with.
	if [ "$semi_status" -eq 0 ] && [ ! -f "$name.nodump" ] &&
	   ! grep -q . "$tmp/dump.semi"; then
		case " $args " in
		*" -c "*|*" awklog_check=1 "*|*" -d "*|*" awklog_schema=1 "*)
			;;
		*)	report_fail "$base" "$awkcmd" "naive/semi" \
				"exited 0 but dumped no relations"
			return 1 ;;
		esac
	fi

	[ "${VERBOSE:-0}" = 1 ] && echo "ok   $base [$awkcmd -D naive/semi]"
	return 0
}

# Locale names as locale_key spells them, so that en_US.UTF-8 matches the
# en_US.utf8 that glibc lists.
locale_key() {
	tr 'A-Z' 'a-z' | sed 's/-//g'
}
installed_locales=$(locale -a 2>/dev/null | locale_key)

# missing_locale NAME -- print the first locale NAME.env names that is not
# installed, and fail when there is none.  A run under a missing locale
# falls back to C, which would let a case about that locale pass without
# testing anything.
# shellcheck disable=SC2013
missing_locale() {
	[ -f "$1.env" ] || return 1
	set -f
	for ml_word in $(cat "$1.env"); do
		case $ml_word in
		LANG=?*|LC_*=?*)	;;
		*)	continue ;;
		esac
		ml_value=${ml_word#*=}
		case $ml_value in
		C|POSIX)	continue ;;
		esac
		ml_key=$(echo "$ml_value" | locale_key)
		if ! echo "$installed_locales" | grep -Fqx "$ml_key"; then
			set +f
			echo "$ml_value"
			return 0
		fi
	done
	set +f
	return 1
}

# runs_under NAME AWKCMD -- whether AWKCMD is one of the awks the case runs
# under.
runs_under() {
	[ -f "$1.awks" ] || return 0
	grep -Fqx "$2" "$1.awks"
}

# name_case DL -- set $program, the file a case's runs read: DL itself, or
# for a case with NAME.file a copy under the name that file spells, made once
# before any of the case's runs.
name_case() {
	program=$1
	name_file=${1%.dl}.file
	[ -f "$name_file" ] || return 0
	rm -rf "$named"
	program=$named/$(printf '%b' "$(cat "$name_file")")
	case $program in
	*/)	mkdir "$named" && mkdir "$program" ;;
	*)	mkdir "$named" && cp "$1" "$program" ;;
	esac || {
		echo "run.sh: cannot make the name $name_file spells" >&2
		exit 2
	}
}

# Selected names, or every case.
if [ "$#" -gt 0 ]; then
	list=
	for name in "$@"; do
		if [ -f "$cases/$name.dl" ]; then
			list="$list
$cases/$name.dl"
		else
			echo "run.sh: no such case: $name" >&2
			exit 2
		fi
	done
else
	list=$(ls "$cases"/*.dl 2>/dev/null)
fi

while IFS= read -r dl; do
	[ -z "$dl" ] && continue
	if lost=$(missing_locale "${dl%.dl}"); then
		name=${dl%.dl}
		echo "skip ${name##*/}: locale $lost is not installed"
		skipped=$((skipped + 1))
		continue
	fi
	name_case "$dl"
	for mode in semi naive scan; do
		while IFS= read -r awkcmd; do
			[ -z "$awkcmd" ] && continue
			runs_under "${dl%.dl}" "$awkcmd" || continue
			run_case "$dl" "$awkcmd" "$mode"
		done <<AWKS_EOF
$AWKS
AWKS_EOF
	done
	while IFS= read -r awkcmd; do
		[ -z "$awkcmd" ] && continue
		runs_under "${dl%.dl}" "$awkcmd" || continue
		diff_case "$dl" "$awkcmd"
	done <<AWKS_EOF
$AWKS
AWKS_EOF
done <<LIST_EOF
$list
LIST_EOF

awk_list=$(echo "$AWKS" | tr '\n' ' ')
skip_note=
[ "$skipped" -gt 0 ] && skip_note=", $skipped case(s) skipped"
echo "ran $total check(s), $failed failure(s)$skip_note; awk: $awk_list"
if [ -n "$awks_missing" ]; then
	echo "run.sh: warning: missing:$awks_missing; the portability sweep" \
		"is incomplete" >&2
fi
[ "$failed" -eq 0 ] || exit 1
exit 0
