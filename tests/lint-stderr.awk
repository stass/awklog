# lint-stderr.awk -- make lint's check that standard error has one writer.
#
#	awk -f tests/lint-stderr.awk awklog.awk awklog
#
# In awklog.awk only stderr_line() may write to STDERR, and in the wrapper
# only to_stderr() may write to file descriptor 2.  Every other message goes
# through them, so every byte awklog puts on standard error is escaped or
# replaced, whatever file name or value the message quotes.  The check
# matches how a write is spelled, which is as much as a lint can see.
#
# It also checks a separate rule of the wrapper: getopts runs silent, with
# a leading ":" in its option string.  Without it the shell itself reports
# an unknown option, and echoes the option byte raw.

FNR == 1 {
	fn = ""
	sink = "to_stderr"
	if (FILENAME ~ /\.awk$/)
		sink = "stderr_line"
}

# A function starts at "function NAME(" in awk and at "NAME()" in sh, and
# ends at a "}" in the first column in both.
/^function [A-Za-z_]/ {
	fn = $2
	sub(/\(.*/, "", fn)
}
/^[A-Za-z_][A-Za-z_0-9]*\(\)/ {
	fn = $1
	sub(/\(.*/, "", fn)
}
/^}/ {
	fn = ""
}

/^[ \t]*#/ {
	next
}

fn != sink && writes_stderr($0) {
	print FILENAME ":" FNR ": writes to standard error outside " sink \
		"(): " $0
	bad = 1
}

/getopts[ \t]+[^:]/ {
	print FILENAME ":" FNR ": getopts without a leading \":\": " $0
	bad = 1
}

END {
	exit bad
}

# An awk redirection to STDERR or to a /dev path, bare or in parentheses,
# which a continued print may put at the start of its own line, or a sh
# redirection to file descriptor 2.
function writes_stderr(line) {
	if (line ~ /[>|][ \t(]*(STDERR|"\/dev\/)/)
		return 1
	return line ~ />&2|>[ \t]*\/dev\/(stderr|fd\/2)/
}
