# lint-decl.awk -- make lint's check that declarations cannot steer a run.
#
#	awk -f tests/lint-decl.awk awklog.awk
#
# Deleting a declaration must not change the rows a program that runs
# computes: the run computes the same rows or, where a fact names its
# columns, stops.  That holds because only the code that can refuse, and
# the one step that orders a named fact's arguments, read a declaration:
# the functions named decl_* or static_*, and tuple_add(), which stores
# every row.  Any other mention of a decl_* name outside a call fails, so a
# planner or evaluator that read a declaration could not land unnoticed.
# Outside those functions a decl_* function may be called only where the
# table in BEGIN allows it: parsing a #decl, putting each fact whose
# arguments are named in its declaration's column order once the program is
# read, which states the row the names give or stops the run, attaching the
# declarations once the program is read, checking each fact against its
# declaration and under -T requiring one, which can only refuse the fact or
# stop the run, reporting a row a distinct relation states twice, which can
# only stop the run, asking whether a relation is declared for the
# undefined-predicate warning and finding the domains declarations read
# for the unused-predicate warnings, which can only silence one, filing
# the declaration checks under their check points and running them at
# each, which can only stop the run, writing the declared relations under
# -E and the declarations themselves under -d, which only print them, and
# the -v statistics.

BEGIN {
	may_call["END", "decl_name_facts"] = 1
	may_call["END", "decl_resolve"] = 1
	may_call["load_facts", "decl_fact_fits"] = 1
	may_call["load_facts", "decl_fact_stated"] = 1
	may_call["check_unused", "decl_domain_reads"] = 1
	may_call["check_undefined", "decl_defines"] = 1
	may_call["END", "decl_plan"] = 1
	may_call["END", "decl_point"] = 1
	may_call["END", "decl_export"] = 1
	may_call["END", "decl_schema"] = 1
	may_call["evaluate", "decl_point"] = 1
	may_call["parse_statement", "decl_parse"] = 1
	may_call["print_stats", "decl_stats"] = 1
	may_call["print_stats", "decl_mark"] = 1
}

/^function [A-Za-z_]/ {
	fn = $2
	sub(/\(.*/, "", fn)
}
/^(BEGIN|END)/ {
	fn = $1
}
/^}/ {
	fn = ""
}

/^[ \t]*#/ {
	next
}

!may_read(fn) && mentions_decl($0) {
	print FILENAME ":" FNR ": reads a declaration outside the decl_ and " \
		"static_ functions and tuple_add(): " $0
	bad = 1
}

!may_read(fn) && (call = foreign_call($0)) != "" {
	print FILENAME ":" FNR ": calls " call " outside the places allowed " \
		"to: " $0
	bad = 1
}

END {
	exit bad
}

function may_read(name) {
	return name ~ /^(decl|static)_/ || name == "tuple_add"
}

# Whether line names a decl_* variable or array, as opposed to calling a
# decl_* function.
function mentions_decl(line,   rest, after) {
	rest = line
	while (match(rest, /(^|[^A-Za-z_0-9])decl_[A-Za-z_0-9]*/)) {
		after = substr(rest, RSTART + RLENGTH)
		if (after !~ /^\(/)
			return 1
		rest = after
	}
	return 0
}

# The first decl_* function line calls that fn may not call, or "".
function foreign_call(line,   rest, name) {
	rest = line
	while (match(rest, /(^|[^A-Za-z_0-9])decl_[A-Za-z_0-9]*\(/)) {
		name = substr(rest, RSTART, RLENGTH - 1)
		sub(/^[^d]*/, "", name)
		if (!((fn, name) in may_call))
			return name
		rest = substr(rest, RSTART + RLENGTH)
	}
	return ""
}
