# lint-stdout.awk -- make lint's check that standard output has one writer.
#
#	awk -f tests/lint-stdout.awk awklog.awk
#
# Only output_write() may print without a redirection.  Query rows and the
# relation dump reach standard output from there, once, as the last step of
# a run that got that far, so a run stopped by an error leaves standard
# output empty.  Every other print names its destination: STDERR, through
# the stderr sink.  The check matches how a write is spelled, which is as
# much as a lint can see.

# A function starts at "function NAME(" and ends at a "}" in the first
# column.
/^function [A-Za-z_]/ {
	fn = $2
	sub(/\(.*/, "", fn)
}
/^}/ {
	fn = ""
}

/^[ \t]*#/ {
	next
}

# A statement continued with a backslash is checked whole, since its
# redirection may sit on a later line.
{
	stmt = stmt $0
	if (stmt ~ /\\$/) {
		sub(/\\$/, "", stmt)
		next
	}
	if (fn != "output_write" && prints_to_stdout(stmt)) {
		print FILENAME ":" FNR ": prints to standard output outside " \
			"output_write(): " stmt
		bad = 1
	}
	stmt = ""
}

END {
	exit bad
}

# A print or printf whose statement does not end in a redirection to a
# variable or a string ("> STDERR").  String literals are blanked first, and
# only the end of the statement counts, so a ">" or "||" inside the printed
# expression is not taken for a redirection.  A print that names
# "/dev/stdout" writes to standard output whatever its redirection, so that
# name is looked for before the strings are blanked.
function prints_to_stdout(line,   names_stdout) {
	names_stdout = (line ~ /"\/dev\/stdout"/)
	gsub(/"([^"\\]|\\.)*"/, "\"\"", line)
	if (line !~ /(^|[^A-Za-z_0-9])printf?([^A-Za-z_0-9]|$)/)
		return 0
	if (names_stdout)
		return 1
	return line !~ /(>>?|(^|[^|])\|)[ \t]*([A-Za-z_][A-Za-z_0-9]*|"")[ \t]*$/
}
