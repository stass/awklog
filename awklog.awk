# awklog -- a tiny stratified Datalog interpreter in portable AWK.
#
# The main rule only collects source lines; everything else runs in END, as a
# pipeline: parse, load facts, check safety, stratify, evaluate, run queries.
# README.md describes the language and the design.
#
# POSIX awk only.  No gensub, asort/asorti, PROCINFO, arrays of arrays,
# switch, typeof, indirect calls, length(array), delete of a whole array, or
# regex shorthands such as \s.  Two-dimensional access is always a[x, y] with
# an explicit SUBSEP.
#
# Settings arrive in the environment as AWKLOG_* (set by the awklog wrapper);
# an explicit -v awklog_* assignment wins, so direct
#
#	LC_ALL=C awk -v awklog_query='edge(X, Y)?' -f awklog.awk graph.dl
#
# stays ergonomic.

BEGIN {
	init()
}

FNR == 1 {
	stat_files++
}

{
	source_add_line(FILENAME, FNR, $0)
}

END {
	if (dying)
		exit exit_code
	parse_all()
	decl_name_facts()
	decl_resolve()
	load_facts()
	check_program()
	stratify()
	decl_plan()
	# A fact that does not fit its declaration, or a declaration's
	# violation, like a violated constraint, stops evaluation and the
	# queries, but the run still ends normally: the dump shows the
	# relations as far as they were computed.
	complete = decl_point(-1) + fact_misfits == 0
	if (!opt_check) {
		if (complete)
			complete = evaluate()
		if (!complete || run_constraints() > 0)
			exit_code = 1
		else {
			run_queries()
			if (opt_export && !opt_dump)
				decl_export()
		}
		if (opt_dump)
			dump_relations()
		output_write()
	} else if (!complete)
		exit_code = 1
	else if (opt_schema && !opt_dump) {
		decl_schema()
		output_write()
	}
	if (opt_verbose)
		print_stats()
	exit exit_code
}

# ---------------------------------------------------------------- options ---

function init(   code, n, x, y) {
	# Belt and braces only: POSIX converts an integral value with %d and
	# consults CONVFMT just for the rest, and the language has no
	# non-integral values to reach it.  Numbers that go into tuple keys are
	# spelled explicitly by number_text() in any case.
	CONVFMT = "%.17g"
	OFMT = "%.17g"
	SUBSEP = sprintf("%c", 28)

	# The lexer classifies bytes with index() into these sets rather than
	# scanning tokens with match(), which takes no start offset and so would
	# copy the rest of the line for every token -- quadratic on a long line.
	UPPER = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
	LOWER = "abcdefghijklmnopqrstuvwxyz"
	DIGITS = "0123456789"
	WORDCH = UPPER LOWER DIGITS "_"

	STDERR = opt_str(awklog_stderr, "AWKLOG_STDERR", "/dev/stderr")

	# The bytes stderr_line() writes as they are.  Built before the locale
	# check, which reports through stderr_line(): %c of an ASCII code is
	# that byte under any locale, and index() finds a byte without
	# collating it.
	PRINTABLE = ""
	for (code = 32; code < 127; code++)
		PRINTABLE = PRINTABLE sprintf("%c", code)

	if (!locale_like_c())
		usage_error("the locale changes how awk counts or orders " \
			"text; run with LC_ALL=C")

	# How stderr_line() spells every other byte, built once the locale is
	# known to keep to bytes, so that %c of a code above 127 is one byte.
	# NUL has no entry, as sprintf("%c", 0) does not produce it on every
	# awk; the sink spells a byte missing here as \x00.
	for (code = 1; code < 256; code++)
		if (code < 32 || code > 126)
			BYTE_HEX[sprintf("%c", code)] = sprintf("\\x%02x", code)

	opt_query = opt_str(awklog_query, "AWKLOG_QUERY", "")
	opt_format = opt_str(awklog_format, "AWKLOG_FORMAT", "text")
	opt_mode = opt_str(awklog_mode, "AWKLOG_MODE", "semi")
	opt_check = opt_flag(awklog_check, "check")
	opt_quiet = opt_flag(awklog_quiet, "quiet")
	opt_sort = opt_flag(awklog_sort, "sort")
	opt_werror = opt_flag(awklog_werror, "werror")
	opt_scan = opt_flag(awklog_scan, "scan")
	opt_typed = opt_flag(awklog_typed, "typed")
	opt_export = opt_flag(awklog_export, "export")
	opt_schema = opt_flag(awklog_schema, "schema")
	opt_verbose = opt_num(awklog_verbose, "AWKLOG_VERBOSE", 0)
	# Undocumented, and deliberately absent from the wrapper: the test
	# harness sets it to have every relation printed after evaluation, so
	# that the two engines are compared over the whole model and not only
	# over what the queries happen to ask.
	# It also suppresses the queries' own rows -- see row_print() -- so
	# that what reaches stdout is the model and nothing else.  The dump
	# follows a violated constraint too, since evaluation did finish, but
	# not an error or a failed evaluation, which stop the run.
	opt_dump = opt_flag(awklog_dump, "dump")
	# Whether the queries' rows reach standard output at all.
	query_output = !opt_dump && !opt_quiet && !opt_export

	if (opt_format != "text" && opt_format != "csv" && opt_format != "tsv")
		usage_error("unknown output format: " opt_format)
	if (opt_mode != "semi" && opt_mode != "naive")
		usage_error("unknown evaluation mode: " opt_mode)
	# -d writes nothing but the schema, so an option that asks for no
	# output or a query's rows contradicts it, and so does -E, which
	# writes nothing but the export.  It evaluates nothing: past these
	# checks it is -c that also writes the schema.
	if (opt_schema && opt_export)
		usage_error("-d (schema) cannot be used with -E (export)")
	if (opt_schema && opt_quiet)
		usage_error("-d (schema) cannot be used with -n (quiet)")
	if (opt_schema && opt_query != "")
		usage_error("-d (schema) cannot be used with -q (query)")
	if (opt_schema)
		opt_check = 1
	# -E is the whole of standard output, so an option that asks for no
	# evaluation, no output or a query's rows contradicts it.  -s is
	# implied, as the export is always sorted.
	if (opt_export && opt_check)
		usage_error("-E (export) cannot be used with -c (check)")
	if (opt_export && opt_quiet)
		usage_error("-E (export) cannot be used with -n (quiet)")
	if (opt_export && opt_query != "")
		usage_error("-E (export) cannot be used with -q (query)")

	# The column separator of each format; how a column itself is spelled
	# is format_field()'s business.
	if (opt_format == "csv")
		FIELDSEP = ","
	else if (opt_format == "tsv")
		FIELDSEP = "\t"
	else
		FIELDSEP = " "

	# Arithmetic is exact on integers up to 2^53 - 1 in magnitude; see
	# int_exact().
	INT_EXACT_MAX = 9007199254740991

	# Every table that grows with the data is charged one cell per entry
	# (see grow()), so that a program holding more than memory allows
	# stops with a diagnostic instead of exhausting the host.  A cell of a
	# narrow tuple takes from about 450 bytes (mawk) to about 1 KB (gawk),
	# so the default stops such a run at about 2 GB under the hungriest
	# awk; wider tuples cost more per cell.
	CELL_LIMIT_DEFAULT = 2097152
	CELL_LIMIT_MAX = 4294967296
	CELL_LIMIT = opt_count(awklog_cells, "AWKLOG_CELLS", "-L",
		CELL_LIMIT_MAX, CELL_LIMIT_DEFAULT)
	# Strings are stored inside cells, and nothing else bounds a cell's
	# bytes, so they get a budget of their own that grows with the cell
	# limit.  A byte charged costs up to about two in memory (BWK awk
	# keeps a value in the key and again on its own), so 256 of them cost
	# about what a cell does under that awk, and less under the others.
	# The maximum keeps the budget an exact integer.
	BYTES_PER_CELL = 256
	BYTE_LIMIT = BYTES_PER_CELL * CELL_LIMIT
	# A join whose bindings are never stored grows no table, so only a
	# count of the candidate tuples it examines can stop it.  Off unless
	# asked for: a portable engine cannot read a clock, and how many steps
	# a program deserves is the caller's call.
	STEP_LIMIT = opt_count(awklog_steps, "AWKLOG_STEPS", "-S",
		INT_EXACT_MAX, 0)
	# 0 means no limit.  The counts are compared against these instead, so
	# that the test on every charge is one comparison; no count reaches
	# 2^53.
	CELL_STOP = CELL_LIMIT > 0 ? CELL_LIMIT : INT_EXACT_MAX
	BYTE_STOP = CELL_LIMIT > 0 ? BYTE_LIMIT : INT_EXACT_MAX
	STEP_STOP = STEP_LIMIT > 0 ? STEP_LIMIT : INT_EXACT_MAX

	# An expression is parsed by recursion, once per parenthesis and
	# unary minus, so its nesting is bounded before any awk's own stack
	# is.  Its length is bounded because it is evaluated once per binding,
	# and the step limit counts tuples examined, not the work done for
	# each.
	EXPR_DEPTH_LIMIT = 32
	EXPR_STEP_LIMIT = 128
	# The join recurses once per body literal, and the safety check is
	# quadratic in their number, so a statement's length is bounded too.
	STATEMENT_LITERAL_LIMIT = 256
	# A text function does work in proportion to its strings, which the
	# step limit does not count, and builds its result in memory before
	# the byte limit can charge it, so a recursion that doubles a string
	# would exhaust the host within a few dozen steps without this bound.
	TEXT_LIMIT = 65536

	# The functions a call may name, with their number of arguments; cat
	# takes any number from one.
	FUNCTION_VARIADIC = -1
	FUNCTION_ARITY["cat"] = FUNCTION_VARIADIC
	FUNCTION_ARITY["length"] = 1
	FUNCTION_ARITY["upper"] = 1
	FUNCTION_ARITY["lower"] = 1
	FUNCTION_ARITY["substr"] = 3
	FUNCTION_ARITY["index"] = 2
	FUNCTION_ARITY["min"] = 2
	FUNCTION_ARITY["max"] = 2
	FUNCTION_ARITY["hex"] = 2
	FUNCTION_ARITY["oct"] = 2
	FUNCTION_ARITY["symbol"] = 1
	FUNCTION_ARITY["is_symbol"] = 1
	FUNCTION_ARITY["integer"] = 1
	FUNCTION_ARITY["is_integer"] = 1
	FUNCTION_ARITY["band"] = 2
	FUNCTION_ARITY["bor"] = 2
	FUNCTION_ARITY["bxor"] = 2
	FUNCTION_ARITY["shl"] = 2
	FUNCTION_ARITY["shr"] = 2
	FUNCTION_ARITY["matches"] = 2
	# The calls that cannot fail over a plain term, which the planner runs
	# with the tests that cannot fail (see operand_total()).
	TOTAL_CALL["is_symbol"] = 1
	TOTAL_CALL["is_integer"] = 1
	TOTAL_CALL["matches"] = 1
	# The widest field hex and oct pad to: the digits of a 64-bit word,
	# 16 and 22, which cover the 14 and 18 that INT_EXACT_MAX takes; cat
	# builds a wider one.
	HEX_WIDTH_MAX = 16
	OCT_WIDTH_MAX = 22
	# An integer literal may name its base with a lowercase prefix.
	# RADIX_BASE maps the prefix to the base, RADIX_NAME the base to the
	# word a diagnostic calls its digits, and a digit's value is its
	# position in RADIX_DIGITS less one, so the same string spells hex and
	# oct results.  A literal may also write a hexadecimal digit in
	# uppercase, found in HEX_UPPER at its value less nine.  RADIX_UPPER
	# maps a prefix written in uppercase, which is refused, to the
	# lowercase one its diagnostic names.
	RADIX_BASE["0b"] = 2
	RADIX_BASE["0o"] = 8
	RADIX_BASE["0x"] = 16
	RADIX_NAME[2] = "a binary"
	RADIX_NAME[8] = "an octal"
	RADIX_NAME[16] = "a hexadecimal"
	RADIX_DIGITS = "0123456789abcdef"
	HEX_UPPER = "ABCDEF"
	RADIX_UPPER["0B"] = "0b"
	RADIX_UPPER["0O"] = "0o"
	RADIX_UPPER["0X"] = "0x"
	# A shift moves bits by up to the 53 an exact integer has, so shr can
	# clear all of them.  POW2[n] is 2^n, built by doubling so that no
	# awk's ^ is involved; POW2[53] is one past INT_EXACT_MAX and is only
	# ever a multiplier or a divisor.
	SHIFT_MAX = 53
	POW2[0] = 1
	for (n = 1; n <= SHIFT_MAX; n++)
		POW2[n] = 2 * POW2[n - 1]
	# NIBBLE_AND[x, y] is the AND of two hexadecimal digits, which
	# bits_and() combines a digit at a time.  The AND of two numbers is
	# twice the AND of their halves, plus 1 when both are odd; the halves
	# of x and y come earlier in this order, except for 0 and 0, which is
	# set first.
	NIBBLE_AND[0, 0] = 0
	for (x = 0; x < 16; x++)
		for (y = 0; y < 16; y++)
			NIBBLE_AND[x, y] = \
			    2 * NIBBLE_AND[int(x / 2), int(y / 2)] + \
			    (x - 2 * int(x / 2)) * (y - 2 * int(y / 2))
	case_probed = 0
	# The reducers of an aggregate, with their number of arguments.  A
	# reducer's name is a word of the language only before its braces, so
	# each stays usable as a symbol and a predicate name, and min, max and
	# bor as the functions above (see lex_braces_follow()).
	REDUCER_ARGS["count"] = 0
	REDUCER_ARGS["sum"] = 1
	REDUCER_ARGS["bor"] = 1
	REDUCER_ARGS["min"] = 1
	REDUCER_ARGS["max"] = 1
	REDUCER_ARGS["join"] = 2
	# A sum keeps its total in three limbs of this base; see agg_sum_add().
	SUM_LIMB = 67108864

	src_n = 0
	stat_lines = 0
	pred_n = 0
	tuple_n = 0
	rule_n = 0
	fact_n = 0
	stated_n = 0
	query_n = 0
	constraint_n = 0
	expr_count = 0
	out_n = 0
	stat_files = 0
	stat_input_facts = 0
	stat_dup_facts = 0
	fact_misfits = 0
	stat_rules = 0
	stat_undefined = 0
	stat_unused = 0
	stat_unused_stated = 0
	stat_derived_facts = 0
	stat_rule_runs = 0
	stat_tuple_scans = 0
	stat_indexes = 0
	stat_iterations = 0
	stat_folds = 0
	stat_memo_hits = 0
	agg_n = 0
	parse_scope = 0
	cells_used = 0
	bytes_used = 0
	steps_used = 0
	charge_off = 0
	limit_at_statement(0, "")
	expr_depth = 0
	max_stratum = 0
	join_stop = 0
	fold_agg = 0
	delta_active = 0
	delta_lit = 0
	delta_pending = 0
	bucket_total = 0
	# Where join() reads a positive literal's candidates from; see
	# index_source().  A positive number is the id of an index bucket.
	SOURCE_NONE = 0
	SOURCE_WHOLE = -1
	SOURCE_DELTA = -2
	SOURCE_ROW = -3
	exit_code = 0
	dying = 0
}

# Columns, lengths and the order of text are all counted and compared in
# bytes.  The wrapper runs awk with LC_ALL=C; a direct run inherits the
# caller's locale, under which gawk counts "\303\251" (e-acute in UTF-8) as
# one character, and BWK awk and gawk --posix collate "a" before "Z" and the
# e-acute before "z".  So the awk in hand is probed instead of the
# locale's name: mawk keeps to bytes under any LC_CTYPE or LC_COLLATE, and so
# does many an awk under C.UTF-8.  Case mapping is probed apart, by
# case_map_ascii(), and only for a program that calls upper or lower.
function locale_like_c() {
	return length("\303\251") == 2 && "Z" < "a" && "\303\251" > "z"
}

# Whether toupper() and tolower() map the ASCII letters and leave every other
# byte alone, as upper() and lower() promise.  A locale can pass the probes
# above and still map a byte above 127: under a Latin-9 locale mawk and gawk
# turn the byte \351 into \311, and so does mawk under a UTF-8 one on some
# hosts.  So every byte is tried.  It costs 255 calls of each, and only a
# program that needs it pays.
function case_map_ascii(   code, c, k, up, down) {
	for (code = 1; code < 256; code++) {
		c = sprintf("%c", code)
		up = c
		down = c
		k = index(LOWER, c)
		if (k > 0)
			up = substr(UPPER, k, 1)
		k = index(UPPER, c)
		if (k > 0)
			down = substr(LOWER, k, 1)
		if (toupper(c) != up || tolower(c) != down)
			return 0
	}
	return 1
}

# An unset awk variable is "", so a -v assignment takes precedence over the
# environment only when it actually carries a value.
function opt_str(v, name, dflt) {
	if (v != "")
		return v
	if (name in ENVIRON && ENVIRON[name] != "")
		return ENVIRON[name]
	return dflt
}

function opt_num(v, name, dflt) {
	return opt_str(v, name, dflt) + 0
}

# A limit, -L or -S, is decimal digits naming 0 (no limit) to max.  The
# wrapper checks only that it is digits, since sh arithmetic cannot portably
# hold 2^53, so the range is checked here, for direct runs too.  Each max is
# an integer a double holds exactly, and rounding a longer number to a double
# never carries it down to max, so the test is exact.
function opt_count(v, name, flag, max, dflt,   s) {
	s = opt_str(v, name, dflt)
	if (s !~ /^[0-9]+$/ || s + 0 > max)
		usage_error(flag " (" tolower(name) ") takes an integer from " \
			"0 to " max ", not '" s "'")
	return s + 0
}

# An on/off switch, awklog_NAME or AWKLOG_NAME, is 0 or 1 and nothing else.
# Read as a number, any other value would be 0, and a mistyped "yes" would
# quietly turn a switch off -- -W above all, whose job is to make a run fail.
# The result is a number, so "if (opt_x)" means what it says: the string "0"
# would test true.
function opt_flag(v, name,   s) {
	s = opt_str(v, "AWKLOG_" toupper(name), "0")
	if (s != "0" && s != "1")
		usage_error("awklog_" name " / AWKLOG_" toupper(name) \
			" must be 0 or 1, not '" s "'")
	return s == "1"
}

# ------------------------------------------------------------ diagnostics ---

# Every line for standard error goes through here.  Messages quote file
# names, queries, values and unexpected bytes as they are, and a terminal
# acts on the control sequences and format characters those may hold, so
# each byte outside printable ASCII is written as \xHH and the line is
# printable by construction.  That makes it safe to display, not
# reversible: a backslash is written as it is, so "\x1b" in a name reads the
# same as an ESC byte.  Plain runs are written whole, so a long line costs
# linear time.
function stderr_line(text,   i, start, c, hex) {
	start = 1
	for (i = 1; (c = substr(text, i, 1)) != ""; i++) {
		if (index(PRINTABLE, c))
			continue
		hex = "\\x00"
		if (c in BYTE_HEX)
			hex = BYTE_HEX[c]
		printf "%s%s", substr(text, start, i - start), hex > STDERR
		start = i + 1
	}
	printf "%s\n", substr(text, start) > STDERR
}

# Messages carry their own classification ("syntax error: ...", "error:
# unsafe rule: ...") so that a located diagnostic reads
#
#	project.dl:14:3: syntax error: expected ')', found 'c'
#
# All stages run in END, so exit here terminates immediately; the dying flag
# covers the one caller in BEGIN, where exit would otherwise fall into END.
function die(where, msg) {
	if (where != "")
		stderr_line(where ": " msg)
	else
		stderr_line("awklog: " msg)
	close(STDERR)
	exit_code = 1
	dying = 1
	exit 1
}

function usage_error(msg) {
	stderr_line("awklog: " msg)
	close(STDERR)
	exit_code = 2
	dying = 1
	exit 2
}

# Every warning comes through here, so -W is one test: the warning becomes
# an error, and like any error it ends the run at once.  The message keeps
# its text and changes only its classification.
function warn(where, msg) {
	if (opt_werror)
		die(where, "error: " msg)
	if (where != "")
		stderr_line(where ": warning: " msg)
	else
		stderr_line("awklog: warning: " msg)
}

function note(msg) {
	stderr_line("awklog: " msg)
}

# How a token is named in a diagnostic.
# Punctuation carries no text and is named by its kind, which is its spelling.
function token_desc(kind, text) {
	if (kind == "EOF")
		return "end of input"
	if (kind == "STR")
		return "a string literal"
	return "'" (text != "" ? text : kind) "'"
}

# Whole-array delete is not POSIX, so every array is emptied through here.
function array_clear(a, k) {
	for (k in a)
		delete a[k]
}

# --------------------------------------------------------------- sources ---

# Input lines are kept with their origin so that the lexer's (line, column)
# cursor yields file:line:col diagnostics with no offset mapping table.
function source_add_line(file, fnr, text) {
	# Standard input reaches awk under three spellings: BWK awk leaves
	# FILENAME empty, mawk and gawk set it to "-", and an explicit
	# /dev/stdin operand names the same stream a third way.  All three get
	# one label, so a diagnostic reads the same whichever awk is running.
	if (file == "" || file == "-" || file == "/dev/stdin")
		file = "<stdin>"
	src_n++
	src_file[src_n] = file
	src_fnr[src_n] = fnr
	src_text[src_n] = text
}

function source_where(i, col) {
	if (i < 1 || i > src_n)
		return "awklog"
	if (col > 0)
		return src_file[i] ":" src_fnr[i] ":" col
	return src_file[i] ":" src_fnr[i]
}

# Lines i <= j come from one file when no file starts after line i and by
# line j.  The names cannot tell, since one file may be given twice; but FNR
# starts again at 1 in each file, so a file starting between them leaves
# src_fnr[j] - src_fnr[i] short of j - i.
function source_same_file(i, j) {
	return src_fnr[j] - src_fnr[i] == j - i
}

# Query text from -q becomes ordinary source lines, so it lexes with the same
# cursor and reports the same file:line:col diagnostics.  Several -q queries
# arrive joined by newlines and so become several lines of "<query>".
function source_add_query(text,   parts, i, n, start) {
	start = src_n + 1
	n = split(text, parts, "\n")
	for (i = 1; i <= n; i++)
		source_add_line("<query>", i, parts[i])
	return start
}

# ----------------------------------------------------------------- lexer ---
#
# The cursor is (lex_i, lex_col): an index into src_text[] and a 1-based
# column.  Keeping the lines separate instead of concatenating them into one
# buffer gives every token a file:line:col for free; statements still span
# lines because the scanner walks through line ends transparently.
#
# Token kinds are IDENT, VAR, ANON, INT, STR, not, EOF, the directive #decl
# and the punctuation spelled as itself ("(", ")", "{", "}", ",", ".", "?",
# ":-", "::", ":", "..", "=", "!=", "<", "<=", ">", ">=", "+", "-", "*", "/"),
# so a diagnostic can name a token without a translation table.  mod is an
# IDENT, an operator only where the expression parser expects one.

function lex_start(i) {
	lex_i = i
	lex_col = 1
	lex_end_ln = 0
	lex_end_col = 0
	have_peek = 0
	tok_kind = ""
	tok_text = ""
	tok_ln = i
	tok_col = 1
}

# The scanner always fills the lookahead slot pk_*, and lex_next() moves that
# slot into tok_*; one token of pushback is enough for the whole grammar, and
# keeping the two slots apart saves saving and restoring the current token
# around every peek.
function lex_next() {
	if (!have_peek)
		lex_scan()
	have_peek = 0
	tok_kind = pk_kind
	tok_text = pk_text
	tok_ln = pk_ln
	tok_col = pk_col
	return tok_kind
}

function lex_peek() {
	if (!have_peek) {
		lex_scan()
		have_peek = 1
	}
	return pk_kind
}

# The kind of the token after the lookahead, with its text in pk2_text, for
# the places the grammar needs two: whether a statement begins with a label,
# "name ::", whether a literal that begins with a name is an atom or an
# operand, "foo = X" or "n mod 2", whether a name in an expression is a
# call, and whether a head's first argument is named, "column :".  The
# scanner is a function of the cursor alone, so it runs ahead and the
# cursor and the lookahead slot are put back afterwards.  A lexical error
# in that second token stops the run here rather than in the parser a step
# later, with the same message, since the parser scans that token next
# either way.
function lex_peek2(   kind2) {
	lex_save()
	kind2 = lex_scan()
	pk2_text = pk_text
	lex_restore()
	return kind2
}

# The kind of the token after the group that closes once depth more closers
# than openers have been read, the token's text left in pk_text.  The scan
# stops at a token no group can hold, so an unclosed group never runs past
# its statement; then, and on a lexical error, the answer is "".  The scan
# may cross tokens the parser has not reached, so its caller sets lex_quiet:
# the parser then reports its own first error, which may come earlier.
function lex_skip_group(opener, closer, depth,   kind) {
	for (;;) {
		kind = lex_scan()
		if (lex_bad)
			return ""
		if (kind == opener) {
			depth++
		} else if (kind == closer) {
			if (--depth == 0) {
				kind = lex_scan()
				return lex_bad ? "" : kind
			}
		} else if (kind == "." || kind == "?" || kind == ":-" ||
		    kind == "::" || kind == "EOF") {
			return ""
		}
	}
}

# The kind of the token after the parenthesized group the lookahead stands
# in, with its text in pk2_text: a literal that begins with a function's name
# and "(" is a call when an operator or a comparator follows the closing
# parenthesis, and an atom otherwise.  depth is how many parentheses are open
# once the lookahead is counted: 0 when the lookahead is the name before the
# group.
function lex_after_group(depth,   kind2) {
	lex_save()
	lex_quiet = 1
	lex_bad = 0
	kind2 = lex_skip_group("(", ")", depth)
	pk2_text = (kind2 == "") ? "" : pk_text
	lex_quiet = 0
	lex_restore()
	return kind2
}

# Whether an aggregate's braces follow: after the lookahead, a reducer's name
# (var_first 0), or after the lookahead variable, "=" and a reducer's name
# (var_first 1), comes "{", or a parenthesized group and then "{".  The
# braces are what tell "M = min(X) { ... }", an aggregate, from
# "M = min(A, B)", a call of the text function.  A lexical error answers no.
# When the braces follow, lb_after is the kind of the token after the "}",
# and lb_text its text, which tell "N = count { ... }" from
# "N = count { ... } + 1".
function lex_braces_follow(var_first,   kind2, name, found) {
	lex_save()
	lex_quiet = 1
	lex_bad = 0
	kind2 = pk_kind
	name = pk_text
	if (var_first) {
		kind2 = ""
		if (lex_scan() == "=" && !lex_bad) {
			kind2 = lex_scan()
			name = pk_text
		}
	}
	if (kind2 == "IDENT" && (name in REDUCER_ARGS) && !lex_bad) {
		kind2 = lex_scan()
		if (kind2 == "(")
			kind2 = lex_skip_group("(", ")", 1)
	} else {
		kind2 = ""
	}
	found = kind2 == "{" && !lex_bad
	lb_after = found ? lex_skip_group("{", "}", 1) : ""
	lb_text = pk_text
	lex_quiet = 0
	lex_restore()
	return found
}

# The cursor and the lookahead slot, copied aside for a scan ahead.  There is
# one copy, so scans ahead never nest.
function lex_save() {
	lex_peek()
	ls_i = lex_i
	ls_col = lex_col
	ls_end_ln = lex_end_ln
	ls_end_col = lex_end_col
	ls_kind = pk_kind
	ls_text = pk_text
	ls_ln = pk_ln
	ls_pcol = pk_col
}

function lex_restore() {
	lex_i = ls_i
	lex_col = ls_col
	lex_end_ln = ls_end_ln
	lex_end_col = ls_end_col
	pk_kind = ls_kind
	pk_text = ls_text
	pk_ln = ls_ln
	pk_col = ls_pcol
}

# Whitespace and %-comments are skipped between tokens, so a % inside a string
# literal is safe by construction.
function lex_skip_space(   c) {
	while (lex_i <= src_n) {
		# substr() past the end of a line returns "", which is how the
		# scanner detects end of line.
		c = substr(src_text[lex_i], lex_col, 1)
		if (c == "" || c == "%") {
			# Remember where the source ran out, so that the EOF token
			# still carries a location for "unexpected end of input".
			# A comment runs to the end of the line, so step over it
			# first: pointing the caret inside it would be misleading.
			if (c == "%")
				lex_col = length(src_text[lex_i]) + 1
			lex_end_ln = lex_i
			lex_end_col = lex_col
			lex_i++
			lex_col = 1
		} else if (c == " " || c == "\t" || c == "\r") {
			lex_col++
		} else {
			return
		}
	}
}

function lex_scan(   line, c, span, two) {
	lex_skip_space()
	pk_ln = lex_i
	pk_col = lex_col
	pk_text = ""
	if (lex_i > src_n) {
		pk_ln = lex_end_ln
		pk_col = lex_end_col
		return pk_kind = "EOF"
	}
	line = src_text[lex_i]
	c = substr(line, lex_col, 1)

	if (c == "\"")
		return lex_strings(line)

	if (c == "#")
		return lex_directive(line)

	if (index(WORDCH, c) > 0 && index(DIGITS, c) == 0) {
		span = lex_span(line, lex_col, WORDCH)
		# Names are written by hand, so one longer than any string a
		# function may compute is a damaged input rather than data.
		# A string literal is not capped: a fact may carry a long text.
		if (span > TEXT_LIMIT)
			lex_error(lex_i, lex_col, "word longer than " \
				TEXT_LIMIT " bytes")
		pk_text = substr(line, lex_col, span)
		lex_col += span
		return pk_kind = lex_word_kind(pk_text)
	}

	# An integer is decimal digits, or a base prefix and digits of that
	# base.  A "-" is a token of its own, which the parser takes for a
	# sign or for subtraction by where it stands.
	if (index(DIGITS, c) > 0) {
		two = substr(line, lex_col, 2)
		if (two in RADIX_BASE)
			return lex_radix(line, two)
		# Read on as decimal, "0X1F" would fail at the word "X1F" with
		# whatever the parser expected there.  No program is lost by
		# refusing it: of all words only mod may directly follow an
		# integer, and no prefix letter begins it.
		if (two in RADIX_UPPER)
			lex_error(lex_i, lex_col, "integer prefix '" two \
				"' must be lowercase: '" RADIX_UPPER[two] "'")
		span = lex_span(line, lex_col, DIGITS)
		pk_text = substr(line, lex_col, span)
		lex_col += span
		return pk_kind = "INT"
	}

	# Two-byte tokens first, so that "<=" is not read as "<" then "=", nor
	# ":-" as ":" then "-", nor ".." as two statement ends.
	two = substr(line, lex_col, 2)
	if (two == ":-" || two == "::" || two == "!=" || two == "<=" ||
	    two == ">=" || two == "..") {
		lex_col += 2
		return pk_kind = two
	}
	if (index("(){},.?:=<>+-*/", c) > 0) {
		lex_col++
		return pk_kind = c
	}
	if (c == "!")
		lex_error(lex_i, lex_col, "expected '!='")
	lex_error(lex_i, lex_col, "unexpected character '" c "'")
}

# A literal with a base prefix runs to the end of its word, and every byte
# after the prefix must be a digit of the base.  Stopping at the first byte
# that is not would make "0o8" the tokens "0o" and "8", whose parse error
# points at neither; taking the word reports the byte that is wrong.  The
# text stays as written, so a diagnostic quotes the literal as the program
# spells it.  Under lex_quiet the token is still consumed and returned.
function lex_radix(line, prefix,   span, base) {
	span = 2 + lex_span(line, lex_col + 2, WORDCH)
	pk_text = substr(line, lex_col, span)
	if (radix_value(pk_text) < 0) {
		base = RADIX_BASE[prefix]
		if (radix_at > span)
			lex_error(lex_i, lex_col, "expected " RADIX_NAME[base] \
				" digit after '" prefix "'")
		else
			lex_error(lex_i, lex_col + radix_at - 1, "'" \
				substr(pk_text, radix_at, 1) "' is not " \
				RADIX_NAME[base] " digit")
	}
	lex_col += span
	return pk_kind = "INT"
}

# A directive is "#" directly followed by a name, scanned as one token so that
# "#decl" cannot be taken for a predicate called decl.
function lex_directive(line,   span, name) {
	span = lex_span(line, lex_col + 1, WORDCH)
	if (span == 0)
		lex_error(lex_i, lex_col, "unexpected character '#'")
	name = substr(line, lex_col, span + 1)
	if (name != "#decl")
		lex_error(lex_i, lex_col, "unknown directive '" name "'")
	pk_text = name
	lex_col += span + 1
	return pk_kind = name
}

# Number of consecutive bytes of set starting at col.
function lex_span(line, col, set,   n, c) {
	n = 0
	for (;;) {
		c = substr(line, col + n, 1)
		if (c == "" || index(set, c) == 0)
			break
		n++
	}
	return n
}

function lex_word_kind(w,   kind) {
	kind = word_kind(w)
	if (kind == "")
		lex_error(pk_ln, pk_col, "'" w "' is not a valid name: " \
			"predicates and symbols begin with a lowercase letter, " \
			"variables with an uppercase one")
	return kind
}

# The token kind of the name w, or "" when no name is spelled that way.  The
# lexer and symbol() both ask it, so one rule says which strings spell a
# symbol, the IDENTs.  The lexer scans a word that starts with a digit
# itself, and integer() reads one through spelled_value().
function word_kind(w,   c) {
	# Tested apart because the awks disagree on index(s, "").
	if (w == "")
		return ""
	# The lexer passes a whole WORDCH run; symbol() may pass any bytes.
	if (lex_span(w, 1, WORDCH) != byte_count(w))
		return ""
	if (w == "not")
		return "not"
	if (w == "_")
		return "ANON"
	c = substr(w, 1, 1)
	if (index(UPPER, c) > 0)
		return "VAR"
	if (index(LOWER, c) > 0)
		return "IDENT"
	return ""
}

# The value of w, a base prefix of RADIX_BASE and digits of that base: -1 when
# no digit follows the prefix or a byte is no digit of the base, with the
# byte's position in radix_at (one past the prefix when it is alone); 2^53,
# which int_exact() refuses, when the value passes the exact range; else the
# value.  A bad byte wins over the range, so a long run with a stray letter at
# its end is no spelling at all.  The digits are converted here and never by
# the awk, which reads "0x1f" + 0 as 31 or as 0 depending on the awk.  Each
# step is tested before it is taken: while x <= top, x * base + d stays below
# 2^53 and is exact, and once x > top the value is 2^53 or more whatever
# follows, so no value is rounded before it is judged.
function radix_value(w,   base, top, n, k, c, d, x) {
	base = RADIX_BASE[substr(w, 1, 2)]
	top = int(INT_EXACT_MAX / base)
	n = byte_count(w)
	if (n < 3) {
		radix_at = 3
		return -1
	}
	x = 0
	for (k = 3; k <= n; k++) {
		c = substr(w, k, 1)
		d = index(RADIX_DIGITS, c) - 1
		# Not tolower(): what it maps depends on the locale, which
		# case_map_ascii() probes only for a program that calls upper
		# or lower.
		if (d < 0 && index(HEX_UPPER, c) > 0)
			d = index(HEX_UPPER, c) + 9
		if (d < 0 || d >= base) {
			radix_at = k
			return -1
		}
		if (x > top)
			x = INT_EXACT_MAX + 1
		else
			x = x * base + d
	}
	return x
}

# The magnitude of an integer token the lexer has read.  Decimal digits keep
# the awk's own conversion, which every awk does alike and which a digit loop
# would make markedly slower on a file of integer facts.
function literal_value(t,   prefix) {
	prefix = substr(t, 1, 2)
	if (prefix in RADIX_BASE)
		return radix_value(t)
	return t + 0
}

# The magnitude the string t spells for integer(): an integer literal as the
# lexer reads it, with a "-" directly before it or not, valued as
# literal_value() values it; -1 when t spells none.
function spelled_value(t,   prefix) {
	if (substr(t, 1, 1) == "-")
		t = substr(t, 2)
	prefix = substr(t, 1, 2)
	if (!(prefix in RADIX_BASE) &&
	    (t == "" || lex_span(t, 1, DIGITS) != byte_count(t)))
		return -1
	return literal_value(t)
}

# String literals with only space, line ends and comments between them are
# one STR token, their values joined with nothing between, so a long text can
# be written over several lines.  The token stands at its first part; an
# error inside a later part is reported at that part.  Skipping the space
# after the last part is harmless, since the next scan would skip it anyway
# and leave the same end-of-input location.  Under lex_quiet an error in a
# part returns, so the loop stops on lex_bad instead of reading on; lex_bad
# is only tested there, since a scan ahead leaves it set behind.  Parts join
# only within one file: a statement may run on into the next file, but a
# string that ends one file and a string that starts the next are two
# tokens.
function lex_strings(line,   out, first) {
	first = lex_i
	lex_string(line)
	out = pk_text
	while (!(lex_quiet && lex_bad)) {
		lex_skip_space()
		if (lex_i > src_n || !source_same_file(first, lex_i))
			break
		line = src_text[lex_i]
		if (substr(line, lex_col, 1) != "\"")
			break
		lex_string(line)
		out = out pk_text
	}
	pk_text = out
	return pk_kind = "STR"
}

# String literals do not span lines; the escapes are \\ \" \n \t \r and no
# others.  Every byte of a literal is read through lex_string_byte().
function lex_string(line,   col, start, c, esc, out) {
	start = lex_col
	col = lex_col + 1
	out = ""
	for (;;) {
		c = lex_string_byte(line, col)
		if (c == "") {
			lex_error(lex_i, start, "unterminated string literal")
			break
		}
		if (c == "\"") {
			col++
			break
		}
		if (c == "\\") {
			col++
			c = lex_string_byte(line, col)
			if (c == "") {
				lex_error(lex_i, start, "unterminated string literal")
				break
			}
			# The two tables are parallel: \\ \" n t r -> \ " NL TAB CR.
			esc = index("\\\"ntr", c)
			if (esc == 0)
				# col is on the escaped character; point at the backslash.
				lex_error(lex_i, col - 1, "unknown escape '\\" c "' in string literal")
			out = out substr("\\\"\n\t\r", esc, 1)
			col++
			continue
		}
		out = out c
		col++
	}
	lex_col = col
	pk_text = out
	return pk_kind = "STR"
}

# The byte of a string literal at col, or "" past the end of the line.  Every
# byte of a string value comes from a literal, a name or an integer's digits,
# since a function only copies, cuts or maps the case of the bytes it is
# given, so refusing control bytes here keeps ESC sequences and the like
# out of every value and so out of every output that writes one.  The test
# is by comparison, since no literal spelling of NUL is portable, and so it
# also refuses a NUL on mawk and gawk, which keep one in a line (BWK awk
# ends the line there instead).  Tab and carriage return may stand raw, as
# they may be escaped; a raw newline cannot occur, since a literal ends with
# its line.
function lex_string_byte(line, col,   c) {
	c = substr(line, col, 1)
	if ((c < " " && c != "" && c != "\t" && c != "\r") || c == "\177")
		lex_error(lex_i, col, "control byte '" c "' in string literal")
	return c
}

# A scan ahead sets lex_quiet, and then an error only marks lex_bad and
# returns, so each caller must still leave its loop on the bad input.
function lex_error(ln, col, msg) {
	if (lex_quiet) {
		lex_bad = 1
		return
	}
	die(source_where(ln, col), "syntax error: " msg)
}

# -------------------------------------------------------- symbols, values ---

function predicate_get(name, arity,   key) {
	key = name SUBSEP arity
	if (key in pred_id)
		return pred_id[key]
	pred_n++
	pred_id[key] = pred_n
	pred_name[pred_n] = name
	pred_arity[pred_n] = arity
	# Seeded because every relation scan reads it and reading an absent
	# element would create it anyway.  pred_first_fact and pred_has_rule are
	# deliberately left absent instead: seeding them would make
	# (p in pred_has_rule) true for every predicate, and that test is how
	# the checker and the delta loop ask whether a predicate is defined.
	pred_tuple_count[pred_n] = 0
	return pred_n
}

function predicate_label(p) {
	return pred_name[p] "/" pred_arity[p]
}

# Constants carry a type tag -- s: symbol, q: string, n: number -- so that
# foo, "foo" and 42 are three distinct values under equality and inside tuple
# keys.  The engine only ever compares and stores encoded values; decoding
# happens on output.
function value_encode(kind, text) {
	if (kind == "n")
		return "n:" number_text(text + 0)
	return kind ":" value_escape(text)
}

# Tuple keys join encoded values with SUBSEP, so a SUBSEP (or the escape
# character itself) inside a string constant could otherwise forge another
# tuple's key; escaping here makes key construction injective.  The lexer
# keeps SUBSEP out of strings, so no program reaches the SUBSEP escape now;
# it stays as deliberate defense in depth.
function value_escape(s,   out, c, i) {
	if (index(s, "\\") == 0 && index(s, SUBSEP) == 0)
		return s
	out = ""
	for (i = 1; ; i++) {
		c = substr(s, i, 1)
		if (c == "")
			break
		if (c == "\\")
			out = out "\\\\"
		else if (c == SUBSEP)
			out = out "\\S"
		else
			out = out c
	}
	return out
}

# The encoded spelling of a number is built explicitly rather than left to the
# host's number->string rule.  Every integer the engine holds lies within
# +/-(2^53 - 1), where %d is exact on every awk.
function number_text(v) {
	return sprintf("%d", v)
}

# Whether arithmetic may take or yield the number x.  Every integer of
# magnitude at most 2^53 - 1 is a double, and IEEE arithmetic rounds an exact
# result beyond that to at least 2^53, so testing a computed result against
# this bound catches every inexact one; testing against 2^53 would accept
# 2^53 + 1, which rounds to 2^53.
function int_exact(x) {
	return x >= -INT_EXACT_MAX && x <= INT_EXACT_MAX
}

# How a diagnostic names an encoded value together with its type.
function value_noun(v,   kind, text) {
	kind = substr(v, 1, 1)
	text = value_decode(substr(v, 3))
	if (kind == "s")
		return "symbol " text
	if (kind == "q")
		return "string " text_quote(text)
	return "integer " text
}

# ----------------------------------------------------------- tuple store ---
#
# A tuple is one ground row of a relation, with an integer id.  Rows are
# interned under
#
#	predicate-id SUBSEP encoded-arg-1 SUBSEP ... SUBSEP encoded-arg-n
#
# so re-deriving a row is one hash lookup and set semantics fall out of the
# array.  That key is injective only because value_encode() escapes
# SUBSEP and the backslash inside constants: otherwise the two rows
#
#	p("x" SUBSEP "q:y", "z")	p("x", "y" SUBSEP "q:z")
#
# would spell the same key and the second would vanish as a duplicate.
#
# Arguments arrive in an array rather than one packed string because a caller
# usually has them in separate places already (head terms here, bindings in the
# evaluator), and packing them twice would cost a scan per candidate row.

function tuple_key(p, n, argv,   key, k) {
	key = p
	for (k = 1; k <= n; k++)
		key = key SUBSEP argv[k]
	return key
}

# Interns argv[1..n] as a row of predicate p and returns its tuple id.  Whether
# the row was new is reported through the global tuple_added, since an awk
# function returns one scalar.  This is the only place a row is stored, so it
# is also where a new row joins every index built on its relation.  A new row
# is charged once, through grow() on its key, which spells every value it
# holds; the other arrays hold the same row again under its id.
#
# r is the rule that derived the row, or -f for fact f that stated it (see
# statement_where()).  A new derived row of a declared relation must conform
# to its declaration first, and a refusal ends the run at its rule; a stated
# row needs no check here, since load_facts() stores only the facts that
# fit.  Only a new row is checked, since a row already stored was checked
# when it was stored.  So the check runs once per derived row, whichever
# engine derives it and however often, and its work, one test per column,
# is a fixed share of the row that grow() charges below; it is not charged
# again.
function tuple_add(p, n, argv, r,   key, t, k, j, why) {
	key = tuple_key(p, n, argv)
	if (key in tuple_exists) {
		tuple_added = 0
		return tuple_exists[key]
	}
	if (r > 0 && (p in decl_of)) {
		why = decl_misfit(decl_of[p], n, argv)
		if (why != "")
			die(statement_where(r), "error: " why)
	}
	tuple_n++
	t = tuple_n
	grow(tuple_exists, key, t)
	tuple_pred[t] = p
	for (k = 1; k <= n; k++)
		tuple_arg[t, k] = argv[k]
	pred_tuple_count[p]++
	pred_tuple[p, pred_tuple_count[p]] = t
	if (p in index_n)
		for (j = 1; j <= index_n[p]; j++)
			index_add(p, index_mask[p, j], t)
	tuple_added = 1
	return t
}

# ---------------------------------------------------------------- limits ---
#
# The tables that grow with the data are charged here: the tuple store, the
# keys of the indexes negations and domains look values up in, the results of
# aggregates and the values a join aggregate holds to sort, the rows a query
# or constraint has seen and keeps, and the lines held for standard output.
# Nothing is refunded when a table is cleared, so the counts only rise and a
# limit is crossed at one point.
#
# The relation dump is a test hook and is not charged at all, neither its
# lines nor the comparisons of its sort (charge_off), so that it adds
# nothing to what a run uses.
#
# Deltas, and the rows an index lists, are not charged.  Each such entry is
# the id of a stored, charged row, and which indexes a run builds depends on
# its plans, which differ between the engines and under -I; charging them
# would make a run's cells depend on how it was evaluated.  Only an index a
# negation or domain looks values up in is charged, by its keys
# (lookup_index()), and that index every engine builds.  An index holds about
# one entry per row of its relation, and the indexes a relation gets come
# from the program text, so what goes uncharged is a bounded multiple of
# what is charged.

# Stores value under key in table, charging a new key one cell and the bytes
# of key and value.
function grow(table, key, value) {
	if (!(key in table))
		charge(1, length(key value))
	table[key] = value
}

function charge(cells, bytes) {
	if (charge_off)
		return
	cells_used += cells
	bytes_used += bytes
	if (cells_used > CELL_STOP)
		limit_die("more than " CELL_LIMIT " cells", "-L")
	if (bytes_used > BYTE_STOP)
		limit_die("more than " BYTE_LIMIT " bytes of strings", "-L")
}

# One step against the step limit: a candidate tuple a join examines, or a
# comparison a sort makes.
function step_take() {
	if (charge_off)
		return
	if (++steps_used > STEP_STOP)
		limit_die("more than " STEP_LIMIT " evaluation steps", "-S")
}

# A crossing is reported at what the run was doing, which the stages record
# as they go: a fact being loaded, a constraint or query being run, or a
# stratum.  A cell crossing in a stratum is reported at the stratum's first
# rule and by its number: both are fixed by the program text, and a stratum
# ends with the same cells under both engines, so a cell limit is crossed in
# the same stratum whichever engine runs.  A step crossing is reported at the
# rule whose join was running instead, since step counts differ between the
# engines anyway.  Loading facts only stores what the program states, and
# checking declarations only counts what the relations hold, so a crossing
# in either says nothing about termination; a check's crossing is located
# at the declaration being checked.
function limit_die(what, flag,   where) {
	where = limit_where
	if (flag == "-S" && step_rule > 0)
		where = statement_where(step_rule)
	die(where, "error: " what limit_tail flag)
}

# Records what the run is doing, for limit_die(): where a crossing is
# reported, and the rest of its message after what was crossed, which ends
# by naming what needs the larger limit.  eval_rule() narrows the place of a
# step crossing to its rule in step_rule, a rule id because a rule runs too
# often to spell out its place each time.
function limit_at(where, tail) {
	limit_where = where
	limit_tail = tail
	step_rule = 0
}

# The same at statement r (-f for fact f, 0 for none) of the program being
# evaluated; context says which part of it, such as the stratum.
function limit_at_statement(r, context) {
	limit_at(r != 0 ? statement_where(r) : "",
	    context "; the program may not terminate or needs ")
}

# ---------------------------------------------------------------- parser ---
#
# Recursive descent with one token of lookahead, and a second only to see
# whether a statement starts with a label.  Rules, queries and constraints
# all become rules: a query is a rule whose synthetic head carries its named
# variables in order of first appearance, and a constraint is a query whose
# rows are violations.  A fact is parsed as a rule too, then kept as a row's
# key alone (fact_store()).
# Parsed objects are integer ids into flat arrays -- rule_*[r],
# rule_lit_*[r, i], term_*[r, i, k] -- rather than ASTs encoded as strings.
#
# The head of a fact or rule is parsed as body literal 1 and moved by
# rule_promote_head(), because no amount of lookahead at the first literal
# tells "head :- body" from "literal, literal?".

function parse_all(   start) {
	# Query text is appended to the same array below, so the input-file
	# line count has to be taken before that.
	stat_lines = src_n
	lex_start(1)
	parse_program(0)
	if (opt_query != "") {
		start = source_add_query(opt_query)
		lex_start(start)
		parse_program(1)
	}
}

function parse_program(query_only) {
	while (lex_peek() != "EOF")
		parse_statement(query_only)
}

function parse_statement(query_only,   r, fact) {
	if (lex_peek() == "#decl") {
		decl_parse(query_only)
		return
	}
	r = rule_new(pk_ln, pk_col)
	parse_label(r)
	fact = 0
	if (lex_peek() == ":-")
		parse_constraint(r)
	else
		fact = parse_headed(r)
	if (rule_label[r] != "" && !rule_is_constraint[r])
		die(source_where(rule_line[r], rule_col[r]),
			"syntax error: a label names a constraint")
	if (query_only && (!rule_is_query[r] || rule_is_constraint[r]))
		die(source_where(rule_line[r], rule_col[r]),
			"error: only queries may be given with -q")
	if (rule_label[r] != "") {
		if (rule_label[r] in label_rule)
			die(source_where(rule_line[r], rule_col[r]),
				"error: label " rule_label[r] " is used twice")
		label_rule[rule_label[r]] = r
	}
	# What the statement defines is recorded once it is known to be one
	# this caller accepts: -q rejects a fact or a rule only after parsing
	# the whole thing, and marking its predicate as defined on the way
	# through would silence an undefined warning that belongs elsewhere.
	if (fact)
		fact_store(r, fact == 2)
	else if (!rule_is_query[r]) {
		pred_has_rule[rule_head_pred[r]] = 1
		stat_rules++
	}
	if (fact == 2)
		parse_block(r)
}

# block := fact-head "{" fact* "}"   -- the head, fact r, is already stored.
#
# A block is only spelling: each fact inside states the row it would state
# written out, the head's first argument put before its own, and keeps its
# own place for diagnostics.  The id travels to parse_atom() through
# block_open, block_kind and block_val; fact r's slot is reused by the next
# statement, so they are copied first.  A block ends at its "}", so only
# facts may stand inside.  A statement that its first tokens show is no
# fact, a #decl, a ":-" or a label, is refused before it is parsed; any
# other is refused by parse_headed() once its first literal is read.
function parse_block(r,   s) {
	block_open = 1
	block_kind = rule_head_kind[r, 1]
	block_val = rule_head_val[r, 1]
	for (;;) {
		if (lex_peek() == "}") {
			lex_next()
			break
		}
		if (pk_kind == "EOF")
			die(source_where(pk_ln, pk_col), "syntax error: expected " \
				"a fact or '}', found " token_desc(pk_kind, pk_text))
		if (pk_kind == "#decl" || pk_kind == ":-" ||
		    (pk_kind == "IDENT" && lex_peek2() == "::"))
			block_not_fact(pk_ln, pk_col)
		s = rule_new(pk_ln, pk_col)
		parse_headed(s)
		fact_store(s, 0)
	}
	block_open = 0
}

function block_not_fact(ln, col) {
	die(source_where(ln, col), "syntax error: a block holds only facts")
}

# label := name "::"
#
# A label names a constraint, so that its violations carry a name that stays
# the same when edits move the statement.  Labels have a namespace of their
# own: one may equal a predicate name, but no two constraints share one.
# The label is parsed before what follows it is known, so the caller checks
# it once the statement is: it refuses one on anything but a constraint, and
# only then one that another constraint already has.
function parse_label(r) {
	if (lex_peek() == "not" && lex_peek2() == "::")
		die(source_where(pk_ln, pk_col), "syntax error: 'not' is " \
			"a reserved word and cannot be a label")
	if (lex_peek() != "IDENT" || lex_peek2() != "::")
		return
	rule_label[r] = pk_text
	lex_next()
	lex_next()
}

# A statement that starts with a literal: a fact, a rule or a query, told
# apart by what follows the first literal.  Returns 1 for a fact, which the
# caller moves out of the rule's slot, and 2 for a fact followed by "{",
# which heads a block (parse_block()).  Inside a block only a fact may
# stand, so the other statements are refused there once their first literal
# is read.
#
# A head's arguments may be expressions and folds (parse_head_term()), which
# head_assign() moves into the body.  The folds take the positions after the
# head's own, 2 to n, so then the body begins after them.  A fact holds terms
# only: it states a row as written, and every check of a fact reads it so.
#
# A head's arguments may be named (parse_arg_name()); only a fact may keep
# them, since only a fact states a row its declaration can put in order.
function parse_headed(r,   k, n) {
	parse_head = 1
	head_expr_k = 0
	head_named = 0
	n = parse_literal(r, 1)
	parse_head = 0
	k = lex_peek()
	if (block_open && (k == ":-" || k == "," || k == "?"))
		block_not_fact(rule_line[r], rule_col[r])
	if (block_open && k == "{")
		die(source_where(rule_line[r], rule_col[r]),
			"syntax error: blocks do not nest")
	if (head_named && (k == ":-" || k == "," || k == "?"))
		die(source_where(head_named_line, head_named_col),
			"syntax error: named arguments stand only in a fact")
	if (k == ":-") {
		lex_next()
		if (rule_lit_kind[r, 1] != 1)
			die(source_where(rule_line[r], rule_col[r]),
				"syntax error: a rule head must be a positive atom")
		rule_promote_head(r)
		rule_body_n[r] = parse_body(r, n > 1 ? n : 0)
		expect(".", "'.'")
		head_assign(r, n)
	} else if (k == "." || k == "{") {
		lex_next()
		if (rule_lit_kind[r, 1] != 1)
			die(source_where(rule_line[r], rule_col[r]),
				"syntax error: a fact must be a positive atom")
		if (head_expr_k > 0)
			die(source_where(head_term_line[head_expr_k],
				head_term_col[head_expr_k]),
				"syntax error: a fact's arguments are terms; a " \
				"computed value needs a rule with a body")
		rule_promote_head(r)
		if (k == ".")
			return 1
		if (rule_head_arity[r] == 0)
			die(source_where(rule_line[r], rule_col[r]),
				"syntax error: a block's head needs an argument " \
				"to share")
		return 2
	} else if (k == "," || k == "?") {
		if (head_expr_k > 0)
			die(source_where(head_term_line[head_expr_k],
				head_term_col[head_expr_k]),
				"syntax error: an atom's arguments are terms")
		while (lex_peek() == ",") {
			lex_next()
			n = parse_literal(r, n + 1)
		}
		rule_body_n[r] = n
		expect("?", "'?'")
		rule_is_query[r] = 1
		rule_query_head(r)
		query_n++
		query_rule[query_n] = r
	} else if (block_open) {
		die(source_where(pk_ln, pk_col), "syntax error: expected '.', " \
			"found " token_desc(pk_kind, pk_text))
	} else {
		die(source_where(pk_ln, pk_col), "syntax error: expected ':-', '.' " \
			"or '?', found " token_desc(pk_kind, pk_text))
	}
	return 0
}

# constraint := [label] ":-" body "."
#
# A rule with no head is an integrity constraint: its body must never hold,
# and each row that satisfies it is a violation.  It is parsed as a query --
# rule_is_query is set, and the synthetic head carries its named variables --
# because that is what it is: a body run against the finished relations,
# whose rows are reported instead of printed.  Everything that takes a query
# to define nothing (the dependency graph, the strata, the unused-predicate
# check) takes a constraint the same way without knowing about it, and its
# body literals count as uses, as a query's do.
function parse_constraint(r) {
	lex_next()
	rule_body_n[r] = parse_body(r, 0)
	expect(".", "'.'")
	rule_is_query[r] = 1
	rule_is_constraint[r] = 1
	rule_query_head(r)
	constraint_n++
	constraint_rule[constraint_n] = r
}

# body := literal ("," literal)*   -- into the positions after n of rule
# r; returns the last position, the literals of groups included.
function parse_body(r, n) {
	for (;;) {
		n = parse_literal(r, n + 1)
		if (lex_peek() != ",")
			break
		lex_next()
	}
	return n
}

# Refuses literal n of a statement past the limit, at the literal, before it
# is parsed.  The literals inside an aggregate's braces count too.
function statement_room(n) {
	if (n <= STATEMENT_LITERAL_LIMIT)
		return
	lex_peek()
	die(source_where(pk_ln, pk_col), "syntax error: statement longer " \
		"than " STATEMENT_LITERAL_LIMIT " literals")
}

function rule_new(ln, col,   r) {
	rule_n++
	r = rule_n
	rule_line[r] = ln
	rule_col[r] = col
	rule_head_pred[r] = 0
	rule_head_arity[r] = 0
	rule_body_n[r] = 0
	rule_var_n[r] = 0
	rule_is_query[r] = 0
	rule_is_constraint[r] = 0
	rule_fallible_n[r] = 0
	rule_hidden_n[r] = 0
	rule_label[r] = ""
	return r
}

function rule_promote_head(r,   k, n) {
	rule_head_pred[r] = rule_lit_pred[r, 1]
	n = rule_lit_arity[r, 1]
	rule_head_arity[r] = n
	for (k = 1; k <= n; k++) {
		rule_head_kind[r, k] = term_kind[r, 1, k]
		rule_head_val[r, k] = term_val[r, 1, k]
	}
}

# Each head argument that is not a term -- an expression, or a fold, which
# its parse left as the fold's hidden result -- becomes a hidden variable,
# assigned by an "=" at the end of the body: "n(L + 1) :- l(L)." runs as
# "n(V) :- l(L), L + 1 = V.", which a user could write.  The expression
# stands on the left so that a variable a safety error names is one the
# user wrote.  When the head held a fold (n > 1), position 1, the head's
# own, is free and takes the first "=".
function head_assign(r, n,   k, j, s) {
	for (k = 1; k <= rule_head_arity[r]; k++) {
		if (rule_head_kind[r, k] != 5 && !(rule_head_kind[r, k] == 1 &&
		    var_is_hidden(r, rule_head_val[r, k])))
			continue
		if (n > 1) {
			j = 1
			n = 1
		} else {
			j = ++rule_body_n[r]
			statement_room(j)
		}
		s = var_hidden(r)
		lit_scope[r, j] = 0
		lit_head[r, j] = 1
		rule_lit_kind[r, j] = 3
		rule_lit_pred[r, j] = 0
		rule_lit_op[r, j] = "="
		rule_lit_arity[r, j] = 2
		rule_lit_line[r, j] = head_term_line[k]
		rule_lit_col[r, j] = head_term_col[k]
		term_kind[r, j, 1] = rule_head_kind[r, k]
		term_val[r, j, 1] = rule_head_val[r, k]
		term_kind[r, j, 2] = 1
		term_val[r, j, 2] = s
		rule_head_kind[r, k] = 1
		rule_head_val[r, k] = s
		if (!operand_total(r, j, 1)) {
			lit_fallible[r, j] = 1
			rule_fallible_n[r]++
		}
	}
}

# A fact is kept as one record, the key of the row it states and where it
# stands, rather than as a rule: a program may state far more facts than it
# has rules, and the dozens of entries a rule spreads over its arrays would
# cost many times the row itself.  Its slot is handed back for the next
# statement, which overwrites everything the fact wrote there; a ground atom
# writes nothing into the arrays a rule tests with "in".  So a fact must be
# ground here, where its variables are still known by name.
#
# The first fact of each predicate is noted too, in order, for the
# diagnostics that point at where a relation is first stated:
# pred_first_fact[p] is that fact, pred_rules_before[p] counts the rules
# before it, and stated_pred[1..stated_n] lists the predicates by it.
#
# A fact whose arguments are named is stored in the order written, its
# predicate taking the arity written, and its names are kept as
# fact_names[f], joined by SUBSEP; named_fact[1..named_fact_n] lists those
# facts in source order.  Its declaration may come later in the program, so
# decl_name_facts() puts the row in column order once every statement is
# read.  Inside a block the first name is empty, the block's id standing
# there; a named fact that heads a block (block_head) is listed in
# named_block_head[f], since its first name must be the first column's.
function fact_store(r, block_head,   p, n, k, name, argv) {
	p = rule_head_pred[r]
	n = rule_head_arity[r]
	for (k = 1; k <= n; k++) {
		if (rule_head_kind[r, k] == 1) {
			name = rule_var_name[r, rule_head_val[r, k]]
			if (name == "")
				name = "_"
			die(source_where(rule_line[r], rule_col[r]),
				"error: a fact must be ground: " \
				predicate_label(p) " contains variable '" name "'")
		}
		argv[k] = rule_head_val[r, k]
	}
	fact_n++
	fact_key[fact_n] = tuple_key(p, n, argv)
	fact_line[fact_n] = rule_line[r]
	fact_col[fact_n] = rule_col[r]
	if (head_named) {
		name = head_arg_name[1]
		for (k = 2; k <= n; k++)
			name = name SUBSEP head_arg_name[k]
		fact_names[fact_n] = name
		named_fact[++named_fact_n] = fact_n
		if (block_head)
			named_block_head[fact_n] = 1
	}
	rule_n--
	if (!(p in pred_first_fact)) {
		pred_first_fact[p] = fact_n
		pred_rules_before[p] = rule_n
		stated_pred[++stated_n] = p
	}
}

# Where statement r stands: rule r, or fact -r for a negative r.  Facts are
# not rules, so the stages that may be handling either pass a fact this way.
function statement_where(r) {
	if (r < 0)
		return source_where(fact_line[-r], fact_col[-r])
	return source_where(rule_line[r], rule_col[r])
}

# A query's columns are its named variables in order of first appearance;
# anonymous variables, and those that occur only inside an aggregate's
# braces, are never projected.  The head predicate stays 0: a query emits
# rows, it does not populate a relation.
function rule_query_head(r,   s, n) {
	n = 0
	for (s = 1; s <= rule_var_n[r]; s++) {
		if (rule_var_name[r, s] == "" || !((r, s) in slot_outer) ||
		    var_is_hidden(r, s))
			continue
		n++
		rule_head_kind[r, n] = 1
		rule_head_val[r, n] = s
	}
	rule_head_arity[r] = n
}

# literal := atom | "not" atom | comparison | aggregate
#
# Into position i of rule r, in the scope being parsed: 0 for the body
# itself, or the aggregate whose braces hold the literal (parse_scope).
# Returns the last position used, parse_free, which is past i when the
# literal holds an aggregate, whose group's literals follow it.
#
# An IDENT in literal position starts an atom unless a comparison or an
# arithmetic operator follows it, in which case it is a bare symbol operand
# ("foo = X"), or follows the parenthesized group after a function's name, in
# which case it is a call ("length(S) > 3").  So length(a, 4) is an atom,
# and a fact may still use a function's name as its predicate.
function parse_literal(r, i,   k) {
	statement_room(i)
	lit_scope[r, i] = parse_scope
	parse_free = i
	k = lex_peek()
	if (k == "VAR" && lex_braces_follow(1) && !comparator_p(lb_after) &&
	    !operator_p(lb_after, lb_text))
		return parse_aggregate(r, i)
	if (k == "ANON" && lex_braces_follow(1))
		die(source_where(pk_ln, pk_col), "syntax error: an " \
			"aggregate's result must be a named variable, not _")
	if (k == "not") {
		lex_next()
		expect("IDENT", "a predicate name")
		rule_lit_kind[r, i] = 2
		parse_atom(r, i, tok_text, tok_ln, tok_col)
		atom_check_not_call(r, i)
		return i
	}
	if (k == "IDENT" && !operand_follows()) {
		lex_next()
		rule_lit_kind[r, i] = 1
		parse_atom(r, i, tok_text, tok_ln, tok_col)
		atom_check_not_call(r, i)
		return parse_free
	}
	if (k == "IDENT" || k == "VAR" || k == "ANON" || k == "INT" ||
	    k == "STR" || k == "-" || k == "(") {
		parse_comparison(r, i)
		return parse_free
	}
	die(source_where(pk_ln, pk_col),
		"syntax error: expected a literal, found " token_desc(pk_kind, pk_text))
}

# aggregate := variable "=" fold
# fold := reducer [ "(" args ")" ] "{" group "}"
#
# Literal i holds the result variable as its one term and names aggregate
# a, whose group's literals take positions i + 1 to agg_last[a] in scope a.
# The reducer's variable is parsed in scope a too: it belongs to the group.
# An aggregate is fallible, so it runs in the tail of its body (see
# check_rule_safety()), after every binding it reads is complete.
function parse_aggregate(r, i,   s, ln, col) {
	if (parse_scope != 0)
		aggregate_misplaced(pk_ln, pk_col)
	lex_next()
	ln = tok_ln
	col = tok_col
	s = var_slot(r, tok_text)
	lex_next()
	return parse_fold(r, i, s, ln, col)
}

# The fold the lookahead begins, into literal i with result slot s, written
# at (ln, col); returns the last position of its group.
function parse_fold(r, i, s, ln, col,   a, last) {
	rule_lit_line[r, i] = ln
	rule_lit_col[r, i] = col
	rule_lit_kind[r, i] = 4
	rule_lit_pred[r, i] = 0
	rule_lit_arity[r, i] = 1
	term_kind[r, i, 1] = 1
	term_val[r, i, 1] = s
	lex_next()
	a = ++agg_n
	lit_agg[r, i] = a
	agg_lit[a] = i
	agg_fn[a] = tok_text
	parse_scope = a
	parse_reducer_args(r, a, tok_ln, tok_col)
	expect("{", "'{'")
	last = parse_group(r, i)
	expect("}", "'}'")
	parse_scope = 0
	agg_last[a] = last
	lit_fallible[r, i] = 1
	rule_fallible_n[r]++
	return last
}

# A fold inside an expression, or alone in a head, is moved out to a literal
# of its own after those parsed so far, which assigns a hidden variable that
# the expression reads in its place: "N = count { p(X) } + 1" runs as
# "H = count { p(X) }, N = H + 1".  The group's comparisons parse operands
# of their own, so expression e and its nesting depth are kept from them.
function parse_fold_operand(r, e,   s, ln, col, depth, j) {
	if (parse_scope != 0)
		aggregate_misplaced(pk_ln, pk_col)
	ln = pk_ln
	col = pk_col
	s = var_hidden(r)
	depth = expr_depth
	if (expr_count < e)
		expr_count = e
	j = parse_free + 1
	statement_room(j)
	lit_scope[r, j] = 0
	lit_fold[r, j] = 1
	parse_free = parse_fold(r, j, s, ln, col)
	expr_depth = depth
	expr_emit(e, "v", s, ln, col)
}

# The reducer's arguments: none for count, "(X)" for sum, bor, min and max,
# and "(X, separator)" for join.  They are read as terms and counted first,
# so that a wrong number of them is reported as such, whatever they are.
function parse_reducer_args(r, a, ln, col,   argc, kind, val, aln, acol) {
	agg_var[a] = 0
	agg_sep[a] = ""
	argc = 0
	if (lex_peek() == "(") {
		lex_next()
		while (lex_peek() != ")") {
			argc++
			aln[argc] = pk_ln
			acol[argc] = pk_col
			parse_term(r)
			kind[argc] = pt_kind
			val[argc] = pt_val
			if (lex_peek() != ",")
				break
			lex_next()
		}
		expect(")", "')'")
	}
	arity_check(agg_fn[a], argc, REDUCER_ARGS[agg_fn[a]], ln, col)
	if (argc >= 1) {
		if (kind[1] != 1 || rule_var_name[r, val[1]] == "")
			die(source_where(aln[1], acol[1]), "syntax error: " \
				agg_fn[a] " takes a named variable")
		agg_var[a] = val[1]
	}
	if (argc == 2) {
		if (kind[2] != 3)
			die(source_where(aln[2], acol[2]), "syntax error: " \
				"the separator of join is a string")
		agg_sep[a] = value_text(val[2])
	}
}

# group := literal ("," literal)*   -- after position i; returns the last
# position.
function parse_group(r, i,   j) {
	j = i
	for (;;) {
		j = parse_literal(r, j + 1)
		if (lex_peek() != ",")
			return j
		lex_next()
	}
}

# A reducer with its braces inside another aggregate's braces.
function aggregate_misplaced(ln, col) {
	die(source_where(ln, col), "syntax error: an aggregate may " \
		"not stand inside another one's braces")
}

# Whether the name in the lookahead begins an operand rather than an atom: a
# fold, or a name a comparator or an operator follows.  Only a function's
# name pays for the scan past its group, not every fact.
function operand_follows(   k2) {
	if ((pk_text in REDUCER_ARGS) && lex_braces_follow(0))
		return 1
	k2 = lex_peek2()
	if (k2 == "(" && (pk_text in FUNCTION_ARITY))
		k2 = lex_after_group(0)
	return comparator_p(k2) || operator_p(k2, pk2_text)
}

# An atom followed by a comparator or an operator was meant as a call: of a
# function that does not exist, or, after "not", in a comparison, which
# "not" cannot take.
function atom_check_not_call(r, i,   k) {
	k = lex_peek()
	if (!comparator_p(k) && !operator_p(k, pk_text))
		return
	atom_not_call(r, i, pred_name[rule_lit_pred[r, i]],
		rule_lit_line[r, i], rule_lit_col[r, i])
}

function atom_not_call(r, i, name, ln, col) {
	if (rule_lit_kind[r, i] == 2)
		die(source_where(ln, col),
			"syntax error: 'not' applies to an atom, not to a " \
			"comparison")
	die(source_where(ln, col), "syntax error: unknown function '" name "'")
}

# atom := IDENT [ "(" [term ("," term)*] ")" ]   -- the name is already read.
# The caller has set rule_lit_kind, which the mask depends on.
#
# The atom that may be a head may name its arguments, "column: term": a
# name followed by ":" before the first argument says so, and then every
# argument must be named.  Otherwise none may be, so a ":" after a later
# argument mixes the two kinds.  Only the first argument is looked at
# twice, so a positional fact pays for one token's lookahead at most.
#
# Inside a block the head's first argument is the block's id, already in
# place before the arguments written, and it has no name.
function parse_atom(r, i, name, ln, col,   argc, k, mask, head) {
	argc = 0
	head = i == 1 && parse_head
	if (head && block_open) {
		argc = 1
		term_kind[r, 1, 1] = block_kind
		term_val[r, 1, 1] = block_val
		head_arg_name[1] = ""
	}
	if (lex_peek() == "(") {
		lex_next()
		if (lex_peek() == ")") {
			lex_next()
		} else {
			if (head && (pk_kind == "IDENT" || pk_kind == "VAR")) {
				k = lex_peek2()
				if (k == ":" || k == ":-") {
					head_named = 1
					head_named_line = pk_ln
					head_named_col = pk_col
					head_named_stamp++
				}
			}
			for (;;) {
				argc++
				if (head) {
					if (head_named)
						parse_arg_name(name, argc)
					parse_head_term(r, argc)
					if (!head_named && lex_peek() == ":")
						die(source_where(head_term_line[argc],
							head_term_col[argc]), "syntax " \
							"error: " name " mixes named " \
							"and positional arguments")
				} else {
					parse_atom_term(r, i, name, ln, col)
					term_kind[r, i, argc] = pt_kind
					term_val[r, i, argc] = pt_val
				}
				if (lex_peek() != ",")
					break
				lex_next()
			}
			expect(")", "')'")
		}
	}
	rule_lit_pred[r, i] = predicate_get(name, argc)
	rule_lit_arity[r, i] = argc
	rule_lit_line[r, i] = ln
	rule_lit_col[r, i] = col
	# A negation holding a _ gets a mask: one character per position, 1
	# for a position it matches and 0 for its _ (term_wild), fixed here so
	# that no binding recomputes it.  Every other atom, facts included,
	# gets none, and a negation without one is a plain row lookup.
	if (!((r, i) in rule_lit_kind) || rule_lit_kind[r, i] != 2)
		return
	mask = ""
	for (k = 1; k <= argc; k++)
		mask = mask (term_wild(r, i, k) ? "0" : "1")
	if (index(mask, "0"))
		rule_lit_mask[r, i] = mask
}

# Argument k of the atom that may be a head, which may be any operand.  Where
# the first one that is not a term stands is kept, for head_assign() and for
# the error when the atom turns out to be a fact or to begin a query.
function parse_head_term(r, k) {
	lex_peek()
	head_term_line[k] = pk_ln
	head_term_col[k] = pk_col
	parse_operand(r, 1, k)
	if (head_expr_k == 0 && (term_kind[r, 1, k] == 5 ||
	    (term_kind[r, 1, k] == 1 && var_is_hidden(r, term_val[r, 1, k]))))
		head_expr_k = k
}

# "column :" before argument k of a head whose arguments are named, pred
# being the atom's name.  The name goes to head_arg_name[k], for
# fact_store(); head_name_seen marks the names this head has given, by the
# stamp parse_atom() gives each named head, so a repeat costs one lookup.
#
# The lexer reads ":-" as the rule's neck wherever it stands, so "width:-4"
# is a name and a neck; the error says how to write what was meant.
function parse_arg_name(pred, k,   ln, col, name) {
	lex_peek()
	ln = pk_ln
	col = pk_col
	if (pk_kind == "IDENT" || pk_kind == "VAR") {
		lex_next()
		name = tok_text
		if (lex_peek() == ":-")
			die(source_where(pk_ln, pk_col), "syntax error: write " \
				"': -' with a space; ':-' begins a rule's body")
	}
	if (pk_kind != ":")
		die(source_where(ln, col), "syntax error: " pred " mixes " \
			"named and positional arguments")
	lex_next()
	if ((name in head_name_seen) && head_name_seen[name] == head_named_stamp)
		die(source_where(ln, col), "error: " pred ": column " name \
			" is given twice")
	head_name_seen[name] = head_named_stamp
	head_arg_name[k] = name
}

# One argument of an atom, which is a term: a parenthesis, an operator or a
# call there would make it an expression, which only an operand may be.
# When an operator or a comparator follows the atom's group, as in
# "foo(X + 1) > 2", the whole was meant as a call, and that is the error.
# The atom's own name and place come along for that message.  A ":" after
# the term was meant to name it, which only a fact may do.
function parse_atom_term(r, i, name, ln, col,   tln, tcol, k2) {
	lex_peek()
	tln = pk_ln
	tcol = pk_col
	if (pk_kind != "(") {
		parse_term(r)
		if (lex_peek() == ":")
			die(source_where(tln, tcol), "syntax error: named " \
				"arguments stand only in a fact")
		if (pk_kind != "(" && !operator_p(pk_kind, pk_text))
			return
	}
	k2 = lex_after_group(pk_kind == "(" ? 2 : 1)
	if (comparator_p(k2) || operator_p(k2, pk2_text))
		atom_not_call(r, i, name, ln, col)
	die(source_where(tln, tcol),
		"syntax error: an atom's arguments are terms")
}

# comparison := expr comparator expr
#
# Its operands go to term positions 1 and 2 of the literal.  An operand that
# is a single term is stored as that term (kinds 1 to 4), so a comparison of
# lone terms is a test that cannot fail.  Any other
# operand is kind 5, an expression, and makes the literal fallible unless
# it cannot fail either (operand_total()).
function parse_comparison(r, i,   op) {
	lex_peek()
	rule_lit_line[r, i] = pk_ln
	rule_lit_col[r, i] = pk_col
	parse_operand(r, i, 1)
	op = lex_next()
	if (!comparator_p(op))
		die(source_where(tok_ln, tok_col), "syntax error: expected a " \
			"comparison operator, found " token_desc(tok_kind, tok_text))
	parse_operand(r, i, 2)
	rule_lit_kind[r, i] = 3
	rule_lit_pred[r, i] = 0
	rule_lit_op[r, i] = op
	rule_lit_arity[r, i] = 2
	if (!operand_total(r, i, 1) || !operand_total(r, i, 2)) {
		lit_fallible[r, i] = 1
		rule_fallible_n[r]++
	}
}

# Whether operand k of comparison i cannot fail: a lone term, or a call of
# TOTAL_CALL over terms.  Such a guard then runs as soon as its terms are
# bound, like any other test that cannot fail, so is_symbol(T) = 1 protects
# a symbol(T) wherever the two are written.  An argument that is itself an
# expression may fail, and leaves the call fallible.  Every step but a
# call's pushes one value, so when all the steps before the last are terms,
# a call as the last step takes them all as its arguments.
function operand_total(r, i, k,   e, n, j) {
	if (term_kind[r, i, k] != 5)
		return 1
	e = term_val[r, i, k]
	n = expr_n[e]
	if (!(expr_op[e, n] in TOTAL_CALL))
		return 0
	for (j = 1; j < n; j++)
		if (expr_op[e, j] != "v" && expr_op[e, j] != "c")
			return 0
	return 1
}

# An expression is a postfix program over one value stack:
#
#	expr_n[e]		its number of steps
#	expr_op[e, j]		"v" push a slot's value, "c" push a constant,
#				"+" "-" "*" "/" "mod" pop two and push one,
#				"neg" negate the top, a function's name pop
#				its arguments and push its result
#	expr_arg[e, j]		the slot of "v", the encoded constant of
#				"c", a function's number of arguments
#	expr_line[e, j], expr_col[e, j]	where the step is written
#
# The parser emits the steps as it reads them, so evaluating one is a loop
# and no expression drives recursion at run time.
function parse_operand(r, i, k,   e) {
	# The steps go to the next free expression, which is kept only if
	# they hold an operator; a lone term leaves it free for the next.
	e = expr_count + 1
	expr_n[e] = 0
	expr_depth = 0
	parse_sum(r, e)
	if (expr_n[e] > 1) {
		if (expr_count < e)
			expr_count = e
		term_kind[r, i, k] = 5
		term_val[r, i, k] = e
		return
	}
	# A single term, perhaps in parentheses.  The type tag of an encoded
	# constant gives its term kind.
	if (expr_op[e, 1] == "v")
		term_kind[r, i, k] = 1
	else
		term_kind[r, i, k] = 1 + index("sqn", substr(expr_arg[e, 1], 1, 1))
	term_val[r, i, k] = expr_arg[e, 1]
}

# sum := product (("+" | "-") product)*
#
# "left" is the first step of the left operand throughout; after the first
# operator that operand is a compound result, which expr_check_term() leaves
# alone.
function parse_sum(r, e,   left, right, op, ln, col) {
	left = expr_n[e] + 1
	parse_product(r, e)
	while (lex_peek() == "+" || pk_kind == "-") {
		op = lex_next()
		ln = tok_ln
		col = tok_col
		expr_check_term(r, e, left, op)
		right = expr_n[e] + 1
		parse_product(r, e)
		expr_check_term(r, e, right, op)
		expr_emit(e, op, "", ln, col)
	}
}

# product := unary (("*" | "/" | "mod") unary)*
function parse_product(r, e,   left, right, op, ln, col) {
	left = expr_n[e] + 1
	parse_unary(r, e)
	while (operator_p(lex_peek(), pk_text) && pk_kind != "+" &&
	    pk_kind != "-") {
		lex_next()
		op = (tok_kind == "IDENT") ? "mod" : tok_kind
		ln = tok_ln
		col = tok_col
		expr_check_term(r, e, left, op)
		right = expr_n[e] + 1
		parse_unary(r, e)
		expr_check_term(r, e, right, op)
		expr_emit(e, op, "", ln, col)
	}
}

# unary := "-" unary | primary
#
# A "-" that the sign rule joins to the integer after it is that integer's
# sign, as wherever a term stands, so "X > -1" compares two lone terms; any
# other "-" here negates what follows.
function parse_unary(r, e,   ln, col, operand) {
	if (lex_peek() != "-") {
		parse_primary(r, e)
		return
	}
	lex_next()
	ln = tok_ln
	col = tok_col
	if (lex_peek() == "INT" && sign_joins(ln, col, pk_ln, pk_col)) {
		lex_next()
		term_from_token(r, "-", ln, col)
		expr_emit_term(e)
		return
	}
	operand = expr_n[e] + 1
	expr_nest(ln, col)
	parse_unary(r, e)
	expr_depth--
	expr_check_term(r, e, operand, "-")
	expr_emit(e, "neg", "", ln, col)
}

# primary := term | call | "(" sum ")"
function parse_primary(r, e) {
	if (lex_peek() == "(") {
		lex_next()
		expr_nest(tok_ln, tok_col)
		parse_sum(r, e)
		expr_depth--
		expect(")", "')'")
		return
	}
	if (pk_kind == "IDENT" && (pk_text in REDUCER_ARGS) &&
	    lex_braces_follow(0)) {
		parse_fold_operand(r, e)
		return
	}
	if (pk_kind == "IDENT" && lex_peek2() == "(") {
		parse_call(r, e)
		return
	}
	parse_term(r)
	expr_emit_term(e)
}

# call := function "(" sum ("," sum)* ")"
#
# The arguments' steps come first, then one step that pops them and pushes
# the result, so a call is evaluated in the same loop as an operator.  A call
# nests like a parenthesis toward the depth limit.
function parse_call(r, e,   name, ln, col, argc, start, pat_at, pat_ln,
    pat_col) {
	lex_next()
	name = tok_text
	ln = tok_ln
	col = tok_col
	if (!(name in FUNCTION_ARITY))
		die(source_where(ln, col),
			"syntax error: unknown function '" name "'")
	if ((name == "upper" || name == "lower") && !case_probed) {
		case_probed = 1
		if (!case_map_ascii())
			usage_error("the locale maps the case of bytes other " \
				"than ASCII letters; run with LC_ALL=C")
	}
	lex_next()
	expr_nest(ln, col)
	argc = 0
	if (lex_peek() != ")") {
		for (;;) {
			argc++
			start = expr_n[e] + 1
			if (argc == 2) {
				lex_peek()
				pat_at = start
				pat_ln = pk_ln
				pat_col = pk_col
			}
			parse_sum(r, e)
			expr_check_wild(r, e, start, "an argument of " name)
			if (lex_peek() != ",")
				break
			lex_next()
		}
	}
	expect(")", "')'")
	expr_depth--
	arity_check(name, argc, FUNCTION_ARITY[name], ln, col)
	if (name == "matches")
		pattern_arg(e, pat_at, pat_ln, pat_col)
	expr_emit(e, name, argc, ln, col)
}

# Refuses a call of a function, or a reducer, written at (ln, col) with argc
# arguments, when it takes want.
function arity_check(name, argc, want, ln, col,   takes) {
	if (argc == want || (want == FUNCTION_VARIADIC && argc > 0))
		return
	takes = want " arguments"
	if (want == 1)
		takes = "1 argument"
	if (want == FUNCTION_VARIADIC)
		takes = "1 or more arguments"
	die(source_where(ln, col), "syntax error: " name " takes " takes \
		", not " argc)
}

# One more parenthesis or unary minus, at ln:col, around what is parsed next.
# The parse recurses once per level, so the limit is checked before it
# descends.
function expr_nest(ln, col) {
	if (++expr_depth > EXPR_DEPTH_LIMIT)
		die(source_where(ln, col), "syntax error: expression nested " \
			"more than " EXPR_DEPTH_LIMIT " levels deep")
}

function expr_emit(e, op, arg, ln, col,   j) {
	j = ++expr_n[e]
	if (j > EXPR_STEP_LIMIT)
		die(source_where(ln, col), "syntax error: expression longer " \
			"than " EXPR_STEP_LIMIT " steps")
	expr_op[e, j] = op
	expr_arg[e, j] = arg
	expr_line[e, j] = ln
	expr_col[e, j] = col
}

# The term parse_term() or term_from_token() just left in pt_*.
function expr_emit_term(e) {
	if (pt_kind == 1)
		expr_emit(e, "v", pt_val, pt_ln, pt_col)
	else
		expr_emit(e, "c", pt_val, pt_ln, pt_col)
}

# An operand of op that is the single step "from" -- so a lone term -- is
# refused here when it could never be an integer arithmetic takes: a _,
# which has no value, or a symbol or a string.  A compound operand, the
# result of an operator or a call, and a variable are checked when
# evaluation reads them.
function expr_check_term(r, e, from, op,   v) {
	expr_check_wild(r, e, from, "an operand of '" op "'")
	if (expr_n[e] != from || expr_op[e, from] == "v")
		return
	v = expr_arg[e, from]
	if (substr(v, 1, 1) != "n")
		die(source_where(expr_line[e, from], expr_col[e, from]),
			"error: " value_noun(v) " cannot be an operand of '" \
			op "'")
}

# Refuses a _ as the single step "from", a lone term: it has no value, so it
# cannot stand in an expression in any role.
function expr_check_wild(r, e, from, role) {
	if (expr_n[e] == from && expr_op[e, from] == "v" &&
	    rule_var_name[r, expr_arg[e, from]] == "")
		die(source_where(expr_line[e, from], expr_col[e, from]),
			"syntax error: _ cannot be " role)
}

# Whether a "-" at (ln, col) is the sign of the token at (tln, tcol): on the
# same line with only spaces and tabs between, never a line break or a
# comment, so that a sign is always seen on the line of the digits it
# negates.
function sign_joins(ln, col, tln, tcol) {
	return tln == ln &&
		substr(src_text[ln], col + 1, tcol - col - 1) ~ /^[ \t]*$/
}

# Terms return through pt_kind/pt_val: 1 variable slot, 2 symbol, 3 string,
# 4 number, with constants already encoded, and their location through
# pt_ln/pt_col.  A "-" where a term starts is the sign of an integer.
function parse_term(r,   ln, col) {
	if (lex_next() != "-") {
		term_from_token(r, "", tok_ln, tok_col)
		return
	}
	ln = tok_ln
	col = tok_col
	if (lex_next() != "INT")
		die(source_where(tok_ln, tok_col), "syntax error: expected " \
			"an integer after '-', found " token_desc(tok_kind, tok_text))
	if (!sign_joins(ln, col, tok_ln, tok_col))
		die(source_where(ln, col), "syntax error: only spaces and tabs " \
			"may separate '-' from its digits")
	term_from_token(r, "-", ln, col)
}

# The term the current token spells, with sign ("" or "-") before an
# integer, written at (ln, col).
function term_from_token(r, sign, ln, col,   k, x) {
	k = tok_kind
	pt_ln = ln
	pt_col = col
	if (k == "VAR") {
		pt_kind = 1
		pt_val = var_slot(r, tok_text)
	} else if (k == "ANON") {
		pt_kind = 1
		pt_val = var_slot(r, "")
	} else if (k == "IDENT") {
		pt_kind = 2
		pt_val = value_encode("s", tok_text)
	} else if (k == "STR") {
		pt_kind = 3
		pt_val = value_encode("q", tok_text)
	} else if (k == "INT") {
		# Beyond this range a double no longer holds every integer, so
		# two literals could become one value, and arithmetic could not
		# take the one stored.  Refusing it here keeps every integer in
		# the store exact.  2^53, one past the bound, is itself a double,
		# so any decimal literal above the bound rounds to at least 2^53
		# and the test on the rounded value is exact; radix_value()
		# answers 2^53 for a prefixed one past it.
		x = literal_value(tok_text)
		if (!int_exact(x))
			die(source_where(ln, col), "error: integer " \
				literal_shown(sign, tok_text) " is outside the exact " \
				"range " number_text(-INT_EXACT_MAX) ".." \
				number_text(INT_EXACT_MAX) \
				"; write it as a string")
		pt_kind = 4
		pt_val = value_encode("n", sign == "-" ? -x : x)
	} else {
		die(source_where(tok_ln, tok_col),
			"syntax error: expected a term, found " token_desc(tok_kind, tok_text))
	}
}

# How a diagnostic quotes an integer literal, sign ("" or "-") and its text,
# digits with or without a base prefix.  A run of digits is not capped as a
# word is, so one longer than any text is described by the count of its
# digits, the prefix left out, rather than repeated.
function literal_shown(sign, text,   n, prefix) {
	n = byte_count(text)
	if (n <= TEXT_LIMIT)
		return sign text
	prefix = substr(text, 1, 2)
	if (prefix in RADIX_BASE)
		n -= 2
	return "of " n " digits"
}

# Each variable becomes a small integer slot, numbered in order of first
# appearance, so evaluation never looks a name up.  Every occurrence of _ gets
# a fresh nameless slot, so pair(_, _) does not force the two arguments to be
# equal.  A named variable has one slot in every scope; where it occurs is
# recorded apart, outside all braces (slot_outer) or inside the braces of
# aggregate a (slot_in_group).  A variable of a group is shared when it also
# occurs outside them, and local to the group otherwise.  Two groups may
# share the slot of a local, since folds never nest.
function var_slot(r, name,   s) {
	if (name != "" && (r, name) in rule_var_slot) {
		s = rule_var_slot[r, name]
	} else {
		rule_var_n[r]++
		s = rule_var_n[r]
		rule_var_name[r, s] = name
		if (name != "")
			rule_var_slot[r, name] = s
	}
	if (parse_scope == 0)
		slot_outer[r, s] = 1
	else
		slot_in_group[r, s, parse_scope] = 1
	return s
}

# A variable the parser makes up for a value the text computes but names
# nowhere: "_1", "_2" and so on, which no source text spells, since a name
# that begins with "_" is a lone _ or a lexical error.
function var_hidden(r) {
	return var_slot(r, "_" (++rule_hidden_n[r]))
}

function var_is_hidden(r, s) {
	return rule_var_name[r, s] ~ /^_./
}

function comparator_p(k) {
	return k == "=" || k == "!=" || k == "<" || k == "<=" || k == ">" || k == ">="
}

# An arithmetic operator after an operand.  mod is one only there, so it
# stays usable as a symbol and as a predicate name.
function operator_p(kind, text) {
	return kind == "+" || kind == "-" || kind == "*" || kind == "/" ||
		(kind == "IDENT" && text == "mod")
}

function expect(kind, what) {
	if (lex_next() != kind)
		die(source_where(tok_ln, tok_col), "syntax error: expected " what \
			", found " token_desc(tok_kind, tok_text))
}

# ---------------------------------------------------------- declarations ---
#
# A declaration names a relation's columns and gives each a type.  It adds no
# rule and no fact, and nothing that plans or evaluates reads it: the decl_*
# arrays are read only by tuple_add() and the functions named decl_* and
# static_* (make lint checks it).  Each of those can only refuse or report,
# except decl_name_facts(), which puts the arguments of a fact that names
# them in column order.  So deleting a declaration from a program that runs
# never changes the rows it computes: the run computes the same rows or,
# where a fact names its columns, stops.  Renaming or reordering a
# declaration's columns changes which row such a fact states, which is what
# naming them means.
#
#	decl_name[d], decl_arity[d], decl_by_name[name]
#	decl_where[d]		where its #decl is written
#	decl_col_name[d, k]	column k's name
#	decl_col_at[d, name]	the column of that name
#	decl_col_base[d, k]	"n", "s" or "q": the type tag its values carry
#	decl_col_ranged[d, k]	set for an interval column, which has
#	decl_col_lo[d, k], decl_col_hi[d, k]	its bounds; a plain integer
#				column takes any integer
#	decl_col_dom[d, k]	set for a column typed by a domain: the name
#				of the declared relation whose first column
#				lists its values
#	decl_col_dom_where[d, k]	where that name is written
#	decl_of[p]		the declaration of predicate p, if any
#	decl_pred[d]		the predicate of declaration d, or 0 when no
#				statement names it (an empty relation)
#	decl_const_*[i]		each constant written in a domain-typed
#				column, recorded by the static checks
#	decl_due*[s, j]		what decl_point(s) checks (decl_plan())
#	decl_mul_n[d]		its multiplicity clauses, in source order
#	decl_mul_word[d, j]	"lone", "one" or "some"
#	decl_mul_mask[d, j]	the columns after its per, as a projection mask
#	decl_mul_col[d, j]	the column of "some per c" or "one per c"
#	decl_mul_text[d, j]	the clause as messages quote it
#	decl_distinct[d]	set when its clauses include distinct, to the
#				number of multiplicity clauses before it
#	decl_stated[key]	the first fact to state the row of that key,
#				for each stated row of a distinct relation

# declaration := "#decl" name ["(" [column ("," column)*] ")"]
#	[clause ("," clause)*] "."
function decl_parse(query_only,   d, seen, clauses, what, every) {
	lex_next()
	if (query_only)
		die(source_where(tok_ln, tok_col),
			"error: only queries may be given with -q")
	decl_n++
	d = decl_n
	decl_where[d] = source_where(tok_ln, tok_col)
	expect("IDENT", "a relation name")
	if (tok_text in decl_by_name)
		die(source_where(tok_ln, tok_col),
			"error: relation " tok_text " is declared twice")
	decl_by_name[tok_text] = d
	decl_name[d] = tok_text
	decl_arity[d] = 0
	decl_mul_n[d] = 0
	# Like an atom, a declaration with no columns may leave out "()".  Then
	# the next word could also have been meant as a column, so an error
	# there names "(" among what was expected.
	what = "'('"
	if (lex_peek() == "(") {
		what = ""
		lex_next()
		while (lex_peek() != ")") {
			if (decl_arity[d] > 0)
				expect(",", "',' or ')'")
			decl_arity[d]++
			decl_parse_column(d, decl_arity[d], seen)
		}
		lex_next()
	}
	for (clauses = 0; lex_peek() != "."; clauses++) {
		if (clauses > 0) {
			expect(",", "',' or '.'")
			what = ""
		} else if (pk_kind != "IDENT")
			expect(".", (what == "" ? "" : what " or ") "'.'")
		decl_parse_clause(d, what, every)
	}
	# A lone over every column is reported only here, once every clause is
	# read, since a distinct after it decides how the message ends.
	if (("where" in every))
		die(every["where"], "error: " every["text"] " names every " \
			"column of " decl_name[d] ", so it always holds" \
			((d in decl_distinct) ? "" : \
			"; distinct reports a row stated twice"))
	lex_next()
}

# clause := ("lone" | "one" | "some") ["per" columns] | "distinct", as
# clause j of declaration d.  The words are Alloy's multiplicities: lone is
# at most one row, some at least one, one exactly one.  The columns are kept
# as a projection mask, which is also what two clauses must not share.  what,
# when not empty, is another token that was also expected here.
#
# distinct is not a multiplicity: a relation is a set, so no clause over its
# rows could see a row stated twice.  It is a flag that load_facts() reads
# through decl_fact_stated(), as the facts are stored.
#
# A lone clause over every column always holds, an error that decl_parse()
# reports once the declaration is read; every[] keeps the first such
# clause's location and text for it.
function decl_parse_clause(d, what, every,   where, j, n, text) {
	lex_next()
	where = source_where(tok_ln, tok_col)
	if (tok_kind != "IDENT" ||
	    (tok_text != "lone" && tok_text != "one" && tok_text != "some" &&
	    tok_text != "distinct"))
		die(where, "syntax error: expected " \
			(what == "" ? "" : what ", ") "lone, one, some or " \
			"distinct, found " token_desc(tok_kind, tok_text))
	if (tok_text == "distinct") {
		if ((d in decl_distinct))
			die(where, "error: distinct is given twice")
		if (lex_peek() == "IDENT" && pk_text == "per")
			die(where, "error: distinct takes no per: it is about " \
				"whole rows")
		decl_distinct[d] = decl_mul_n[d]
		return
	}
	j = ++decl_mul_n[d]
	decl_mul_word[d, j] = tok_text
	n = decl_parse_per(d, j)
	text = decl_mul_text[d, j]
	if (decl_mul_word[d, j] == "lone" && decl_arity[d] == 0)
		die(where, "error: " text ": " decl_name[d] " has no columns, " \
			"so it always holds")
	if (decl_mul_word[d, j] == "lone" && n == decl_arity[d] &&
	    !("where" in every)) {
		every["where"] = where
		every["text"] = text
	}
	if (decl_mul_word[d, j] != "lone" && n > 1)
		die(where, "error: " text ": some and one take one column")
	if (decl_mul_word[d, j] != "lone" && n == 1 &&
	    !((d, decl_mul_col[d, j]) in decl_col_dom))
		die(where, "error: " text ": column " \
			decl_col_name[d, decl_mul_col[d, j]] " is not typed by " \
			"a declared relation, so it has no values to require")
	for (n = 1; n < j; n++)
		if (decl_mul_mask[d, n] == decl_mul_mask[d, j])
			die(where, "error: " decl_mul_text[d, n] " and " text \
				" name the same columns")
}

# ["per" (name | "(" name ("," name)* ")")] after clause j of declaration d:
# sets the clause's mask, text and column, and returns how many columns it
# names.
function decl_parse_per(d, j,   n, names) {
	decl_mul_mask[d, j] = projection_mask(decl_arity[d], 0)
	decl_mul_text[d, j] = decl_mul_word[d, j]
	if (lex_peek() != "IDENT" || pk_text != "per")
		return 0
	lex_next()
	if (lex_peek() != "(") {
		names = decl_parse_per_column(d, j)
		n = 1
	} else {
		lex_next()
		names = decl_parse_per_column(d, j)
		for (n = 1; lex_peek() == ","; n++) {
			lex_next()
			names = names ", " decl_parse_per_column(d, j)
		}
		expect(")", "',' or ')'")
		names = "(" names ")"
	}
	decl_mul_text[d, j] = decl_mul_word[d, j] " per " names
	return n
}

# One column name after the per of clause j of declaration d: marks it in
# the clause's mask and returns it.
function decl_parse_per_column(d, j,   where, name, k, mask) {
	lex_next()
	where = source_where(tok_ln, tok_col)
	name = tok_text
	if (tok_kind != "IDENT" && tok_kind != "VAR")
		die(where, "syntax error: expected a column name, found " \
			token_desc(tok_kind, tok_text))
	for (k = 1; k <= decl_arity[d]; k++)
		if (decl_col_name[d, k] == name)
			break
	if (k > decl_arity[d])
		die(where, "error: " decl_name[d] " has no column " name)
	mask = decl_mul_mask[d, j]
	if (substr(mask, k, 1) == "1")
		die(where, "error: column name repeats: " name)
	decl_mul_mask[d, j] = substr(mask, 1, k - 1) "1" substr(mask, k + 1)
	decl_mul_col[d, j] = k
	return name
}

# column := name ":" type, as column k of declaration d; seen holds the
# names of the columns before it.
function decl_parse_column(d, k, seen) {
	# A column name may be capitalized, as Souffle's often are; it is only
	# a label, so a word that would lex as a variable serves as well.
	lex_next()
	if (tok_kind != "IDENT" && tok_kind != "VAR")
		die(source_where(tok_ln, tok_col), "syntax error: expected " \
			"a column name, found " token_desc(tok_kind, tok_text))
	if (tok_text in seen)
		die(source_where(tok_ln, tok_col),
			"error: column name repeats: " tok_text)
	seen[tok_text] = 1
	decl_col_name[d, k] = tok_text
	decl_col_at[d, tok_text] = k
	expect(":", "':'")
	if (lex_peek() == "-" || pk_kind == "INT") {
		decl_parse_interval(d, k)
		return
	}
	expect("IDENT", "a type")
	if (tok_text == "integer")
		decl_col_base[d, k] = "n"
	else if (tok_text == "symbol")
		decl_col_base[d, k] = "s"
	else if (tok_text == "string")
		decl_col_base[d, k] = "q"
	else {
		# A domain, which may be declared further on: its base type
		# is known once every declaration is.
		decl_col_dom[d, k] = tok_text
		decl_col_dom_where[d, k] = source_where(tok_ln, tok_col)
	}
}

# type := integer ".." integer
function decl_parse_interval(d, k,   where, lo, hi) {
	where = source_where(pk_ln, pk_col)
	lo = decl_parse_bound()
	expect("..", "'..'")
	hi = decl_parse_bound()
	if (lo > hi)
		die(where, "error: empty interval " number_text(lo) ".." \
			number_text(hi))
	decl_col_base[d, k] = "n"
	decl_col_ranged[d, k] = 1
	decl_col_lo[d, k] = lo
	decl_col_hi[d, k] = hi
}

# An interval's bound: an integer term.
function decl_parse_bound() {
	if (lex_peek() != "-" && pk_kind != "INT")
		die(source_where(pk_ln, pk_col), "syntax error: expected an " \
			"integer, found " token_desc(pk_kind, pk_text))
	parse_term(0)
	return substr(pt_val, 3) + 0
}

# Once every statement is parsed, puts the row of each fact whose arguments
# are named in the order of its declaration's columns, and checks that the
# names are those columns, each given once (parse_arg_name() refuses a
# repeat).  A relation is declared at most once whatever its arity, so the
# name alone finds the declaration.  A fact whose names do not fit stops the
# run, at the first in source order: it is a mistake in how the fact is
# written, not bad data, and its predicate has the arity written, which no
# later stage may see.  This runs before decl_resolve(), which would
# otherwise report that arity as a use of the relation.
#
# A block supplies the first column of each fact inside it, under an empty
# name, so such a fact names every column but that one.  The block's id is
# its head's first argument as written, so a named head must give the first
# column first.
function decl_name_facts(   i, f, p, d, n, j, k, names, argv, row, given,
    missing, m) {
	for (i = 1; i <= named_fact_n; i++) {
		f = named_fact[i]
		p = fact_pred(f)
		if (!(pred_name[p] in decl_by_name))
			die(statement_where(-f), "error: " pred_name[p] " has no " \
				"declaration, so its columns have no names")
		d = decl_by_name[pred_name[p]]
		n = split(fact_names[f], names, SUBSEP)
		fact_row(f, argv)
		for (j = 1; j <= n; j++) {
			if (names[j] == "") {
				row[1] = argv[j]
				given[1] = i
				continue
			}
			if (!((d, names[j]) in decl_col_at))
				die(statement_where(-f), "error: " decl_name[d] \
					" has no column " names[j] " (" \
					decl_column_list(d) ")")
			k = decl_col_at[d, names[j]]
			if (k == 1 && names[1] == "")
				die(statement_where(-f), "error: " decl_name[d] \
					": column " names[j] " is given by the block")
			row[k] = argv[j]
			given[k] = i
		}
		if ((f in named_block_head) && decl_col_at[d, names[1]] != 1)
			die(statement_where(-f), "error: " decl_name[d] ": a " \
				"block's head gives the first column, " \
				decl_col_name[d, 1] ", first")
		if (n < decl_arity[d]) {
			missing = ""
			m = 0
			for (k = 1; k <= decl_arity[d]; k++)
				if (!(k in given) || given[k] != i)
					missing = missing (m++ ? ", " : "") \
						decl_col_name[d, k]
			die(statement_where(-f), "error: " decl_name[d] ": " \
				(m > 1 ? "columns " missing " are" : \
				"column " missing " is") " not given")
		}
		fact_key[f] = tuple_key(p, n, row)
		delete fact_names[f]
		if (f in named_block_head)
			delete named_block_head[f]
	}
}

# The columns of declaration d, as a message lists them.
function decl_column_list(d,   text, k) {
	if (decl_arity[d] == 0)
		return "it has no columns"
	text = "its columns: " decl_col_name[d, 1]
	for (k = 2; k <= decl_arity[d]; k++)
		text = text ", " decl_col_name[d, k]
	return text
}

# Once every statement is parsed, gives each domain-typed column its base
# type and attaches each declaration to the predicate of its name and arity.
# A declaration whose name the program uses only at other arities would
# check nothing, which is a mistake in the one or the other; one whose name
# nothing uses describes a relation that is simply empty.
function decl_resolve(   d, k, key, p) {
	for (d = 1; d <= decl_n; d++)
		for (k = 1; k <= decl_arity[d]; k++)
			if (((d, k) in decl_col_dom))
				decl_col_base[d, k] = decl_domain_base(d, k)
	for (d = 1; d <= decl_n; d++) {
		key = decl_name[d] SUBSEP decl_arity[d]
		decl_pred[d] = 0
		if (key in pred_id) {
			decl_pred[d] = pred_id[key]
			decl_of[pred_id[key]] = d
			continue
		}
		for (p = 1; p <= pred_n; p++)
			if (pred_name[p] == decl_name[d])
				die(decl_where[d], "error: " decl_name[d] \
					" is declared with " decl_arity[d] \
					" column(s), but the program uses " \
					predicate_label(p))
	}
}

# Whether fact f, a row of predicate p, fits its declaration; one that does
# not is reported at the fact.  Under -T every relation a fact states is
# declared, whether or not rules also derive it, so every stated value is
# typed.  A relation only rules derive is a helper and needs none: its
# values come from rules over typed ones.
function decl_fact_fits(f, p, n, argv,   why) {
	if (!(p in decl_of)) {
		if (opt_typed)
			die(statement_where(-f), "error: " \
				predicate_label(p) " has no declaration, and " \
				"-T requires one")
		return 1
	}
	why = decl_misfit(decl_of[p], n, argv)
	if (why == "")
		return 1
	stderr_line(statement_where(-f) ": error: " why)
	return 0
}

# Whether fact f, a row of predicate p that fits its declaration, is the
# first statement of its row, when the declaration is distinct; a
# restatement is reported at the fact, naming the first.  Only a distinct
# relation's rows are recorded.  Like fact_key, the record is not charged
# against -L, since the statements it follows are already held.
function decl_fact_stated(f, p, n, argv,   d, first) {
	if (!(p in decl_of) || !(decl_of[p] in decl_distinct))
		return 1
	d = decl_of[p]
	if (!(fact_key[f] in decl_stated)) {
		decl_stated[fact_key[f]] = f
		return 1
	}
	first = decl_stated[fact_key[f]]
	stderr_line(statement_where(-f) ": error: " decl_name[d] ": row " \
		"stated twice, first at " statement_where(-first) \
		" (distinct): " decl_row_text(d, n, argv))
	return 0
}

# Whether predicate p has a declaration, which defines it for the
# undefined-predicate warning.
function decl_defines(p) {
	return (p in decl_of)
}

# Every relation whose rows a declaration's checks read, as the keys of
# read, so that a relation used only that way is not unused, whether rules
# derive it or facts state it.  A declaration whose relation no statement
# names checks no rows, so its domains are read only through a some or one
# clause, which reads its column's domain to find the missing values.  A
# rule constant checked against a domain reads that domain too.  Under -E
# every declared relation is read, since the export writes it.
function decl_domain_reads(read,   d, k, j, i) {
	for (d = 1; d <= decl_n; d++) {
		if (opt_export)
			decl_mark_read(read, d)
		if (decl_pred[d] != 0) {
			for (k = 1; k <= decl_arity[d]; k++)
				if (((d, k) in decl_col_dom))
					decl_mark_read(read,
					    decl_by_name[decl_col_dom[d, k]])
			continue
		}
		for (j = 1; j <= decl_mul_n[d]; j++)
			if (decl_mul_word[d, j] != "lone" &&
			    index(decl_mul_mask[d, j], "1") != 0)
				decl_mark_read(read, decl_by_name[decl_col_dom[d,
				    decl_mul_col[d, j]]])
	}
	for (i = 1; i <= decl_const_n; i++)
		decl_mark_read(read, decl_const_dom[i])
}

# Marks the relation of declaration e read, if a statement names it.
function decl_mark_read(read, e) {
	if (decl_pred[e] != 0)
		read[decl_pred[e]] = 1
}

# The base type of domain-typed column k of declaration d: that of the
# domain's first column, followed through domains.  A chain longer than
# there are declarations has gone round a cycle.
function decl_domain_base(d, k,   where, name, e, steps) {
	where = decl_col_dom_where[d, k]
	name = decl_col_dom[d, k]
	for (steps = 0; steps < decl_n; steps++) {
		if (!(name in decl_by_name))
			die(where, "error: unknown type " name ": a column holds " \
				"integer, symbol, string, an interval lo..hi or " \
				"the values of a declared relation")
		e = decl_by_name[name]
		if (decl_arity[e] == 0)
			die(where, "error: " name " has no columns, so it cannot " \
				"be a domain")
		if (!((e, 1) in decl_col_dom))
			return decl_col_base[e, 1]
		name = decl_col_dom[e, 1]
	}
	die(where, "error: domain cycle through " name)
}

# Why a row of declaration d does not fit it, quoting the row, or "" when it
# does: a value outside its column's base type or interval.
function decl_misfit(d, n, argv,   k, v, base, x, why) {
	for (k = 1; k <= n; k++) {
		v = argv[k]
		base = decl_col_base[d, k]
		why = ""
		if (substr(v, 1, 1) != base)
			why = "column " decl_col_name[d, k] " holds " \
				decl_base_noun(base) ", not the " value_noun(v)
		else if (((d, k) in decl_col_ranged)) {
			x = substr(v, 3) + 0
			if (x < decl_col_lo[d, k] || x > decl_col_hi[d, k])
				why = substr(v, 3) " is outside " \
					number_text(decl_col_lo[d, k]) ".." \
					number_text(decl_col_hi[d, k]) \
					" (column " decl_col_name[d, k] ")"
		}
		if (why != "")
			return decl_row_text(d, n, argv) ": " why
	}
	return ""
}

# A row as a fact would state it; a row without columns is the bare name.
function decl_row_text(d, n, argv,   text, k) {
	if (n == 0)
		return decl_name[d]
	text = decl_name[d] "("
	for (k = 1; k <= n; k++)
		text = text (k > 1 ? ", " : "") format_value(argv[k])
	return text ")"
}

function decl_base_noun(base) {
	if (base == "n")
		return "integers"
	if (base == "s")
		return "symbols"
	return "strings"
}

# "column name of p/n", as the static checks name a declared column.
function decl_column_noun(p, k) {
	return "column " decl_col_name[decl_of[p], k] " of " predicate_label(p)
}

# A domain-typed column holds only values of its domain's first column:
# with #decl enrolled(student: student, course: course), every course in
# enrolled is one that course/1 lists.  A multiplicity clause bounds how
# many rows a relation has for each key: with one per emp, each employee has
# exactly one.  Both read whole relations, so they wait for the
# declaration's check point, the first moment its relation and
# the domains its columns name are all complete: point -1, before stratum 0,
# for a relation without rules, else the end of its stratum.  The checks are
# thus interleaved with the strata, but read only relations no later
# stratum changes, and can only stop the run.
#
# A row outside its domain, or a key with too many rows or none, is a fact
# about the data, so, as for constraints, every violation due at a point is
# reported -- declarations in source order, then the domains and the
# clauses of each in source order, and the rows of each in the -s order,
# the same under both engines -- and then evaluation stops.  A constant the static checks found in a
# domain-typed column is a mistake in the program instead: it is looked up
# once its domain is complete, and one that is not a value of it is an
# error, or a warning where the literal is only always true or the group
# only always empty.

# Files each constant under its domain's completion point and each
# declaration with a domain-typed column or a clause under its check point,
# in source order, as decl_due_const[s, 1..decl_due_const_n[s]] and
# decl_due[s, 1..decl_due_n[s]], so that a point walks only what is due
# there.  Every count from -1 to max_stratum is set, so reading one never
# creates an entry.
function decl_plan(   s, i, d) {
	for (s = -1; s <= max_stratum; s++) {
		decl_due_const_n[s] = 0
		decl_due_n[s] = 0
	}
	for (i = 1; i <= decl_const_n; i++) {
		s = decl_relation_point(decl_const_dom[i])
		decl_due_const[s, ++decl_due_const_n[s]] = i
	}
	for (d = 1; d <= decl_n; d++)
		if (decl_has_domain(d) || decl_mul_n[d] > 0) {
			s = decl_check_point(d)
			decl_due[s, ++decl_due_n[s]] = d
		}
}

function decl_has_domain(d,   k) {
	for (k = 1; k <= decl_arity[d]; k++)
		if ((d, k) in decl_col_dom)
			return 1
	return 0
}

# Runs the checks due at point s and returns how many of them found
# violations.  The first pass over the declarations only counts, reading
# rows in storage order, and charges every table a check builds; the
# relations are complete, so that is the same under either evaluator.  It
# files each check that finds a violation, as decl_fail_*[1..decl_fail_n]:
# declarations in source order, domains before clauses.  Whether a check
# finds one does not depend on the order it reads the rows in, so only the
# filed checks run again, reading their rows sorted into the -s order, to
# report them.  The sort is most of a check's cost, and the run stops right
# after a report, so the second pass charges nothing.
function decl_point(s,   j, tail, saved) {
	tail = " while checking declarations; the checks need a larger "
	for (j = 1; j <= decl_due_const_n[s]; j++) {
		limit_at(decl_where[decl_const_dom[decl_due_const[s, j]]], tail)
		decl_constant_check(decl_due_const[s, j])
	}
	decl_fail_n = 0
	for (j = 1; j <= decl_due_n[s]; j++) {
		limit_at(decl_where[decl_due[s, j]], tail)
		decl_check(decl_due[s, j])
	}
	if (decl_fail_n == 0)
		return 0
	saved = charge_off
	charge_off = 1
	for (j = 1; j <= decl_fail_n; j++)
		decl_check_report(decl_fail_d[j], decl_fail_j[j],
		    decl_fail_part[j])
	charge_off = saved
	return decl_fail_n
}

# Counts the checks of declaration d, filing each that finds a violation:
# its domains as part "domain", and each clause j as part "lone", bounding
# the rows of each key, the values of the clause's columns, to one, and as
# part "some", requiring a row for each value of its column's domain, or
# without per a row.  A one clause is both parts, filed apart so that
# reporting runs only the side that failed.
function decl_check(d,   j) {
	if (decl_members(d, 0) > 0)
		decl_fail(d, 0, "domain")
	for (j = 1; j <= decl_mul_n[d]; j++) {
		if (decl_mul_word[d, j] != "some" && decl_lone(d, j, 0) > 0)
			decl_fail(d, j, "lone")
		if (decl_mul_word[d, j] != "lone" && decl_some(d, j, 0) > 0)
			decl_fail(d, j, "some")
	}
}

function decl_fail(d, j, part) {
	decl_fail_n++
	decl_fail_d[decl_fail_n] = d
	decl_fail_j[decl_fail_n] = j
	decl_fail_part[decl_fail_n] = part
}

# Reports the violations of part of clause j (0 for the domains) of
# declaration d, a check the counting pass filed.
function decl_check_report(d, j, part) {
	if (part == "domain")
		decl_members(d, 1)
	else if (part == "lone")
		decl_lone(d, j, 1)
	else
		decl_some(d, j, 1)
}

# The point at which declaration d's relation is complete.
function decl_relation_point(d,   p) {
	p = decl_pred[d]
	if (p in pred_has_rule)
		return stratum[p]
	return -1
}

# The latest completion point of declaration d's relation and of the
# domains its columns name.  A domain's own domains need not be complete:
# its declaration's check covers them.
function decl_check_point(d,   point, k, e) {
	point = decl_relation_point(d)
	for (k = 1; k <= decl_arity[d]; k++) {
		if (!((d, k) in decl_col_dom))
			continue
		e = decl_by_name[decl_col_dom[d, k]]
		if (decl_relation_point(e) > point)
			point = decl_relation_point(e)
	}
	return point
}

# Counts the rows of declaration d whose domain-typed columns hold a value
# outside the domain, and with report set, reports each such value, quoting
# its row.  Reporting sorts only those rows, into the -s order.
function decl_members(d, report,   p, n, i, t, k, bad) {
	if (!decl_has_domain(d))
		return 0
	p = decl_pred[d]
	if (p == 0)
		return 0
	n = 0
	for (i = 1; i <= pred_tuple_count[p]; i++) {
		t = pred_tuple[p, i]
		if (decl_row_fits(d, t))
			continue
		n++
		if (!report)
			continue
		bad[n] = t
		sort_row(n, tuple_arg, t, decl_arity[d])
	}
	if (!report || n == 0)
		return n
	rows_sort(sort_order, sort_rank, sort_key, n, decl_arity[d])
	for (i = 1; i <= n; i++) {
		t = bad[sort_order[i]]
		for (k = 1; k <= decl_arity[d]; k++)
			if (!decl_member(d, k, tuple_arg[t, k]))
				decl_report(d, decl_tuple_text(d, t) ": " \
					format_value(tuple_arg[t, k]) \
					" is not a value of " decl_col_dom[d, k] \
					" (column " decl_col_name[d, k] ")")
	}
	sort_clear()
	return n
}

# The number of rows of relation p (0 for none), sorted into the -s order
# first when sorted is set, for decl_row().
function decl_rows(p, sorted,   n, i) {
	if (p == 0)
		return 0
	n = pred_tuple_count[p]
	if (!sorted)
		return n
	for (i = 1; i <= n; i++)
		sort_row(i, tuple_arg, pred_tuple[p, i], pred_arity[p])
	rows_sort(sort_order, sort_rank, sort_key, n, pred_arity[p])
	return n
}

# The tuple of the ith row of relation p, in storage order or in the order
# decl_rows() sorted.
function decl_row(p, i, sorted) {
	return pred_tuple[p, sorted ? sort_order[i] : i]
}

# -E: each declared relation in source order, as a block in the output
# format.  The first line is a two-column row, the name and arity and then
# the number of rows; then the column names, as a header a csv or tsv reader
# takes for one; then exactly that many rows, in the -s order.  The count
# ends a block, so a reader need not scan for the blank line between
# blocks, though no row prints as one (see row_format()).  A relation
# without columns has no header, as an empty one would be a blank line; its
# count is 1 or 0 and the one line after is true or false, as a query
# without named variables prints.  A declared relation no statement names
# is empty.  The lines go through output_add(), so they count towards -L,
# and a run that stops writes none of them.
function decl_export(   d, p, n, i, k, names) {
	for (d = 1; d <= decl_n; d++) {
		limit_at(decl_where[d], " while writing the export; the " \
		    "export needs a larger ")
		if (d > 1)
			output_add("")
		p = decl_pred[d]
		if (decl_arity[d] == 0) {
			n = decl_rows(p, 0)
			decl_export_name(d, n)
			output_add(n > 0 ? "true" : "false")
			continue
		}
		n = decl_rows(p, 1)
		decl_export_name(d, n)
		for (k = 1; k <= decl_arity[d]; k++)
			names[1, k] = value_encode("s", decl_col_name[d, k])
		output_add(row_format(names, 1, decl_arity[d]))
		for (i = 1; i <= n; i++)
			output_add(row_format(tuple_arg, decl_row(p, i, 1),
			    decl_arity[d]))
		sort_clear()
	}
}

# -d: each declaration in source order as a relation line, then a line for
# each column by position and one for each clause in source order.  Every
# field is a word, an integer or an interval, so none needs quoting in any
# format; the fields are separated by a comma under -F csv and by a tab
# otherwise, so that the text a shell script reads splits the same way as
# tsv.  The lines go through output_add(), so they count towards -L.
function decl_schema(   d, j, k, sep) {
	sep = opt_format == "csv" ? "," : "\t"
	for (d = 1; d <= decl_n; d++) {
		limit_at(decl_where[d], " while writing the schema; the " \
		    "schema needs a larger ")
		output_add("relation" sep decl_name[d] sep decl_arity[d])
		for (k = 1; k <= decl_arity[d]; k++)
			output_add("column" sep decl_name[d] sep k sep \
			    decl_col_name[d, k] sep decl_schema_type(d, k) sep \
			    decl_schema_base(decl_col_base[d, k]))
		for (j = 0; j <= decl_mul_n[d]; j++) {
			if (j > 0)
				decl_schema_clause(d, j, sep)
			if ((d in decl_distinct) && decl_distinct[d] == j)
				output_add("clause" sep decl_name[d] sep \
				    "distinct")
		}
	}
}

# The type column k of declaration d is written with, as -d writes it.
function decl_schema_type(d, k) {
	if (((d, k) in decl_col_dom))
		return decl_col_dom[d, k]
	if (((d, k) in decl_col_ranged))
		return number_text(decl_col_lo[d, k]) ".." \
		    number_text(decl_col_hi[d, k])
	return decl_schema_base(decl_col_base[d, k])
}

function decl_schema_base(base) {
	if (base == "n")
		return "integer"
	if (base == "s")
		return "symbol"
	return "string"
}

# Multiplicity clause j of declaration d as a -d line: its word, then the
# columns after its per in column order.
function decl_schema_clause(d, j, sep,   line, k) {
	line = "clause" sep decl_name[d] sep decl_mul_word[d, j]
	for (k = 1; k <= decl_arity[d]; k++)
		if (substr(decl_mul_mask[d, j], k, 1) == "1")
			line = line sep decl_col_name[d, k]
	output_add(line)
}

# The first line of declaration d's -E block, for a relation of n rows.
function decl_export_name(d, n) {
	output_add(format_field(value_encode("s",
	    decl_name[d] "/" decl_arity[d])) FIELDSEP \
	    format_field(value_encode("n", n)))
}

function decl_report(d, msg) {
	stderr_line(decl_where[d] ": error: " msg)
}

# Counts the keys of clause j of declaration d held by more than one row.
# Reporting names each such key, in the order of its first row, and quotes
# its rows; it runs only for a clause the counting pass found violated,
# since it sorts the relation.  The counting pass keeps one cell per
# distinct key.
function decl_lone(d, j, report,   p, n, i, t, k, row, key, count, keys, m,
    head, rows, found) {
	p = decl_pred[d]
	n = decl_rows(p, report)
	m = 0
	found = 0
	for (i = 1; i <= n; i++) {
		t = decl_row(p, i, report)
		for (k = 1; k <= decl_arity[d]; k++)
			row[k] = tuple_arg[t, k]
		key = projection_key(p, decl_mul_mask[d, j], row)
		if (!(key in count)) {
			keys[++m] = key
			grow(count, key, 0)
		}
		if (++count[key] == 2)
			found++
	}
	if (!report || found == 0) {
		sort_clear()
		return found
	}
	for (i = 1; i <= n; i++) {
		t = decl_row(p, i, report)
		for (k = 1; k <= decl_arity[d]; k++)
			row[k] = tuple_arg[t, k]
		key = projection_key(p, decl_mul_mask[d, j], row)
		if (count[key] < 2)
			continue
		if (key in rows)
			rows[key] = rows[key] ", "
		else
			head[key] = decl_key_text(d, j, row)
		rows[key] = rows[key] decl_row_text(d, decl_arity[d], row)
	}
	for (i = 1; i <= m; i++)
		if (keys[i] in rows)
			decl_report(d, decl_name[d] ": " count[keys[i]] " rows" \
				head[keys[i]] " (" decl_mul_text[d, j] "): " \
				rows[keys[i]])
	sort_clear()
	return found
}

# " for emp=ann, year=2024": the key of clause j of declaration d in row, or
# "" for a clause without columns.
function decl_key_text(d, j, row,   text, sep, k) {
	text = ""
	sep = " for "
	for (k = 1; k <= decl_arity[d]; k++) {
		if (substr(decl_mul_mask[d, j], k, 1) != "1")
			continue
		text = text sep decl_col_name[d, k] "=" format_value(row[k])
		sep = ", "
	}
	return text
}

# Counts the values of the domain of clause j's column that no row of
# declaration d holds there, or without per, whether d has no row.
# Reporting names each missing value once, in order: sorted, a value
# repeated over several rows of the domain comes in one run.  The lookups
# go through d's index on the column, built and charged once.  A row that a
# misfit fact states is not missing: the user wrote it, and its fact has
# been reported already.
function decl_some(d, j, report,   p, k, e, n, i, v, previous, argv,
    missing) {
	p = decl_pred[d]
	if (index(decl_mul_mask[d, j], "1") == 0) {
		if (p != 0 && (pred_tuple_count[p] > 0 || (p in misfit_n)))
			return 0
		if (report)
			decl_report(d, decl_name[d] ": no row (" \
				decl_mul_text[d, j] ")")
		return 1
	}
	k = decl_mul_col[d, j]
	e = decl_pred[decl_by_name[decl_col_dom[d, k]]]
	n = decl_rows(e, report)
	missing = 0
	previous = ""
	for (i = 1; i <= n; i++) {
		v = tuple_arg[decl_row(e, i, report), 1]
		if (v == previous)
			continue
		previous = v
		argv[k] = v
		if (p != 0 && (index_has(p, decl_mul_mask[d, j], argv) ||
		    misfit_holds(p, decl_mul_mask[d, j], argv)))
			continue
		missing++
		if (report)
			decl_report(d, decl_name[d] ": no row for " \
				decl_col_name[d, k] "=" format_value(v) \
				" (" decl_mul_text[d, j] ")")
	}
	sort_clear()
	return missing
}

# Whether a misfit fact of p holds argv's values at the positions mask
# marks.  The list holds only the facts load_facts() refused, which stop the
# run, and is scanned only for a value otherwise missing.
function misfit_holds(p, mask, argv,   want, i, row) {
	if (!(p in misfit_n))
		return 0
	want = projection_key(p, mask, argv)
	for (i = 1; i <= misfit_n[p]; i++) {
		fact_row(misfit_fact[p, i], row)
		if (projection_key(p, mask, row) == want)
			return 1
	}
	return 0
}

# Whether every domain-typed column of tuple t of declaration d holds a
# value of its domain.
function decl_row_fits(d, t,   k) {
	for (k = 1; k <= decl_arity[d]; k++)
		if (!decl_member(d, k, tuple_arg[t, k]))
			return 0
	return 1
}

# Whether v may stand in column k of declaration d: any value of the base
# type, which the store has checked, unless the column names a domain.
function decl_member(d, k, v) {
	if (!((d, k) in decl_col_dom))
		return 1
	return decl_domain_has(decl_by_name[decl_col_dom[d, k]], v)
}

# Whether the first column of declaration e's relation holds v; the
# relation of a declaration no statement names is empty.  The lookup is a
# negation's: in the relation's index on that column.
function decl_domain_has(e, v,   p, argv) {
	p = decl_pred[e]
	if (p == 0)
		return 0
	argv[1] = v
	return index_has(p, projection_mask(pred_arity[p], 1), argv)
}

# Constant i of static_constant() is a value of its domain.  Outside it, a
# head derives a row its declaration refuses, which is an error; how the
# literal reads otherwise follows static_constant().
function decl_constant_check(i,   e, v, msg) {
	e = decl_const_dom[i]
	v = decl_const_val[i]
	if (decl_domain_has(e, v))
		return
	if (decl_const_how[i] == "head")
		die(decl_const_where[i], "error: the rule derives " \
			decl_const_head[i] ", but " format_value(v) \
			" is not a value of " decl_name[e] " (" \
			decl_const_column[i] ")")
	msg = "the " value_noun(v) " can never match " decl_const_column[i] \
		", which holds values of " decl_name[e]
	if (decl_const_how[i] == "never")
		die(decl_const_where[i], "error: " msg)
	if (decl_const_how[i] == "group")
		warn(decl_const_where[i], msg ", so the group is always empty")
	else
		warn(decl_const_where[i], msg ", so the literal is always true")
}

function decl_tuple_text(d, t,   k, argv) {
	for (k = 1; k <= decl_arity[d]; k++)
		argv[k] = tuple_arg[t, k]
	return decl_row_text(d, decl_arity[d], argv)
}

function decl_stats() {
	if (decl_n > 0)
		note(decl_n " declaration(s)")
}

function decl_mark(p) {
	return (p in decl_of) ? ", declared" : ""
}

# ---------------------------------------------------------- fact loading ---

# A fact is ground, so its row is stored directly instead of being evaluated.
# Loading runs before the semantic checks so that -c reports the relation
# sizes it would really evaluate over.  The record holds the row's key: the
# predicate, then each value, after a SUBSEP each.  The key is cut with
# index() rather than split(), because BWK awk's split() on a one-character
# separator also breaks at a newline, which a string value may hold.
#
# A fact that does not fit its declaration is bad data rather than a bad
# program, so each is reported at its fact, in source order, and left
# unstored, and loading goes on; fact_misfits counts them, and the run stops
# once the checks due before evaluation have reported the rest of the data.
# A misfit stated again is reported once, as a good row stated again is
# stored once.  The report is written straight to standard error and charges
# nothing, so the good facts cost what they would without the bad ones.
#
# A row a distinct relation states again is bad data too, and counts in
# fact_misfits the same way; the row is stored once either way, so the
# repeat is counted as a duplicate like any other.
#
# Each misfit is also listed under its predicate, as misfit_fact[p, i] for i
# up to misfit_n[p], so that a "some" or "one" clause does not report a value
# the user did write a row for as missing (misfit_holds()).
function load_facts(   f, p, n, argv) {
	for (f = 1; f <= fact_n; f++) {
		if (fact_key[f] in misfit_key)
			continue
		p = fact_pred(f)
		n = fact_row(f, argv)
		if (!decl_fact_fits(f, p, n, argv)) {
			fact_misfits++
			misfit_key[fact_key[f]] = 1
			misfit_fact[p, ++misfit_n[p]] = f
			continue
		}
		# Stale argv entries past n are never read: the key stops at n.
		limit_at(statement_where(-f), " while loading facts; the facts " \
		    "need a larger ")
		tuple_add(p, n, argv, -f)
		if (tuple_added)
			stat_input_facts++
		else
			stat_dup_facts++
		if (!decl_fact_stated(f, p, n, argv))
			fact_misfits++
	}
	limit_at_statement(0, "")
}

function fact_pred(f,   i) {
	i = index(fact_key[f], SUBSEP)
	return (i ? substr(fact_key[f], 1, i - 1) : fact_key[f]) + 0
}

# The values of fact f into argv[1..n]; returns n.
function fact_row(f, argv,   key, i, n) {
	key = fact_key[f]
	i = index(key, SUBSEP)
	n = 0
	while (i) {
		key = substr(key, i + 1)
		i = index(key, SUBSEP)
		argv[++n] = i ? substr(key, 1, i - 1) : key
	}
	return n
}

# ---------------------------------------------------------------- checks ---
#
# Safety is decided statically and independently of the order the body is
# written in, because the evaluator reorders literals.  The same pass fixes
# the part of that order the text alone decides: which literals the planner
# may place among the positive atoms (phase 1), and which run after them, in
# the tail, in an order that depends on the statement's text and not on the
# data.

function check_program(   r) {
	for (r = 1; r <= rule_n; r++) {
		check_rule_safety(r)
		static_check(r)
	}
	check_undefined()
	check_unused()
}

# Every slot a positive literal binds starts out bound.  A test that cannot
# fail and reads only those slots is phase 1.  Every other literal waits in
# pending until the closure places it in the tail; one it never places is
# unsafe, and so is a head over a slot nothing binds.  An aggregate always
# waits, since it is fallible.  All of this is over the literals outside
# every pair of braces, which rule_main_n[r] counts; each group is checked
# on its own first (check_group()).
function check_rule_safety(r,   bound, pending, placed, np, i, pass) {
	rule_main_n[r] = 0
	for (i = 1; i <= rule_body_n[r]; i++) {
		if (lit_scope[r, i] != 0)
			continue
		rule_main_n[r]++
		if (rule_lit_kind[r, i] == 4)
			check_group(r, lit_agg[r, i])
		else if (rule_lit_kind[r, i] == 1)
			atom_mark_bound(r, i, bound)
	}
	np = 0
	for (i = 1; i <= rule_body_n[r]; i++) {
		if (rule_lit_kind[r, i] == 1 || lit_scope[r, i] != 0)
			continue
		if (!((r, i) in lit_fallible) &&
		    lit_first_unbound(r, i, bound) == 0)
			continue
		pending[++np] = i
	}
	safety_closure(r, bound, pending, np, placed)
	# An aggregate moved out of an expression is reported first: the
	# expression reads its result by a name the text does not hold.
	for (pass = 1; pass <= 2; pass++)
		for (i = 1; i <= np; i++)
			if (!(pending[i] in placed) &&
			    ((r, pending[i]) in lit_fold) == (pass == 1))
				unsafe_literal(r, pending[i], bound)
	check_head_safety(r, bound)
}

# Appends ready pending literals to the tail, rule_tail[r, 1..rule_tail_n[r]],
# until none is ready.  What an assignment assigns is bound for every literal
# placed after it.
function safety_closure(r, bound, pending, np, placed,   i, k) {
	rule_tail_n[r] = 0
	while ((i = closure_next(r, pending, np, placed, bound)) > 0) {
		placed[i] = 1
		lit_tail[r, i] = 1
		rule_tail[r, ++rule_tail_n[r]] = i
		k = closure_side
		if (k == 0)
			continue
		lit_assign[r, i] = term_val[r, i, k]
		lit_assign_from[r, i] = 3 - k
		bound[term_val[r, i, k]] = 1
	}
}

# The next literal of the tail: the first ready one that cannot fail, in
# source order, else the first ready one that can, else 0.  Ready means an
# "=" that can assign, or a literal whose slots are all bound.  So a guard
# runs as soon as its variables are bound, before any later division it
# protects, while a literal that can fail runs only when no ready literal
# that cannot is left, the first such in source order.  The
# chosen literal's lit_assign_side() comes back through the global
# closure_side, an out parameter, so the caller need not compute it again.
function closure_next(r, pending, np, placed, bound,   j, i, side, fallible,
    fallible_side) {
	fallible = 0
	fallible_side = 0
	for (j = 1; j <= np; j++) {
		i = pending[j]
		if (i in placed)
			continue
		side = lit_assign_side(r, i, bound)
		if (side == 0 && lit_first_unbound(r, i, bound) != 0)
			continue
		if (!((r, i) in lit_fallible)) {
			closure_side = side
			return i
		}
		if (fallible == 0) {
			fallible = i
			fallible_side = side
		}
	}
	closure_side = fallible_side
	return fallible
}

# Which operand of literal i is the variable it assigns: one side of an "="
# is a named variable not yet bound, and every variable of the other side is
# bound.  0 when it assigns nothing.  At most one side can qualify, since the
# other side then holds an unbound variable.  A _ is never assigned: nothing
# could read the value.  An aggregate assigns its result, its one term, once
# its shared slots are bound, unless the result is bound already.
function lit_assign_side(r, i, bound,   k, s) {
	if (rule_lit_kind[r, i] == 4)
		return !(term_val[r, i, 1] in bound) &&
			lit_first_unbound(r, i, bound) == 0
	if (rule_lit_kind[r, i] != 3 || rule_lit_op[r, i] != "=")
		return 0
	for (k = 1; k <= 2; k++) {
		if (term_kind[r, i, k] != 1)
			continue
		s = term_val[r, i, k]
		if (rule_var_name[r, s] == "" || (s in bound))
			continue
		if (operand_first_unbound(r, i, 3 - k, bound) == 0)
			return k
	}
	return 0
}

# The first slot of literal i, in source order, that is not in bound, or 0.
# What an aggregate reads is its shared slots, in slot order; its result is
# what it assigns or tests.
function lit_first_unbound(r, i, bound,   k, s, a) {
	if (rule_lit_kind[r, i] == 4) {
		a = lit_agg[r, i]
		for (k = 1; k <= agg_shared_n[a]; k++)
			if (!(agg_shared[a, k] in bound))
				return agg_shared[a, k]
		return 0
	}
	for (k = 1; k <= rule_lit_arity[r, i]; k++) {
		s = operand_first_unbound(r, i, k, bound)
		if (s > 0)
			return s
	}
	return 0
}

function unsafe_literal(r, i, bound,   what) {
	if ((r, i) in lit_head)
		what = "the head of " predicate_label(rule_head_pred[r])
	else if (rule_lit_kind[r, i] == 2)
		what = "'not " predicate_label(rule_lit_pred[r, i]) "'"
	else if (rule_lit_kind[r, i] == 4)
		what = "aggregate '" agg_fn[lit_agg[r, i]] "'"
	else
		what = "comparison '" rule_lit_op[r, i] "'"
	die(source_where(rule_lit_line[r, i], rule_lit_col[r, i]),
		"error: unsafe " rule_noun(r) ": variable '" \
		var_display(r, lit_first_unbound(r, i, bound)) "' in " what \
		" is not bound by a positive body literal or an assignment")
}

# The first slot of argument or operand k of literal i, in source order,
# that is not in bound, or 0.  A negation's _ needs no binding (term_wild),
# and an expression's postfix steps keep its variables in source order.
function operand_first_unbound(r, i, k, bound,   e, j, s) {
	if (term_kind[r, i, k] == 1) {
		s = term_val[r, i, k]
		if (term_wild(r, i, k) || (s in bound))
			return 0
		return s
	}
	if (term_kind[r, i, k] != 5)
		return 0
	e = term_val[r, i, k]
	for (j = 1; j <= expr_n[e]; j++)
		if (expr_op[e, j] == "v" && !(expr_arg[e, j] in bound))
			return expr_arg[e, j]
	return 0
}

# The _ of a negated atom.  The atom asks whether any row matches its other
# positions, so this one matches every value, binds nothing and is never
# read.  The safety check, the planner and the mask the negation test reads
# (parse_atom) all ask this one function, so they cannot disagree on which
# arguments a negation needs.
# Elsewhere a _ is an ordinary slot that no other argument names.
function term_wild(r, i, k) {
	return rule_lit_kind[r, i] == 2 && term_kind[r, i, k] == 1 &&
		rule_var_name[r, term_val[r, i, k]] == ""
}

# Range restriction: every head variable is bound by the body.  A query's
# synthetic head carries its named variables, so queries get the same check.
function check_head_safety(r, bound,   k, s, where) {
	where = source_where(rule_line[r], rule_col[r])
	for (k = 1; k <= rule_head_arity[r]; k++) {
		if (rule_head_kind[r, k] != 1)
			continue
		s = rule_head_val[r, k]
		if (s in bound)
			continue
		if (rule_is_query[r])
			die(where, "error: unsafe " rule_noun(r) ": variable '" \
				var_display(r, s) "' is not bound by a positive " \
				"body literal or an assignment")
		die(where, "error: unsafe rule: variable '" var_display(r, s) \
			"' in the head of " predicate_label(rule_head_pred[r]) \
			" is not bound by a positive body literal or an assignment")
	}
}

# A group is checked in its own scope, as a body is.  Its positive atoms bind
# its locals, and its shared slots count as bound, since the aggregate runs
# only once the body has bound them.  Every other literal of the group is
# then a test over those: nothing inside braces assigns.
function check_group(r, a,   bound, i, s) {
	i = agg_lit[a]
	s = term_val[r, i, 1]
	if ((r, s, a) in slot_in_group)
		die(source_where(rule_lit_line[r, i], rule_lit_col[r, i]),
			"error: the result '" var_display(r, s) "' of an " \
			"aggregate occurs inside its braces")
	group_collect_shared(r, a)
	for (i = agg_lit[a] + 1; i <= agg_last[a]; i++)
		if (rule_lit_kind[r, i] == 1)
			atom_mark_bound(r, i, bound)
	group_check_reducer_var(r, a, bound)
	for (s = 1; s <= agg_shared_n[a]; s++)
		bound[agg_shared[a, s]] = 1
	for (i = agg_lit[a] + 1; i <= agg_last[a]; i++) {
		if (rule_lit_kind[r, i] == 1 || lit_first_unbound(r, i, bound) == 0)
			continue
		die(source_where(rule_lit_line[r, i], rule_lit_col[r, i]),
			"error: unsafe " rule_noun(r) ": variable '" \
			var_display(r, lit_first_unbound(r, i, bound)) "' " \
			"inside an aggregate's braces is not bound by an atom " \
			"there or outside the braces")
	}
	group_tail(r, a)
}

# The slots of group a that also occur outside every pair of braces, in
# slot order, as agg_shared[a, 1..agg_shared_n[a]].
function group_collect_shared(r, a,   s) {
	agg_shared_n[a] = 0
	for (s = 1; s <= rule_var_n[r]; s++) {
		if (!((r, s, a) in slot_in_group) || !((r, s) in slot_outer))
			continue
		agg_shared[a, ++agg_shared_n[a]] = s
	}
}

# The reducer's variable must be a local that an atom of the group binds
# (bound holds what they bind), or it would hold one value for the whole
# group, or none.
function group_check_reducer_var(r, a, bound,   s, where) {
	s = agg_var[a]
	if (s == 0)
		return
	where = source_where(rule_lit_line[r, agg_lit[a]],
		rule_lit_col[r, agg_lit[a]])
	if ((r, s) in slot_outer)
		die(where, "error: the variable '" var_display(r, s) "' of " \
			agg_fn[a] " occurs outside its braces")
	if (!(s in bound))
		die(where, "error: the variable '" var_display(r, s) "' of " \
			agg_fn[a] " is not bound by an atom inside its braces")
}

# The group's tail, agg_tail[a, 1..agg_tail_n[a]]: the literals that can
# fail, in source order, which the plan puts after every other literal of
# the group, as a body's tail follows its phase 1.
function group_tail(r, a,   i) {
	agg_tail_n[a] = 0
	for (i = agg_lit[a] + 1; i <= agg_last[a]; i++)
		if ((r, i) in lit_fallible) {
			lit_tail[r, i] = 1
			agg_tail[a, ++agg_tail_n[a]] = i
		}
}

# Whether literal i reads a relation: an atom, negated or not, inside braces
# or outside.
function lit_reads_pred(r, i) {
	return rule_lit_kind[r, i] == 1 || rule_lit_kind[r, i] == 2
}

# A predicate with neither facts nor rules is an empty relation rather than an
# error, so that a program whose fact file is absent still runs; the warning
# goes to stderr, leaving stdout clean for pipelines.
# A declared relation is defined by its declaration even when this run gives
# it no rows: the declaration says it exists and may be empty here.
# The memo is per predicate, so a name stays reported once however many
# literals mention it.
function check_undefined(   r, i, p) {
	for (r = 1; r <= rule_n; r++)
		for (i = 1; i <= rule_body_n[r]; i++) {
			if (!lit_reads_pred(r, i))
				continue
			p = rule_lit_pred[r, i]
			if ((p in pred_first_fact) || (p in pred_has_rule) ||
			    decl_defines(p))
				continue
			if (p in pred_undefined)
				continue
			pred_undefined[p] = 1
			stat_undefined++
			warn(source_where(rule_lit_line[r, i], rule_lit_col[r, i]),
				"undefined predicate " predicate_label(p) \
				": no facts and no rules, treated as empty")
		}
}

# The mirror image of check_undefined(): a rule whose head nothing reads
# computes nothing observable, and the usual cause is a misspelt head --
# eror(M) :- p(M). quietly defines eror/1, and the check the rule was meant
# to be is gone.  "Read" means named in some body, negated or not, or in some
# query, -q included, since every query is parsed by now.  That makes a
# predicate read only by its own rules, directly or through mutual
# recursion, count as used.  Reachability from the queries would catch that
# too, but it would also flag every predicate that only feeds an unused one,
# and the misspelt head is the case that matters.  A declaration that names
# a predicate as a column's domain reads it as well, since checking the
# declaration reads its rows.
#
# A predicate only facts state is checked only under -T.  A plain run
# commonly loads a fact file with relations a given program has no use for,
# just as a missing one is tolerated above; under -T every stated relation
# is declared, so the program says what it holds, and an unread one is most
# likely misspelt: colur(red). next to rules that read colour/1.  One that
# rules also define draws only the derived warning.  Each predicate is
# reported once, a derived one at its first rule and a stated one at its
# first fact, so the warnings of both kinds come out in source order.
#
# Only a predicate's first fact can draw a warning, so the facts are walked
# as stated_pred[], merged into the rules by the count of rules before each.
function check_unused(   read, reported, r, p, j) {
	unused_reads(read)
	decl_domain_reads(read)
	j = 1
	for (r = 1; r <= rule_n; r++) {
		for (; j <= stated_n && pred_rules_before[stated_pred[j]] < r; j++)
			unused_stated(read, reported, stated_pred[j])
		if (rule_is_query[r])
			continue
		p = rule_head_pred[r]
		if ((p in read) || (p in reported))
			continue
		reported[p] = 1
		stat_unused++
		warn(source_where(rule_line[r], rule_col[r]), "predicate " \
			predicate_label(p) " is derived but never used")
	}
	for (; j <= stated_n; j++)
		unused_stated(read, reported, stated_pred[j])
}

function unused_stated(read, reported, p) {
	if (!opt_typed || (p in read) || (p in reported) ||
	    (p in pred_has_rule))
		return
	reported[p] = 1
	stat_unused_stated++
	warn(statement_where(-pred_first_fact[p]), "predicate " \
		predicate_label(p) " is stated but never used")
}

# Every predicate some body literal reads, as the keys of read, in which
# queries and -q count.
function unused_reads(read,   r, i) {
	for (r = 1; r <= rule_n; r++)
		for (i = 1; i <= rule_body_n[r]; i++)
			if (lit_reads_pred(r, i))
				read[rule_lit_pred[r, i]] = 1
}

# How a statement is named in a diagnostic.  A labelled constraint is named
# by its label, as in its violations.
function rule_noun(r) {
	if (rule_is_constraint[r])
		return "constraint" (rule_label[r] != "" ? " " rule_label[r] : "")
	return rule_is_query[r] ? "query" : "rule"
}

# A hidden variable shows as _ too: it stands for text the user wrote
# elsewhere, under a name they never wrote.
function var_display(r, s) {
	if (rule_var_name[r, s] == "" || var_is_hidden(r, s))
		return "_"
	return rule_var_name[r, s]
}

# --------------------------------------------------------- static checks ---
#
# A declared column holds only values of its base type (load_facts() and
# tuple_add() see to it), so a constant of another type written there, or a
# variable that two declared columns of different base types must both hold,
# can never match.
# Under not or != such a constant makes the literal always true instead,
# and inside an aggregate's braces it leaves the group empty, which the
# aggregate accepts: both only warnings.  Only declared columns give a type: no
# expression, assignment or aggregate result does, and an undeclared column
# contributes nothing, so a program without declarations meets none of
# these diagnostics.
#
# A scope is the main body, with the head, or one group.  A group sees the
# main body's type of a variable it shares, but its atoms never type one:
# the aggregate succeeds on an empty group too, so they say nothing about
# the shared variable's values.  Types live in arrays local to the
# statement's check, slot -> base type and slot -> the column that gave it.

function static_check(r,   types, srcs, i, k, p) {
	static_atoms(r, 0, types, srcs)
	# A query or a constraint has head predicate 0, never declared.
	p = rule_head_pred[r]
	if (p in decl_of)
		for (k = 1; k <= rule_head_arity[r]; k++)
			static_term(r, 0, source_where(rule_line[r], rule_col[r]),
				p, k, rule_head_kind[r, k], rule_head_val[r, k],
				"head", types, srcs)
	static_compares(r, 0, types, srcs)
	for (i = 1; i <= rule_body_n[r]; i++)
		if (rule_lit_kind[r, i] == 4)
			static_group(r, lit_agg[r, i], types, srcs)
}

function static_group(r, a, outer, outer_srcs,   types, srcs, s) {
	for (s in outer) {
		types[s] = outer[s]
		srcs[s] = outer_srcs[s]
	}
	static_atoms(r, a, types, srcs)
	static_compares(r, a, types, srcs)
}

# Every atom of the scope over a declared relation, in source order.
function static_atoms(r, scope, types, srcs,   i, k, p, kind) {
	for (i = 1; i <= rule_body_n[r]; i++) {
		kind = rule_lit_kind[r, i]
		if (lit_scope[r, i] != scope || (kind != 1 && kind != 2))
			continue
		p = rule_lit_pred[r, i]
		if (!(p in decl_of))
			continue
		for (k = 1; k <= rule_lit_arity[r, i]; k++)
			static_term(r, scope,
				source_where(rule_lit_line[r, i], rule_lit_col[r, i]),
				p, k, term_kind[r, i, k], term_val[r, i, k],
				static_how(scope, kind == 1), types, srcs)
	}
}

# Term k of an atom or head of declared predicate p, written at where: a
# constant must fit the column (static_constant(), how the literal reads as
# there).  A named variable of a positive atom or of the head takes the
# column's type, which must agree with any type the scope already gave it.
# srcs keeps the column that gave it, as p SUBSEP k.
function static_term(r, scope, where, p, k, kind, val, how, types,
    srcs,   base) {
	if (kind != 1) {
		static_constant(r, where, val, p, k, how)
		return
	}
	base = decl_col_base[decl_of[p], k]
	if (how == "always" || rule_var_name[r, val] == "")
		return
	if (val in types) {
		if (types[val] != base)
			die(where, "error: variable '" rule_var_name[r, val] \
				"' can never match: " static_src_noun(srcs[val]) \
				" holds " decl_base_noun(types[val]) ", " \
				decl_column_noun(p, k) " holds " decl_base_noun(base))
		return
	}
	if (scope != 0 && ((r, val) in slot_outer))
		return
	types[val] = base
	srcs[val] = p SUBSEP k
}

# A constant compared by = or != with a typed variable counts as written in
# the variable's column: = can never hold, and != always holds.  One of
# another type ordered against the variable by <, <=, > or >= has a fixed
# outcome instead, since the total order puts all of one type before all of
# another: static_order() reports it.
function static_compares(r, scope, types, srcs,   i, op, s, c, column,
    where) {
	for (i = 1; i <= rule_body_n[r]; i++) {
		if (lit_scope[r, i] != scope || rule_lit_kind[r, i] != 3)
			continue
		op = rule_lit_op[r, i]
		if (static_var_constant(r, i, 1, 2)) {
			s = term_val[r, i, 1]
			c = term_val[r, i, 2]
		} else if (static_var_constant(r, i, 2, 1)) {
			s = term_val[r, i, 2]
			c = term_val[r, i, 1]
			op = static_flip(op)
		} else
			continue
		if (!(s in types))
			continue
		split(srcs[s], column, SUBSEP)
		where = source_where(rule_lit_line[r, i], rule_lit_col[r, i])
		if (op == "=" || op == "!=")
			static_constant(r, where, c, column[1], column[2],
				static_how(scope, op == "="))
		else
			static_order(where, c, op,
				decl_column_noun(column[1], column[2]), types[s])
	}
}

# The ordering that holds of b and a when op holds of a and b.
function static_flip(op) {
	if (op == "<")
		return ">"
	if (op == "<=")
		return ">="
	if (op == ">")
		return "<"
	if (op == ">=")
		return "<="
	return op
}

# "X op v", with X a variable of a column holding base and v a constant: of
# another type, v is before or after every value X can take, so the
# ordering is always true or always false.  Either is only a warning: always
# true is harmless, and always false merely makes the literal never match,
# as a constant compared by = in a group or by != already is.
function static_order(where, v, op, column, base,   before, holds) {
	if (substr(v, 1, 1) == base)
		return
	before = value_rank(v) < index("nsq", base)
	if (op == "<" || op == "<=")
		holds = !before
	else
		holds = before
	warn(where, "the " value_noun(v) " orders " \
		(before ? "before" : "after") " every value of " column \
		", which holds " decl_base_noun(base) ", so the comparison is " \
		"always " (holds ? "true" : "false"))
}

# Whether operand j of comparison i is a variable and operand k a constant.
function static_var_constant(r, i, j, k) {
	return term_kind[r, i, j] == 1 &&
		term_kind[r, i, k] >= 2 && term_kind[r, i, k] <= 4
}

# How a literal of the scope reads when a constant in it cannot match:
# "never" where the literal must hold for the rule to fire, "group" where it
# must hold for the group to have a member, "always" where it is negated
# (a not, or a !=).
function static_how(scope, positive) {
	if (!positive)
		return "always"
	return scope != 0 ? "group" : "never"
}

# Constant v, written at where in column k of declared predicate p, or
# compared there with a variable that column types: it must have the
# column's base type.  When it cannot match, a head, or a positive atom or
# an = of the main body ("head", "never"), can never hold, which is an
# error.  Inside an aggregate's braces ("group") it only leaves the group
# empty, which an aggregate accepts, and a negated atom or a != ("always")
# only always holds: both are likely mistakes but not contradictions, so
# warnings.  One in a domain-typed column is kept for decl_point(), which
# looks it up in the domain once the domain is complete.
function static_constant(r, where, v, p, k, how,   d, i, column, base) {
	d = decl_of[p]
	column = decl_column_noun(p, k)
	base = decl_col_base[d, k]
	if (substr(v, 1, 1) != base) {
		if (how == "always")
			static_always(where, v, column, base,
				"the literal is always true")
		else if (how == "group")
			static_always(where, v, column, base,
				"the group is always empty")
		else
			static_never(where, v, column, base)
		return
	}
	if (!((d, k) in decl_col_dom))
		return
	i = ++decl_const_n
	decl_const_dom[i] = decl_by_name[decl_col_dom[d, k]]
	decl_const_val[i] = v
	decl_const_where[i] = where
	decl_const_column[i] = column
	decl_const_how[i] = how
	if (how == "head")
		decl_const_head[i] = static_head_text(r)
}

# The head of rule r as written, variables by name, for a diagnostic.
function static_head_text(r,   d, k, text) {
	d = decl_of[rule_head_pred[r]]
	text = decl_name[d] "("
	for (k = 1; k <= rule_head_arity[r]; k++) {
		text = text (k > 1 ? ", " : "")
		if (rule_head_kind[r, k] == 1)
			text = text var_display(r, rule_head_val[r, k])
		else
			text = text format_value(rule_head_val[r, k])
	}
	return text ")"
}

# "column name of p/n" for a column kept as p SUBSEP k.
function static_src_noun(src,   column) {
	split(src, column, SUBSEP)
	return decl_column_noun(column[1], column[2])
}

function static_never(where, v, column, base) {
	die(where, "error: the " value_noun(v) " can never match " column \
		", which holds " decl_base_noun(base))
}

function static_always(where, v, column, base, so) {
	warn(where, "the " value_noun(v) " can never match " column \
		", which holds " decl_base_noun(base) ", so " so)
}

# ------------------------------------------------- dependencies and strata ---

# One edge per head/body-literal pair, positive or negative.  Facts have no
# body and a query has no head, so neither contributes.  An atom inside an
# aggregate's braces, negated or not, gives a negative edge: the fold reads
# its relation whole, so the relation must be complete before the aggregate
# runs, exactly as a negated one must.  Every edge goes on the list
# dep_edge_p/q/neg[1..dep_edge_n] that stratify() walks, dep_edge_neg 1 for
# a negation and 2 for an aggregate, which only the message about a cycle
# tells apart; a repeated pair only costs one more test per pass, so the
# list is not deduplicated.  path[] holds each distinct pair whatever its
# sign, and the first time a pair enters it, q also goes on p's adjacency
# list dep_adj[p, 1..dep_adj_n[p]], which closure() follows to close path[].
function build_deps(   r, i, p, q, kind) {
	for (p = 1; p <= pred_n; p++)
		dep_adj_n[p] = 0
	dep_edge_n = 0
	for (r = 1; r <= rule_n; r++) {
		if (rule_is_query[r])
			continue
		p = rule_head_pred[r]
		for (i = 1; i <= rule_body_n[r]; i++) {
			if (!lit_reads_pred(r, i))
				continue
			q = rule_lit_pred[r, i]
			dep_edge_n++
			dep_edge_p[dep_edge_n] = p
			dep_edge_q[dep_edge_n] = q
			kind = 0
			if (lit_scope[r, i] != 0)
				kind = 2
			else if (rule_lit_kind[r, i] == 2)
				kind = 1
			dep_edge_neg[dep_edge_n] = kind
			if ((p, q) in path)
				continue
			path[p, q] = 1
			dep_adj_n[p]++
			dep_adj[p, dep_adj_n[p]] = q
		}
	}
}

# Recursion through negation or an aggregate is looked for directly, before
# any stratum is assigned: a negative edge p -> q with q leading back to p is
# such a cycle by definition, and the lowest-numbered such p is a
# deterministic predicate to name that is really on it.  (Relaxing until some
# stratum exceeds the number of predicates would also detect the cycle, but
# would name whichever predicate crossed first, which is as often one
# standing above the cycle as one on it.)
#
# With that ruled out, a simple relaxation converges: raise stratum[p] until
# every positive edge satisfies stratum[p] >= stratum[q] and every negative
# one stratum[p] > stratum[q].  That yields the minimal strata, and needs no
# SCC machinery.
#
# Both the check and the relaxation walk the list of edges, one test per edge
# per pass, rather than every pair of predicates: a generated program with a
# few hundred predicates would otherwise spend seconds on P^2 tests per pass
# and P^3 for the closure before reading any data.  The relaxation reaches
# the same minimal strata whatever the order of the edges.
function stratify(   p, q, s, e, bad, through, changed) {
	build_deps()
	closure()
	bad = 0
	for (e = 1; e <= dep_edge_n; e++) {
		p = dep_edge_p[e]
		q = dep_edge_q[e]
		if (!dep_edge_neg[e] || !((q, p) in path) || (bad && p >= bad))
			continue
		bad = p
		through = (dep_edge_neg[e] == 1) ? "negation" : "an aggregate"
	}
	if (bad)
		die(pred_where(bad), "error: program contains " \
			"recursion through " through ": " predicate_label(bad))
	for (p = 1; p <= pred_n; p++)
		stratum[p] = 0
	changed = 1
	while (changed) {
		changed = 0
		for (e = 1; e <= dep_edge_n; e++) {
			p = dep_edge_p[e]
			q = dep_edge_q[e]
			s = stratum[p]
			if (!dep_edge_neg[e] && s < stratum[q])
				s = stratum[q]
			if (dep_edge_neg[e] && s <= stratum[q])
				s = stratum[q] + 1
			if (s == stratum[p])
				continue
			stratum[p] = s
			changed = 1
		}
	}
	max_stratum = 0
	for (p = 1; p <= pred_n; p++)
		if (stratum[p] > max_stratum)
			max_stratum = stratum[p]
	# A recursive predicate is one that reaches itself.  Every cycle left
	# is positive and so lies within one stratum, which makes the closure
	# already taken the answer.
	#
	# This is reported by -v -v and is deliberately not what drives the
	# delta loop: a rule is re-run because it reads a relation this stratum
	# derives, recursively or not (see delta_next_pos), since
	# reach(X) :- path(X, _) beside a recursive path has to keep firing
	# too.  Gating on pred_recursive instead is the bug
	# tests/cases/eval-semi-consumer.dl exists to catch.
	for (p = 1; p <= pred_n; p++)
		if ((p, p) in path)
			pred_recursive[p] = 1
	stratum_rule_list()
}

# Transitive closure of path[] in place.  A depth-first walk from each
# predicate over the adjacency lists sets path[p, q] for every q that p
# reaches over one edge or more, so path[p, p] only when p is on a cycle.
# Each walk costs what is reachable from p, not P^2 pair tests per
# predicate as Warshall's algorithm would.
function closure(   p, q, j, seen, stack, sp) {
	for (p = 1; p <= pred_n; p++) {
		array_clear(seen)
		sp = 0
		for (j = 1; j <= dep_adj_n[p]; j++)
			stack[++sp] = dep_adj[p, j]
		while (sp > 0) {
			q = stack[sp--]
			if (q in seen)
				continue
			seen[q] = 1
			path[p, q] = 1
			for (j = 1; j <= dep_adj_n[q]; j++)
				stack[++sp] = dep_adj[q, j]
		}
	}
}

# Where a predicate is defined, so that a stratification error can point into
# the source instead of naming the file alone.
function pred_where(p,   r, f) {
	f = (p in pred_first_fact) ? pred_first_fact[p] : 0
	for (r = 1; r <= rule_n; r++) {
		if (f && r > pred_rules_before[p])
			break
		if (!rule_is_query[r] && rule_head_pred[r] == p)
			return source_where(rule_line[r], rule_col[r])
	}
	if (f)
		return statement_where(-f)
	return ""
}

# ------------------------------------------------------------ evaluation ---
#
# One stratum at a time, lowest first.  The two engines share eval_rule(),
# plan_rule(), join(), match_tuple() and emit_head(), and differ only in which
# rules they re-run and in which relation one designated body literal scans:
#
#	-D naive  re-runs every rule in the stratum against the full
#		  relations until a pass derives nothing.  Slow by
#		  construction and kept as the correctness oracle the test
#		  suite checks the fast engine against.
#	-D semi	  runs every rule once, then re-runs only the rules that read
#		  a predicate this stratum derives, once per such body
#		  position, with that position scanning the delta: the rows
#		  the previous round added.
#
# Sharing the join is what keeps the two from drifting apart: a divergence
# can only come from the rule and delta selection above, which is exactly
# what the differential dump compares.

#
# After each stratum come the declaration checks due once it is complete
# (decl_point()).  They can only stop the run: evaluate() returns 0 when a
# check point reported violations and the strata above it were not run, and
# 1 when every stratum ran.

function evaluate(   s) {
	for (s = 0; s <= max_stratum; s++) {
		limit_at_statement(stratum_rule_count[s] > 0 ? \
		    stratum_rule[s, 1] : 0, " in stratum " s)
		if (opt_mode == "naive")
			eval_naive(s)
		else
			eval_semi(s)
		if (decl_point(s) > 0)
			return 0
	}
	return 1
}

# Rules are selected by the stratum of their head, and that is what freezes
# the lower strata while this one runs: no rule evaluated here can
# insert into a relation belonging anywhere else, so a negated predicate is
# already complete by the time the stratum negating it is reached.
#
# The rules of each stratum, in program order, as
# stratum_rule[s, 1..stratum_rule_count[s]], so that each round walks its own
# stratum instead of testing every statement of the program.  Every count is
# set, even for a stratum with no rules (one holding only facts), so that the
# loops reading it never create an entry.
function stratum_rule_list(   r, s) {
	for (s = 0; s <= max_stratum; s++)
		stratum_rule_count[s] = 0
	for (r = 1; r <= rule_n; r++) {
		if (rule_is_query[r])
			continue
		s = stratum[rule_head_pred[r]]
		stratum_rule[s, ++stratum_rule_count[s]] = r
	}
}

# Re-run the lot until a pass adds nothing.  delta_active stays 0 for the
# whole run, so emit_head records nothing.
function eval_naive(s,   j) {
	do {
		eval_added = 0
		stat_iterations++
		for (j = 1; j <= stratum_rule_count[s]; j++)
			eval_rule(stratum_rule[s, j], 0)
	} while (eval_added)
}

# The seed pass runs every rule once against the full relations; after it,
# any derivation still missing must use a tuple that pass produced, so the
# fixpoint only has to re-run the rules that read a predicate this stratum
# derives -- once per such position, with that position scanning the delta.
#
# Seeding the delta with the whole relation rather than with what the seed
# pass added re-derives some rows in the first round, which dedup
# absorbs; in exchange it removes the class of bugs where a predicate holding
# both facts and rules loses the derivations that start from its facts.
#
# stat_iterations counts passes over the stratum's rules, seed pass included,
# so that the two engines' counts mean the same thing when -v compares them.
function eval_semi(s,   j) {
	delta_active = 0
	stat_iterations++
	for (j = 1; j <= stratum_rule_count[s]; j++)
		eval_rule(stratum_rule[s, j], 0)
	# A stratum that reads nothing it derives is at its fixpoint after that
	# one pass, so it never enters the delta loop at all.
	if (delta_scanned(s) == 0)
		return
	delta_seed()
	delta_active = 1
	while (delta_pending > 0) {
		stat_iterations++
		for (j = 1; j <= delta_run_n; j++)
			eval_rule(delta_run_rule[j], delta_run_lit[j])
		delta_rotate()
	}
	delta_active = 0
}

# What the delta loop of stratum s walks, worked out once before it starts,
# so that a round spends nothing on the rules, body positions and predicates
# the loop never touches:
#	delta_run_rule[j], delta_run_lit[j] (j up to delta_run_n): each rule
#	  run of a round, as the rule and its designated body position, in
#	  program order and then body order;
#	delta_pred[q] (q up to delta_pred_n), and delta_scan[p] for membership:
#	  the predicates a delta is kept for, exactly those read at some
#	  designated position.
# Anything else -- a relation from a lower stratum, or a fact-only predicate
# that happens to sit in this one -- cannot change while the stratum runs, so
# its delta would be scanned by nobody and would only buy an empty extra
# round.  Returns delta_pred_n.
function delta_scanned(s,   r, i, p, j) {
	array_clear(delta_scan)
	delta_run_n = 0
	delta_pred_n = 0
	for (j = 1; j <= stratum_rule_count[s]; j++) {
		r = stratum_rule[s, j]
		i = 0
		while ((i = delta_next_pos(r, s, i)) > 0) {
			delta_run_n++
			delta_run_rule[delta_run_n] = r
			delta_run_lit[delta_run_n] = i
			p = rule_lit_pred[r, i]
			if (p in delta_scan)
				continue
			delta_scan[p] = 1
			delta_pred[++delta_pred_n] = p
		}
	}
	return delta_pred_n
}

# The next positive body position after "from" whose predicate this stratum
# derives, or 0.  A fact-only predicate is excluded even when it shares the
# stratum: it never grows, so no derivation can come to depend on it that did
# not already.  Note that this is a property of the rule, not of the head:
# a non-recursive rule reading a recursive relation -- reach(X) :- path(X, _)
# alongside a recursive path -- has to keep firing as that relation grows.
function delta_next_pos(r, s, from,   i, p) {
	for (i = from + 1; i <= rule_body_n[r]; i++) {
		if (rule_lit_kind[r, i] != 1 || lit_scope[r, i] != 0)
			continue
		p = rule_lit_pred[r, i]
		if (stratum[p] == s && (p in pred_has_rule))
			return i
	}
	return 0
}

# The first round scans the whole of every relation delta_scanned() picked
# out, not just what the seed pass added -- so those relations are staged as
# if a round had just derived them, and rotated in.  A delta holds tuple ids
# only; the rows themselves stay in the one tuple table.
function delta_seed(   p, k, q) {
	for (q = 1; q <= delta_pred_n; q++) {
		p = delta_pred[q]
		for (k = 1; k <= pred_tuple_count[p]; k++)
			next_t[p, k] = pred_tuple[p, k]
		next_n[p] = pred_tuple_count[p]
	}
	delta_rotate()
}

# What a round derived becomes what the next round scans.  The rows are
# copied rather than the two arrays swapped: a swap wants a three-subscript
# delta_t[phase, p, k], which every read of a delta would then have to spell
# out, and what is copied is only the ids of what the round just derived.
# Neither array is emptied: every read of either goes through its count
# (delta_n, next_n), so entries past the count are dead, and emptying them
# would add a walk over both arrays to every round, however small its delta.
function delta_rotate(   p, k, q) {
	delta_pending = 0
	for (q = 1; q <= delta_pred_n; q++) {
		p = delta_pred[q]
		for (k = 1; k <= next_n[p]; k++)
			delta_t[p, k] = next_t[p, k]
		delta_n[p] = next_n[p]
		delta_pending += next_n[p]
		next_n[p] = 0
	}
}

# One run of one rule.  d is the body position designated to scan the delta,
# or 0 for a pass over the full relations.
function eval_rule(r, d,   n) {
	stat_rule_runs++
	step_rule = r
	delta_lit = d
	negation_indexes(r)
	n = plan_rule(r, d)
	join(r, n, 1)
}

# Readies the index of every negation of rule r with a _, which
# eval_negation() would otherwise ready when the join first reaches it.
# Which negations a join reaches depends on its plan, which differs between
# the engines, but every rule of a stratum runs at least once under both, and
# a query or constraint once under either, so the cells the indexes are
# charged are the same.  That holds only if each is readied whether or not
# the join can reach it, so it is readied up front even when an earlier
# literal leaves the join with nothing to bind.
function negation_indexes(r,   i) {
	for (i = 1; i <= rule_body_n[r]; i++)
		if ((r, i) in rule_lit_mask)
			lookup_index(rule_lit_pred[r, i], rule_lit_mask[r, i])
}

# Body order is chosen per rule invocation rather than once at parse time, so
# the relation sizes it weighs are current.  Order is a correctness matter
# and not only a speed one: safety is decided over the whole body regardless
# of the order it is written in, so a source
# may legally write "not penguin(X), bird(X)" and the negation has to end up
# after the literal that binds X.
#
# Only phase 1 is ordered here: the positive atoms and the tests over slots
# they bind.  The tail that check_rule_safety() fixed -- every literal that
# can fail, and every one that reads a slot an "=" assigns -- follows as it
# stands.  The bindings that reach the tail are then the complete ones that
# pass every phase-1 test, whatever order phase 1 took, and the tail treats
# each the same way every time, so a binding fails or not whichever engine
# meets it.  Both engines visit every such binding of the finished
# relations, so a run fails under one exactly when it fails under the other,
# though not always at the same binding.  The price is that a tail literal
# never prunes a scan early.
#
# Returns the length of the plan.
function plan_rule(r, d,   n, i) {
	array_clear(plan_bound)
	n = plan_scope(r, d, 0, 0, rule_main_n[r] - rule_tail_n[r])
	for (i = 1; i <= rule_tail_n[r]; i++)
		plan[++n] = rule_tail[r, i]
	return n
}

# The plan of the group of aggregate a, planned as a body is, with its
# shared slots already bound.  It goes in plan[] past every position the
# body's plan can use, so a fold run from inside the body's join leaves the
# body's plan and bindings alone.  Returns where the plan ends.
function plan_group(r, a,   n, k) {
	array_clear(plan_bound)
	for (k = 1; k <= agg_shared_n[a]; k++)
		plan_bound[agg_shared[a, k]] = 1
	n = rule_body_n[r]
	n = plan_scope(r, 0, a, n,
		n + agg_last[a] - agg_lit[a] - agg_tail_n[a])
	for (k = 1; k <= agg_tail_n[a]; k++)
		plan[++n] = agg_tail[a, k]
	return n
}

# Phase 1 of the literals of scope (0 for the body, else an aggregate), into
# plan[np + 1..n1], given plan_bound.
function plan_scope(r, d, scope, np, n1,   n, i, best, best_bound, best_size,
    nb, size) {
	n = rule_body_n[r]
	array_clear(plan_done)
	# A designated delta literal goes first: every derivation this run is
	# allowed to make must use it, and its relation is the
	# smallest one in play, so placing it anywhere else would only scan
	# more rows to reach the same answers.
	# Only a body has a delta literal (scope 0), so it takes position 1.
	if (d > 0) {
		np = 1
		plan[1] = d
		plan_done[d] = 1
		plan_mark(r, d)
	}
	while (np < n1) {
		# A comparison or negation whose variables are all bound (a
		# negation's _ needs no binding) binds nothing further and can
		# only cut the search, so it is worth more than any remaining
		# relation scan.
		best = 0
		for (i = 1; i <= n; i++)
			if (!(i in plan_done) && rule_lit_kind[r, i] != 1 &&
			    lit_scope[r, i] == scope && !((r, i) in lit_tail) &&
			    lit_first_unbound(r, i, plan_bound) == 0) {
				best = i
				break
			}
		# Otherwise the positive literal with the most arguments
		# already bound, then the smallest relation, then the earliest
		# in the source: a total and deterministic rule, so one
		# program and dataset always evaluate in the same order.
		if (best == 0) {
			best_bound = -1
			best_size = 0
			for (i = 1; i <= n; i++) {
				if ((i in plan_done) || lit_scope[r, i] != scope ||
				    rule_lit_kind[r, i] != 1)
					continue
				nb = plan_bound_count(r, i)
				size = pred_tuple_count[rule_lit_pred[r, i]]
				if (nb > best_bound ||
				    (nb == best_bound && size < best_size)) {
					best = i
					best_bound = nb
					best_size = size
				}
			}
		}
		# Unreachable while check_rule_safety() has run, since every
		# phase-1 test reads only slots some positive literal binds.
		# The fallback keeps the plan total rather than silently
		# dropping a filter should that ever stop holding.
		if (best == 0)
			for (i = 1; i <= n; i++)
				if (!(i in plan_done) && lit_scope[r, i] == scope &&
				    !((r, i) in lit_tail)) {
					best = i
					break
				}
		np++
		plan[np] = best
		plan_done[best] = 1
		plan_mark(r, best)
	}
	return np
}

# Only a positive literal binds, so only a positive literal marks; a
# comparison or negation reached through the fallback above must not be
# allowed to claim it bound anything.
function plan_mark(r, i) {
	if (rule_lit_kind[r, i] == 1)
		atom_mark_bound(r, i, plan_bound)
}

# Marks in bound every slot that positive literal i binds.
function atom_mark_bound(r, i, bound,   k) {
	for (k = 1; k <= rule_lit_arity[r, i]; k++)
		if (term_kind[r, i, k] == 1)
			bound[term_val[r, i, k]] = 1
}

function plan_bound_count(r, i,   k, n) {
	n = 0
	for (k = 1; k <= rule_lit_arity[r, i]; k++)
		if (term_kind[r, i, k] == 1 && (term_val[r, i, k] in plan_bound))
			n++
	return n
}

# Recursive nested-loop join over one binding environment: each level binds
# what its literal needs, recurses, then undoes exactly its own bindings.
# Nothing is materialised between literals, so there are no binding tables to
# allocate or copy.  Depth is the body length, plus a group's while a fold
# runs, so it stays small.
function join(r, n, pos,   i, kind, p, c, k, t, source) {
	if (pos > n) {
		if (fold_agg)
			agg_add(r, agg_lit[fold_agg], fold_agg,
				agg_var[fold_agg] ? bind_val[agg_var[fold_agg]] : "")
		else if (rule_is_query[r])
			query_emit(r)
		else
			emit_head(r)
		return
	}
	i = plan[pos]
	kind = rule_lit_kind[r, i]
	if (kind == 4) {
		join_aggregate(r, n, pos, i)
		return
	}
	if ((r, i) in lit_assign) {
		join_assign(r, n, pos, i)
		return
	}
	if (kind == 3) {
		if (eval_compare(r, i))
			join(r, n, pos + 1)
		return
	}
	if (kind == 2) {
		if (eval_negation(r, i))
			join(r, n, pos + 1)
		return
	}
	p = rule_lit_pred[r, i]
	# The designated position scans only what the previous round derived;
	# every other position reads the whole relation, through an index when
	# some of its arguments are bound, so each derivation this run makes
	# uses at least one new tuple.
	#
	# A delta is fixed for the length of a round -- rows derived now go to
	# the next one -- but a full relation is not, so the number of
	# candidates is read once before the loop: a recursive rule inserts
	# into the very relation it is reading, and rows added while the loop
	# runs are left to the next round, which is what bounds the loop.  Rows
	# added earlier in the same round, by another rule or by an outer level
	# of this one, are in and are read: a rule runs against the relations
	# as they stand, not against a frozen snapshot, so the iteration count
	# depends on the order the rules are written in, though the result
	# does not.
	if (i == delta_lit)
		source = SOURCE_DELTA
	else
		source = index_source(r, i, p)
	c = source_count(source, p)
	for (k = 1; k <= c; k++) {
		t = source_tuple(source, p, k)
		stat_tuple_scans++
		step_take()
		if (match_tuple(r, i, t, pos))
			join(r, n, pos + 1)
		unbind(pos)
		if (join_stop)
			return
	}
}

# An unbound argument takes the tuple's value, a bound one or a constant must
# equal it; no general unification is needed.  Which slots this level
# bound is recorded per depth so that unbind() can revert just those.
function match_tuple(r, i, t, pos,   k, s, v) {
	bound_n[pos] = 0
	for (k = 1; k <= rule_lit_arity[r, i]; k++) {
		v = tuple_arg[t, k]
		if (term_kind[r, i, k] != 1) {
			if (term_val[r, i, k] != v)
				return 0
			continue
		}
		s = term_val[r, i, k]
		if (s in bind_has) {
			if (bind_val[s] != v)
				return 0
			continue
		}
		bind_has[s] = 1
		bind_val[s] = v
		bound_n[pos]++
		bound_at[pos, bound_n[pos]] = s
	}
	return 1
}

# An "=" that assigns: no literal before it in the plan binds its slot, so
# it takes the value of the other operand, and gives it up on the way back.
# A failure computing that value stops the run inside operand_value().
function join_assign(r, n, pos, i,   s) {
	s = lit_assign[r, i]
	bind_val[s] = operand_value(r, i, lit_assign_from[r, i])
	bind_has[s] = 1
	join(r, n, pos + 1)
	delete bind_has[s]
}

# bind_val is left behind: bind_has is what every read tests first, so one
# delete per slot is enough.
function unbind(pos,   j) {
	for (j = 1; j <= bound_n[pos]; j++)
		delete bind_has[bound_at[pos, j]]
	bound_n[pos] = 0
}

# Every argument but a _ is bound -- the safety check guarantees it -- so a
# negation never scans a relation per binding.  Without a _ it is one lookup
# of the candidate row; with one, a lookup of the bound positions' values in
# the relation's index on those positions.  A _ has no value, so
# argv stays without an entry at its position.
function eval_negation(r, i,   p, n, k, mask, argv) {
	p = rule_lit_pred[r, i]
	n = rule_lit_arity[r, i]
	if (!((r, i) in rule_lit_mask)) {
		for (k = 1; k <= n; k++)
			argv[k] = lit_value(r, i, k)
		return !(tuple_key(p, n, argv) in tuple_exists)
	}
	mask = rule_lit_mask[r, i]
	for (k = 1; k <= n; k++)
		if (substr(mask, k, 1) == "1")
			argv[k] = lit_value(r, i, k)
	return !index_has(p, mask, argv)
}

# Whether complete relation p has a row whose values at the positions mask
# marks are those of argv: one lookup of the row when mask marks every
# position, else one of the bucket in p's index on mask.
function index_has(p, mask, argv) {
	if (index(mask, "0") == 0)
		return tuple_key(p, pred_arity[p], argv) in tuple_exists
	lookup_index(p, mask)
	return (p SUBSEP mask SUBSEP projection_key(p, mask, argv)) in index_bucket
}

# Builds p's index on mask for a negation or a domain to look values up in,
# under -I too, and charges it one cell per bucket: those it holds at the
# first lookup, and any opened later as they open (index_add()).  The
# relation is complete by its first such lookup -- a negated relation before
# anything that negates it runs, a domain at its check point -- so the charge
# is the same whichever engine runs and whether or not a join built the index
# earlier.
# Join indexes are not charged otherwise: which ones a run builds depends on
# its plans.
function lookup_index(p, mask) {
	if (index(mask, "0") == 0)
		return
	if (!((p, mask) in index_built))
		index_build(p, mask)
	if ((p, mask) in index_charged)
		return
	index_charged[p, mask] = 1
	charge(index_keys[p, mask], index_key_bytes[p, mask])
}

# The mask of n positions that marks position k alone.
function projection_mask(n, k,   mask, i) {
	mask = ""
	for (i = 1; i <= n; i++)
		mask = mask (i == k ? "1" : "0")
	return mask
}

# The values of argv at the positions of p that mask marks, in position
# order, joined with SUBSEP.  An encoded value holds no SUBSEP, and a mask
# fixes how many values there are, so two different selections never share a
# key.
function projection_key(p, mask, argv,   key, sep, k) {
	key = ""
	sep = ""
	for (k = 1; k <= pred_arity[p]; k++) {
		if (substr(mask, k, 1) != "1")
			continue
		key = key sep argv[k]
		sep = SUBSEP
	}
	return key
}

# A join index lists, for one relation and one set of positions (a mask),
# the rows holding each combination of values at those
# positions: a bucket per combination, its rows in the order the relation
# stores them.  A bucket is therefore exactly the rows a scan of the relation
# would match on those positions, in the scan's order, and join() reads its
# length once before the loop as it reads a relation's size, so a lookup
# binds, derives and fails exactly as the scan would; only the rows it skips
# differ.  An index serves relations still being derived, so tuple_add()
# appends each new row to every index of its relation.  A negation with a _
# and a domain look values up in the same indexes (lookup_index()).
#
# Memory: per relation and mask an index holds about one entry per row, plus
# a key and a length per bucket.  The masks come from the program text, not
# the data -- the arguments of a literal bound when the plan reaches it -- so
# each relation has at most a handful of indexes, and they live for the run.

# Where positive literal i of rule r, reading relation p in full, finds its
# candidates under the current bindings: its one row when every argument is
# bound, else the bucket of its bound values; SOURCE_NONE when no row holds
# them, and SOURCE_WHOLE when nothing is bound or -I turned the indexes off.
function index_source(r, i, p,   mask, argv, key) {
	if (opt_scan)
		return SOURCE_WHOLE
	mask = bound_mask(r, i, argv)
	if (index(mask, "1") == 0)
		return SOURCE_WHOLE
	if (index(mask, "0") == 0)
		return row_source(p, argv)
	if (!((p, mask) in index_built))
		index_build(p, mask)
	key = p SUBSEP mask SUBSEP projection_key(p, mask, argv)
	if (key in index_bucket)
		return index_bucket[key]
	return SOURCE_NONE
}

# The mask of the arguments of literal i of rule r that are bound now,
# constants included; argv takes each bound argument's value at its position.
# A variable repeated within the literal and not yet bound is unbound at every
# position, and match_tuple() makes its occurrences agree.
function bound_mask(r, i, argv,   k, mask) {
	mask = ""
	for (k = 1; k <= rule_lit_arity[r, i]; k++) {
		if (term_kind[r, i, k] == 1 && !(term_val[r, i, k] in bind_has)) {
			mask = mask "0"
			continue
		}
		mask = mask "1"
		argv[k] = lit_value(r, i, k)
	}
	return mask
}

# A literal of p with every argument bound reads at most one row: the one in
# the tuple store under that key, kept in found_row.  One variable serves every
# depth, because join() reads a source's one row before it recurses, so no
# deeper lookup can overwrite it first.
function row_source(p, argv,   key) {
	key = tuple_key(p, pred_arity[p], argv)
	if (!(key in tuple_exists))
		return SOURCE_NONE
	found_row = tuple_exists[key]
	return SOURCE_ROW
}

# Built from the rows stored so far, the first time a literal asks for it;
# tuple_add() keeps it current from then on.
function index_build(p, mask,   j) {
	index_built[p, mask] = 1
	index_n[p]++
	index_mask[p, index_n[p]] = mask
	stat_indexes++
	for (j = 1; j <= pred_tuple_count[p]; j++)
		index_add(p, mask, pred_tuple[p, j])
}

# Appends tuple t of p to the bucket of its values under mask, opening the
# bucket if t is the first row with them.
function index_add(p, mask, t,   k, row, key, b) {
	for (k = 1; k <= pred_arity[p]; k++)
		row[k] = tuple_arg[t, k]
	key = p SUBSEP mask SUBSEP projection_key(p, mask, row)
	if (key in index_bucket) {
		b = index_bucket[key]
	} else {
		bucket_total++
		b = bucket_total
		index_bucket[key] = b
		bucket_n[b] = 0
		index_keys[p, mask]++
		index_key_bytes[p, mask] += byte_count(key)
		# A lookup index charges its keys at its first lookup; one
		# that comes later is charged as it opens.
		if ((p, mask) in index_charged)
			charge(1, byte_count(key))
	}
	bucket_n[b]++
	bucket_t[b, bucket_n[b]] = t
}

# How many candidates source holds for relation p now.
function source_count(source, p) {
	if (source == SOURCE_DELTA)
		return delta_n[p]
	if (source == SOURCE_WHOLE)
		return pred_tuple_count[p]
	if (source == SOURCE_ROW)
		return 1
	if (source == SOURCE_NONE)
		return 0
	return bucket_n[source]
}

# The k-th candidate of source for relation p, k at most its count.
function source_tuple(source, p, k) {
	if (source == SOURCE_DELTA)
		return delta_t[p, k]
	if (source == SOURCE_WHOLE)
		return pred_tuple[p, k]
	if (source == SOURCE_ROW)
		return found_row
	return bucket_t[source, k]
}

# = and != compare encoded values, so foo, "foo" and 42 are three distinct
# values.  <, <=, > and >= order any two values by value_cmp(), the order -s
# sorts by, so an ordering never fails.  If it could, a comparison of lone
# terms would have to wait for the end of the plan like an expression does
# (see plan_rule), or whether a run failed would depend on which partial
# bindings the engine happened to reach it with.  Only expressions fail:
# arithmetic, and text calls such as a substr position that is not an
# integer or a result longer than the text limit; and aggregates.  An
# is_symbol or is_integer of a plain term cannot (operand_total).
function eval_compare(r, i,   op, a, b, order) {
	a = operand_value(r, i, 1)
	b = operand_value(r, i, 2)
	op = rule_lit_op[r, i]
	if (op == "=")
		return a == b
	if (op == "!=")
		return a != b
	order = value_cmp(a, b)
	if (op == "<")
		return order < 0
	if (op == "<=")
		return order <= 0
	if (op == ">")
		return order > 0
	return order >= 0
}

# A literal argument as the evaluator sees it: an encoded constant, or the
# encoded value currently bound to its slot.
function lit_value(r, i, k) {
	if (term_kind[r, i, k] == 1)
		return bind_val[term_val[r, i, k]]
	return term_val[r, i, k]
}

# Operand k of comparison i: a lone term's value, or its expression's.
function operand_value(r, i, k) {
	if (term_kind[r, i, k] == 5)
		return expr_eval(term_val[r, i, k])
	return lit_value(r, i, k)
}

function head_value(r, k) {
	if (rule_head_kind[r, k] == 1)
		return bind_val[rule_head_val[r, k]]
	return rule_head_val[r, k]
}

# The head of a rule whose body succeeded.  Deduplication is the tuple
# store's, so a re-derived row costs one hash lookup and does not
# count as progress.
function emit_head(r,   p, n, k, t, argv) {
	p = rule_head_pred[r]
	n = rule_head_arity[r]
	for (k = 1; k <= n; k++)
		argv[k] = head_value(r, k)
	t = tuple_add(p, n, argv, r)
	if (!tuple_added)
		return
	eval_added++
	stat_derived_facts++
	# The row joins the next round's delta, but only where some rule in
	# this stratum scans that predicate's delta: recording it anywhere
	# else would keep the fixpoint alive for a round that reads it nowhere.
	if (delta_active && (p in delta_scan)) {
		next_n[p]++
		next_t[p, next_n[p]] = t
	}
}

# ------------------------------------------------------------ arithmetic ---
#
# Integers are doubles, and arithmetic is exact because every operand and
# every result stays within +/-(2^53 - 1) (int_exact).  + - and * take the
# double result, which IEEE arithmetic rounds correctly, so within that range
# it is the exact one, and beyond it the check fires.  / truncates toward
# zero through int(), which POSIX defines as truncation; a quotient of two
# such integers that is not itself an integer lies at least 1/|b| from the
# nearest integer, further than the double's rounding error, so int() of the
# computed quotient is the exact one.  mod is a - b * (a / b), all exact, so
# it takes the sign of the dividend; no awk's % is involved.  Adding 0 turns
# the -0 of 0 / -5 or -(0) into 0.

# The value of expression e for the current binding, as an encoded value; a
# failure stops the run at the operator or call that failed.  Each step
# pushes at most one value, so the stack never holds more than expr_n[e] of
# them.
function expr_eval(e,   stack, depth, j, op, a, b, argc) {
	depth = 0
	for (j = 1; j <= expr_n[e]; j++) {
		op = expr_op[e, j]
		if (op == "v") {
			stack[++depth] = bind_val[expr_arg[e, j]]
			continue
		}
		if (op == "c") {
			stack[++depth] = expr_arg[e, j]
			continue
		}
		if (op == "neg") {
			a = arith_operand(e, j, stack[depth], "operand of '-'")
			stack[depth] = value_encode("n", -a + 0)
			continue
		}
		if (op in FUNCTION_ARITY) {
			argc = expr_arg[e, j]
			depth -= argc - 1
			stack[depth] = call_apply(e, j, op, stack, depth, argc)
			continue
		}
		a = arith_operand(e, j, stack[depth - 1],
			"operand of '" op "'")
		b = arith_operand(e, j, stack[depth], "operand of '" op "'")
		a = arith_apply(e, j, op, a, b)
		stack[--depth] = value_encode("n", a)
	}
	return stack[1]
}

# The number an encoded value holds, or a failure naming its role (what)
# when it is not an integer: a symbol or a string from the data or from a
# call.
function arith_operand(e, j, v, what) {
	if (substr(v, 1, 1) != "n")
		fail(e, j, what " is the " value_noun(v))
	return substr(v, 3) + 0
}

# a op b for two exact integers, or a failure.
function arith_apply(e, j, op, a, b,   q, x) {
	if (op == "/" || op == "mod") {
		if (b == 0)
			fail(e, j, "division by zero: " number_text(a) " " op " " \
				number_text(b))
		q = int(a / b)
		if (op == "/")
			return q + 0
		return (a - b * q) + 0
	}
	if (op == "+")
		x = a + b
	else if (op == "-")
		x = a - b
	else
		x = a * b
	if (!int_exact(x))
		fail(e, j, "integer overflow: " number_text(a) " " op " " \
			number_text(b))
	return x + 0
}

# -------------------------------------------------------- text functions ---
#
# The functions work on the text of a value: a string's bytes, a symbol's
# spelling, or an integer's spelling as number_text() writes it.  init()
# refuses a locale in which length(), substr() and index() would count
# characters, and parse_call() one in which toupper() and tolower() would map
# more than the ASCII letters, so the awk built-ins below count and map
# bytes.  The awks disagree on substr() with a start before 1, so
# text_substr() clips the range itself and passes only positions inside the
# string; text_index() answers for an empty needle itself, which the awks
# also disagree on.

# The result of call op, step j of expression e, over the argc values at
# stack[base] on, as an encoded value.
function call_apply(e, j, op, stack, base, argc,   a, b) {
	if (op == "cat")
		return text_cat(e, j, stack, base, argc)
	a = stack[base]
	b = stack[base + 1]
	if (op == "length")
		return value_encode("n", byte_count(value_text(a)))
	if (op == "upper")
		return text_result(e, j, toupper(value_text(a)))
	if (op == "lower")
		return text_result(e, j, tolower(value_text(a)))
	if (op == "substr")
		return text_substr(e, j, a, b, stack[base + 2])
	if (op == "index")
		return text_index(a, b)
	if (op == "hex")
		return text_radix(e, j, op, 16, HEX_WIDTH_MAX, a, b)
	if (op == "oct")
		return text_radix(e, j, op, 8, OCT_WIDTH_MAX, a, b)
	if (op == "symbol")
		return text_symbol(e, j, a)
	if (op == "is_symbol")
		return value_encode("n", spells_symbol(a))
	if (op == "integer")
		return text_integer(e, j, a)
	if (op == "is_integer")
		return value_encode("n", spells_integer(a))
	if (op == "matches")
		return value_encode("n", pattern_match(b, value_text(a)))
	if (op == "band" || op == "bor" || op == "bxor")
		return bits_logic(e, j, op, a, b)
	if (op == "shl" || op == "shr")
		return bits_shift(e, j, op, a, b)
	# min and max take the order comparisons use, so they apply to any
	# two values: an integer is below every symbol, a symbol below every
	# string.
	if (op == "min")
		return value_cmp(a, b) <= 0 ? a : b
	# The parser admits only the functions of FUNCTION_ARITY, so op is max.
	return value_cmp(a, b) >= 0 ? a : b
}

function value_text(v) {
	return value_decode(substr(v, 3))
}

# The length of string s.  The concatenation makes s a string to every awk,
# where a bare name in length() could be read as an array.
function byte_count(s) {
	return length(s "")
}

# A computed string, or a failure past the text limit.  upper(), lower() and
# substr() cannot lengthen their argument, but a symbol or a string literal
# may itself be longer than the limit.
function text_result(e, j, s) {
	if (byte_count(s) > TEXT_LIMIT)
		text_too_long(e, j)
	return value_encode("q", s)
}

function text_too_long(e, j) {
	fail(e, j, "string longer than " TEXT_LIMIT " bytes")
}

# The texts of the argc values at stack[base] on, joined; their lengths are
# added first, so that a result past the limit is never built.
function text_cat(e, j, stack, base, argc,   part, k, total, s) {
	total = 0
	for (k = 0; k < argc; k++) {
		part[k] = value_text(stack[base + k])
		total += byte_count(part[k])
	}
	if (total > TEXT_LIMIT)
		text_too_long(e, j)
	s = ""
	for (k = 0; k < argc; k++)
		s = s part[k]
	return value_encode("q", s)
}

# The bytes of v's text at positions start to start + count - 1 that exist.
# Both bounds lie within +/-(2^53 - 1), so the end is exact wherever it could
# fall inside the text, and inexact only where it is far past the end, and
# so is clipped either way.
function text_substr(e, j, v, start_v, count_v,   t, start, count, first,
    last) {
	start = arith_operand(e, j, start_v, "position of substr")
	count = arith_operand(e, j, count_v, "length of substr")
	t = value_text(v)
	first = start
	if (first < 1)
		first = 1
	last = start + count - 1
	if (last > byte_count(t))
		last = byte_count(t)
	if (last < first)
		return value_encode("q", "")
	return text_result(e, j, substr(t, first, last - first + 1))
}

# The symbol spelled by v, a symbol or a string that spells one.  A string
# must be a word the lexer reads as a symbol, no longer than a word may be,
# so that every symbol this yields could be written in a program and joins
# the stated one of the same spelling.
function text_symbol(e, j, v,   tag) {
	if (spells_symbol(v))
		return value_encode("s", value_text(v))
	tag = substr(v, 1, 1)
	if (tag != "q")
		fail(e, j, "value of symbol is the " value_noun(v))
	# A string over the text limit is not quoted back, so one bad value
	# cannot make a diagnostic line that long.
	if (byte_count(value_text(v)) > TEXT_LIMIT)
		fail(e, j, "value of symbol is a string longer than " \
			TEXT_LIMIT " bytes")
	fail(e, j, "value of symbol is the " value_noun(v) \
		", not the spelling of a symbol")
}

# 1 when symbol() accepts v, a symbol or a string that spells one, else 0,
# so that a rule can test a computed name before it asks symbol() for it.
function spells_symbol(v,   tag, t) {
	tag = substr(v, 1, 1)
	if (tag == "s")
		return 1
	if (tag != "q")
		return 0
	t = value_text(v)
	return byte_count(t) <= TEXT_LIMIT && word_kind(t) == "IDENT"
}

# The integer v holds or spells: an integer, which is its own value, or a
# string the lexer would read as an integer literal, with a "-" directly
# before it or not (see spelled_value()).  Only a string is checked against
# the range arithmetic takes; every stored integer already lies within it.
function text_integer(e, j, v,   tag, t, x) {
	tag = substr(v, 1, 1)
	if (tag == "n")
		return v
	if (tag == "s")
		fail(e, j, "value of integer is the " value_noun(v))
	t = value_text(v)
	x = spelled_value(t)
	if (x >= 0 && x <= INT_EXACT_MAX)
		return value_encode("n", substr(t, 1, 1) == "-" ? -x : x)
	if (x > INT_EXACT_MAX) {
		# Digits over the text limit are not quoted back, so one bad value
		# cannot make a diagnostic line that long.
		if (byte_count(t) > TEXT_LIMIT)
			fail(e, j, "value of integer is a string of digits longer " \
				"than " TEXT_LIMIT " bytes, outside the exact integer range")
		fail(e, j, "value of integer is the " value_noun(v) \
			", outside the exact integer range")
	}
	if (byte_count(t) > TEXT_LIMIT)
		fail(e, j, "value of integer is a string longer than " \
			TEXT_LIMIT " bytes")
	fail(e, j, "value of integer is the " value_noun(v) \
		", not the spelling of an integer")
}

# 1 when integer() accepts v, an integer or a string that spells one, else 0,
# so that a rule can test a computed text before it converts it.
function spells_integer(v,   tag, x) {
	tag = substr(v, 1, 1)
	if (tag == "n")
		return 1
	if (tag != "q")
		return 0
	x = spelled_value(value_text(v))
	return x >= 0 && x <= INT_EXACT_MAX
}

# The first position of t's text in v's text: 1 for an empty t, 0 if absent.
function text_index(v, t,   needle) {
	needle = value_text(t)
	if (needle == "")
		return value_encode("n", 1)
	return value_encode("n", index(value_text(v), needle))
}

# The lowercase digits of v in base, padded with zeros on the left to at
# least width_v digits: hex with base 16, oct with base 8, name the call's.
# The digits come from repeated division rather than printf("%x") or
# printf("%o"), which POSIX defines only on the C int range: below 2^53, a
# division by a power of two and int() of the quotient are exact, so every
# awk spells them alike.
function text_radix(e, j, name, base, width_max, v, width_v,   x, width,
    digits, d) {
	x = ranged_operand(e, j, v, "value of " name, 0, INT_EXACT_MAX)
	width = ranged_operand(e, j, width_v, "width of " name, 1, width_max)
	digits = ""
	do {
		d = x - base * int(x / base)
		digits = substr(RADIX_DIGITS, d + 1, 1) digits
		x = int(x / base)
	} while (x > 0)
	while (byte_count(digits) < width)
		digits = "0" digits
	return text_result(e, j, digits)
}

# The integer an encoded value holds, or a failure naming its role (what)
# when it is no integer from low to high: an argument of hex, or of a bit
# operation, that only a range makes meaningful.  One message covers both
# ends of the range, since a too-small and a too-large value need the same
# fix.  A string is refused even when it spells an integer, which integer()
# converts.
function ranged_operand(e, j, v, what, low, high,   msg) {
	msg = range_fault(v, what, low, high)
	if (msg != "")
		fail(e, j, msg)
	return substr(v, 3) + 0
}

# What is wrong with encoded value v in its role (what), when it is no
# integer from low to high, or "" when it is one.  A call and a fold report
# a failure at different places, so each passes this to its own.
function range_fault(v, what, low, high,   x) {
	if (substr(v, 1, 1) != "n")
		return what " is the " value_noun(v)
	x = substr(v, 3) + 0
	if (x < low || x > high)
		return what " is " number_text(x) ", not from " \
			number_text(low) " to " number_text(high)
	return ""
}

# -------------------------------------------------------------- patterns ---
#
# matches(S, P) asks whether the whole of S's text matches pattern P.  P is
# a string literal, compiled when the program is read, so a malformed
# pattern is a syntax error and a call never fails.  The pattern language
# is the engine's own rather than the awk's regular expressions, whose
# syntax the awks do not agree on ({n} is missing from some mawk builds).
# It has no groups, alternation or anchors, and refuses ( ) | ^ $ unescaped
# so that a later extension cannot change what a pattern matches.
#
# A compiled pattern is a sequence of items, each one byte of a class
# repeated a counted number of times, kept under the pattern's encoded
# value v:
#
#	pat_items[v]		its number of items
#	pat_neg[v, k]		1 when item k takes a byte outside its class
#	pat_ranges[v, k]	the number of ranges in item k's class
#	pat_from[v, k, m], pat_to[v, k, m]	the first and last byte of
#				range m
#	pat_low[v, k], pat_high[v, k]	the bounds of its count; a high
#				of -1 has no bound
#
# A literal byte is a class of one range of one byte, and "." the negation
# of an empty class.  The ranges compare one-byte strings, which init()
# requires the awk to order bytewise.

# The pattern argument of a matches call, the steps of e from "at" on,
# which begins at (ln, col): it must be a single step pushing a string.
function pattern_arg(e, at, ln, col,   v) {
	if (expr_n[e] != at || expr_op[e, at] != "c" ||
	    substr(expr_arg[e, at], 1, 1) != "q")
		die(source_where(ln, col), "syntax error: the pattern of " \
			"matches is written as a string literal")
	v = expr_arg[e, at]
	if (!(v in pat_items))
		pattern_compile(v, ln, col)
}

function pattern_compile(v, ln, col,   p, len, i, c, k, counted) {
	p = value_decode(substr(v, 3))
	len = byte_count(p)
	k = 0
	# Whether a count here would follow one, or start the pattern.
	counted = 1
	for (i = 1; i <= len; i++) {
		c = substr(p, i, 1)
		if (index("?*+{", c) > 0) {
			if (counted)
				pattern_error(ln, col, p, "nothing to repeat " \
					"at byte " i)
			i = pattern_count(v, k, p, i, ln, col)
			counted = 1
			continue
		}
		if (index("]}()|^$", c) > 0)
			pattern_error(ln, col, p, "'" c "' at byte " i \
				" must be escaped")
		k++
		pat_neg[v, k] = 0
		pat_ranges[v, k] = 0
		pat_low[v, k] = 1
		pat_high[v, k] = 1
		counted = 0
		if (c == ".") {
			pat_neg[v, k] = 1
			continue
		}
		if (c == "[") {
			i = pattern_class(v, k, p, i, ln, col)
			continue
		}
		if (c == "\\") {
			if (i == len)
				pattern_escapes_nothing(ln, col, p, i)
			c = substr(p, ++i, 1)
		}
		pattern_range(v, k, c, c)
	}
	pat_items[v] = k
}

function pattern_range(v, k, from, to,   m) {
	m = ++pat_ranges[v, k]
	pat_from[v, k, m] = from
	pat_to[v, k, m] = to
}

# The class whose "[" is byte "at" of pattern p, as item k; returns the
# position of its "]".  A "-" is a range between the bytes on either side,
# so one first or last is a byte of its own.
function pattern_class(v, k, p, at, ln, col,   i, lo, lo_at, hi, c) {
	i = at + 1
	if (substr(p, i, 1) == "^") {
		pat_neg[v, k] = 1
		i++
	}
	if (substr(p, i, 1) == "]")
		pattern_error(ln, col, p, "class at byte " at " is empty")
	for (;;) {
		if (substr(p, i, 1) == "]")
			return i
		lo_at = i
		lo = pattern_class_byte(p, i, at, ln, col)
		i = pattern_after
		hi = lo
		c = substr(p, i + 1, 1)
		if (substr(p, i, 1) == "-" && c != "]" && c != "") {
			hi = pattern_class_byte(p, i + 1, at, ln, col)
			i = pattern_after
			if (hi < lo)
				pattern_error(ln, col, p, "range at byte " \
					lo_at " runs backwards")
		}
		pattern_range(v, k, lo, hi)
	}
}

# The byte at position i of the class whose "[" is byte "at" of pattern p,
# taking a "\" with the byte after it; pattern_after is then the position
# that follows.
function pattern_class_byte(p, i, at, ln, col,   c) {
	c = substr(p, i, 1)
	if (c == "")
		pattern_error(ln, col, p, "'[' at byte " at " is not closed")
	pattern_after = i + 1
	if (c != "\\")
		return c
	c = substr(p, i + 1, 1)
	if (c == "")
		pattern_escapes_nothing(ln, col, p, i)
	pattern_after = i + 2
	return c
}

# The count at byte "at" of pattern p, for item k; returns the position of
# its last byte.  A bound is an integer, so it must lie in the exact range.
function pattern_count(v, k, p, at, ln, col,   c, i, lo, hi) {
	c = substr(p, at, 1)
	if (c != "{") {
		pat_low[v, k] = (c == "+") ? 1 : 0
		pat_high[v, k] = (c == "?") ? 1 : -1
		return at
	}
	i = at + 1
	lo = pattern_digits(p, i)
	i += byte_count(lo)
	hi = lo
	if (substr(p, i, 1) == ",") {
		i++
		hi = pattern_digits(p, i)
		i += byte_count(hi)
	}
	if (lo == "" || substr(p, i, 1) != "}")
		pattern_error(ln, col, p, "count at byte " at " is malformed")
	if (!pattern_bound(lo) || (hi != "" && !pattern_bound(hi)))
		pattern_error(ln, col, p, "count at byte " at " is outside " \
			"the exact integer range")
	pat_low[v, k] = lo + 0
	pat_high[v, k] = (hi == "") ? -1 : hi + 0
	if (hi != "" && hi + 0 < lo + 0)
		pattern_error(ln, col, p, "count at byte " at " runs backwards")
	return i
}

# The run of decimal digits at position i of p, perhaps empty.
function pattern_digits(p, i,   j, c) {
	for (j = i; ; j++) {
		c = substr(p, j, 1)
		if (c == "" || index("0123456789", c) == 0)
			break
	}
	return substr(p, i, j - i)
}

# Whether the digits d spell an integer in the exact range.  Every integer
# of more than 16 digits is outside it, and the awk's conversion of 16 or
# fewer rounds any value past the range to 2^53 or more.
function pattern_bound(d) {
	return byte_count(d) <= 16 && int_exact(d + 0)
}

function pattern_escapes_nothing(ln, col, p, i) {
	pattern_error(ln, col, p, "'\\' at byte " i " escapes nothing")
}

function pattern_error(ln, col, p, msg) {
	die(source_where(ln, col), "syntax error: pattern " text_quote(p) \
		": " msg)
}

# Whether text s matches compiled pattern v, as 1 or 0.  reach[t, q] says
# whether the items so far can end at position q of s, after its first q
# bytes; before the first item only 0 is reached.  An item takes a reached
# position p on to q when every byte from p + 1 to q is of its class and
# its count admits q - p.  Sweeping q upward, run is the least p from which
# every byte up to q is of the class, so q is reached when some reached p
# lies from max(run, q - high) to q - low, and below[], the number of
# reached positions under each, answers that in one subtraction.  Each item
# is one pass over s whatever the pattern, so there is no backtracking to
# blow up, and the match ends early once no position is reached.
function pattern_match(v, s,   len, bytes, reach, below, t, u, q, k, low,
    high, run, from, to, any) {
	len = byte_count(s)
	for (q = 1; q <= len; q++)
		bytes[q] = substr(s, q, 1)
	t = 0
	reach[t, 0] = 1
	for (q = 1; q <= len; q++)
		reach[t, q] = 0
	for (k = 1; k <= pat_items[v]; k++) {
		u = 1 - t
		low = pat_low[v, k]
		high = pat_high[v, k]
		run = 0
		any = 0
		below[0] = 0
		for (q = 0; q <= len; q++) {
			below[q + 1] = below[q] + reach[t, q]
			if (q > 0 && !pattern_takes(v, k, bytes[q]))
				run = q
			from = run
			if (high >= 0 && q - high > from)
				from = q - high
			to = q - low
			reach[u, q] = (to >= from && below[to + 1] > below[from])
			any += reach[u, q]
		}
		if (!any)
			return 0
		t = u
	}
	return reach[t, len]
}

# Whether item k of pattern v takes byte c.
function pattern_takes(v, k, c,   m) {
	for (m = 1; m <= pat_ranges[v, k]; m++)
		if (c >= pat_from[v, k, m] && c <= pat_to[v, k, m])
			return !pat_neg[v, k]
	return pat_neg[v, k]
}

# --------------------------------------------------------- bit operations ---
#
# band, bor, bxor, shl and shr work on an integer itself, as a row of 53
# bits, not on its text.  No awk has portable bit operators (gawk's and() and
# the like are missing from the others, and mawk refuses to load a program
# that calls one), so the bits come from arithmetic that stays exact: every
# operand is from 0 to 2^53 - 1, a division by a power of two only changes a
# double's exponent, and int() of a quotient that is not negative rounds it
# down.  Negative operands are refused rather than read as two's
# complement, which would need a word width that an integer here does not
# have.  band and shr give at most their first operand, and bor and bxor
# only bits below 2^53, so shl's is the one result that can leave the exact
# range, and the only one that int_exact() checks.

# The AND of a and b, from 0 to 2^53 - 1, one hexadecimal digit of each at a
# time through NIBBLE_AND, which costs a quarter of the rounds of a loop over
# single bits.  The loop stops when either operand runs out of digits, so a
# wide value against a small mask costs only the mask's digits.  Every
# partial result is at most min(a, b), and shift is at most 52 while it is
# used, so each product and sum is exact.
function bits_and(a, b,   r, shift, ha, hb) {
	r = 0
	shift = 0
	while (a > 0 && b > 0) {
		ha = int(a / 16)
		hb = int(b / 16)
		r += POW2[shift] * NIBBLE_AND[a - 16 * ha, b - 16 * hb]
		a = ha
		b = hb
		shift += 4
	}
	return r
}

# The OR of a and b: the bits of a, and those of b that a lacks.  The two
# addends share no bit, so their sum is below 2^53; a + b - n would first
# form a + b, which can pass 2^53 and round.
function bits_or(a, b) {
	return a + (b - bits_and(a, b))
}

# band, bor or bxor (op) of encoded values a_v and b_v.  The exclusive OR is
# the bits only a has plus those only b has, both counted from the AND.
function bits_logic(e, j, op, a_v, b_v,   a, b, n) {
	a = ranged_operand(e, j, a_v, "first operand of " op, 0, INT_EXACT_MAX)
	b = ranged_operand(e, j, b_v, "second operand of " op, 0, INT_EXACT_MAX)
	if (op == "bor")
		return value_encode("n", bits_or(a, b))
	n = bits_and(a, b)
	if (op == "band")
		return value_encode("n", n)
	return value_encode("n", (a - n) + (b - n))
}

# shl or shr (op) of encoded value x_v by count n_v.  shr drops the bits it
# shifts out.  The product shl forms is exact even past 2^53, since a
# product with a power of two never rounds, so int_exact() sees the true
# result and refuses one that a set bit would carry out of range, 2^53
# itself included.
function bits_shift(e, j, op, x_v, n_v,   x, n, r) {
	x = ranged_operand(e, j, x_v, "value of " op, 0, INT_EXACT_MAX)
	n = ranged_operand(e, j, n_v, "count of " op, 0, SHIFT_MAX)
	if (op == "shr")
		return value_encode("n", int(x / POW2[n]))
	r = x * POW2[n]
	if (!int_exact(r))
		fail(e, j, "integer overflow: shl(" number_text(x) ", " \
			number_text(n) ")")
	return value_encode("n", r)
}

# ------------------------------------------------------------- aggregates ---
#
# "V = reducer { group }" folds the solutions of its group, for one binding
# of its shared slots, the variables it has in common with the body outside
# the braces.  The group is joined as a body is: each solution is one
# combination of matched tuples, one per positive atom, that passes the
# group's tests.  Every relation the group reads gives a negative edge, so
# it is complete before the aggregate runs, and each atom reads the tuples
# that match its bound arguments through the index join() would use for
# those positions, or the whole relation under -I or when nothing is bound.
# Both give the same tuples, so the solutions a fold sees depend on the
# relations alone, not on the engine or -I.  A fold's result is therefore
# fixed for the run, and is kept per aggregate and shared values (agg_memo),
# a cell each; each new set of shared values joins its group once.  Every
# tuple examined is a step.  Folds never nest, so one set of accumulators
# serves them all.
#
# A fold is a bag over the solutions, not a set of the reducer's values: two
# solutions that give one value count twice in count and sum, and appear
# twice in join.  The results do not depend on the order the tuples are
# stored in, which the engines differ on: count and sum are order-free (see
# agg_sum_add()), and so is bor, since OR is commutative and associative and
# never leaves the range of its operands; min and max take the order
# comparisons use, and join sorts its values by that order before it joins
# them.

# Literal i, aggregate a, for the current binding: assigns its result or
# tests it against the bound one.  min or max over no tuple has no value,
# and drops the binding.
function join_aggregate(r, n, pos, i,   v, s) {
	v = agg_value(r, i)
	if (v == "")
		return
	s = term_val[r, i, 1]
	if (!((r, i) in lit_assign)) {
		if (bind_val[s] == v)
			join(r, n, pos + 1)
		return
	}
	bind_val[s] = v
	bind_has[s] = 1
	join(r, n, pos + 1)
	delete bind_has[s]
}

# The result of the aggregate at literal i for the current values of its
# shared slots, folding its group the first time.  An encoded value holds no
# SUBSEP, so the key spells one binding only.
function agg_value(r, i,   a, key, k) {
	a = lit_agg[r, i]
	key = a
	for (k = 1; k <= agg_shared_n[a]; k++)
		key = key SUBSEP bind_val[agg_shared[a, k]]
	if (key in agg_memo) {
		stat_memo_hits++
		return agg_memo[key]
	}
	grow(agg_memo, key, agg_fold(r, i, a))
	return agg_memo[key]
}

# Folds the group of aggregate a, written at literal i: its encoded result,
# or "" for none.  The group runs through join(), whose leaf feeds the
# reducer while fold_agg names the aggregate; folds never nest, so one
# global serves.  The relations a group reads are complete before it first
# runs, so its plan is made then and kept (agg_plan), and only copied back
# into plan[] for each later fold.
function agg_fold(r, i, a,   n, k) {
	stat_folds++
	agg_count = 0
	agg_low = agg_mid = agg_high = 0
	agg_bits = 0
	agg_best = ""
	agg_bytes = 0
	if (!(a in agg_plan_n)) {
		agg_plan_n[a] = plan_group(r, a)
		for (k = rule_body_n[r] + 1; k <= agg_plan_n[a]; k++)
			agg_plan[a, k] = plan[k]
	}
	n = agg_plan_n[a]
	for (k = rule_body_n[r] + 1; k <= n; k++)
		plan[k] = agg_plan[a, k]
	fold_agg = a
	join(r, n, rule_body_n[r] + 1)
	fold_agg = 0
	return agg_result(r, i, a)
}

# Adds value v, the reducer's variable for the solution just reached, to the
# fold of aggregate a; count has no variable and reads only the count.
function agg_add(r, i, a, v,   fn, msg) {
	agg_count++
	fn = agg_fn[a]
	if (fn == "sum") {
		agg_sum_add(r, i, v)
	} else if (fn == "bor") {
		msg = range_fault(v, "operand of bor", 0, INT_EXACT_MAX)
		if (msg != "")
			agg_fail(r, i, msg)
		agg_bits = bits_or(agg_bits, substr(v, 3) + 0)
	} else if (fn == "join") {
		agg_bytes += byte_count(value_text(v))
		if (agg_count > 1)
			agg_bytes += byte_count(agg_sep[a])
		if (agg_bytes > TEXT_LIMIT)
			agg_fail(r, i, "string longer than " TEXT_LIMIT " bytes")
		# The values a join holds for its sort are charged as a
		# query's rows are, a cell and the value's bytes each; a
		# fold runs once per memo key under both engines, so this
		# too is the same whichever engine runs.
		agg_item[agg_count] = v
		charge(1, length(agg_item[agg_count]))
		sort_order_agg[agg_count] = agg_count
		agg_rank[agg_count, 1] = value_rank(v)
		agg_key[agg_count, 1] = value_key(v)
	} else if (fn == "min") {
		if (agg_best == "" || value_cmp(v, agg_best) < 0)
			agg_best = v
	} else if (fn == "max") {
		if (agg_best == "" || value_cmp(v, agg_best) > 0)
			agg_best = v
	}
}

# A sum must be exact and must not depend on the order the tuples come in,
# so no partial sum may round, though one may pass 2^53 on its way to a
# total within range.  Each value x, an exact integer, is split into limbs
# of base SUM_LIMB = 2^26, x = c * 2^52 + h * 2^26 + l with h and l in
# [0, 2^26), and the limbs are added apart, a carry moving up after each
# addition.  agg_low and agg_mid then stay below 2^26 and agg_high grows by
# at most 3 a tuple, so every limb is exact; only the total is checked
# against the exact range (agg_result()).
function agg_sum_add(r, i, v,   x, c, h, l) {
	if (substr(v, 1, 1) != "n")
		agg_fail(r, i, "operand of sum is the " value_noun(v))
	x = substr(v, 3) + 0
	h = floor_div(x, SUM_LIMB)
	l = x - h * SUM_LIMB
	c = floor_div(h, SUM_LIMB)
	h -= c * SUM_LIMB
	agg_low += l
	agg_mid += h
	agg_high += c
	c = floor_div(agg_low, SUM_LIMB)
	agg_low -= c * SUM_LIMB
	agg_mid += c
	c = floor_div(agg_mid, SUM_LIMB)
	agg_mid -= c * SUM_LIMB
	agg_high += c
}

# x / d rounded down, for an exact integer x and a power of two d, where
# x / d is itself exact; int() truncates toward zero instead.
function floor_div(x, d,   q) {
	q = int(x / d)
	if (q * d > x)
		q--
	return q
}

# The fold's result once every tuple is in.  A sum's total is exact while
# agg_high is within [-2, 1], and beyond that its magnitude reaches 2^53,
# however it rounds, so int_exact() decides it either way.
function agg_result(r, i, a,   fn, total, k, text) {
	fn = agg_fn[a]
	if (fn == "count")
		return value_encode("n", agg_count)
	if (fn == "min" || fn == "max")
		return agg_best
	if (fn == "bor")
		return value_encode("n", agg_bits)
	if (fn == "sum") {
		total = agg_mid * SUM_LIMB + agg_low
		total += agg_high * SUM_LIMB * SUM_LIMB
		if (!int_exact(total))
			agg_fail(r, i, "sum leaves the exact integer range")
		return value_encode("n", total + 0)
	}
	rows_sort(sort_order_agg, agg_rank, agg_key, agg_count, 1)
	text = ""
	for (k = 1; k <= agg_count; k++)
		text = text (k > 1 ? agg_sep[a] : "") \
			value_text(agg_item[sort_order_agg[k]])
	array_clear(agg_item)
	array_clear(sort_order_agg)
	array_clear(agg_rank)
	array_clear(agg_key)
	array_clear(merge_tmp)
	return value_encode("q", text)
}

# A fold that fails stops the run at its aggregate, literal i.  Whether it
# fails depends on the group's tuples alone, not on their order or the
# engine: a sum on its operands and its total, a bor on its operands, and a
# join on its length, which only grows.  But a sum or a bor stops at the
# first bad operand it meets, in the order the tuples are stored, which the
# engines differ on, so when several are bad, which one is named may depend
# on the engine.
function agg_fail(r, i, msg) {
	die(source_where(rule_lit_line[r, i], rule_lit_col[r, i]),
		"error: " msg)
}

# -------------------------------------------------------------- failures ---
#
# A failure stops the run at the first binding that fails, like any other
# error, at the operator that failed: step j of expression e, or at an
# aggregate (agg_fail()).  Both engines fail on the same programs,
# because a fallible literal runs last in its body (see plan_rule), but they
# reach bindings in different orders, so when several bindings fail, which
# one is reported may depend on the engine and on -I.

function fail(e, j, msg) {
	die(source_where(expr_line[e, j], expr_col[e, j]),
	    "error: " msg)
}

# ----------------------------------------------------------- constraints ---
#
# Constraints run after the last stratum and before any query, so a violated
# one leaves stdout empty.  Unlike every other error, a violation does not
# stop the run at the first: it is a fact about the data rather than a
# mistake in the program, and the point of a constraint is to list every bad
# row in one run.  So every constraint runs, every violating row is
# reported, and only then does the run fail.  -W has no say here: a
# violation is an error already.

# Returns the number of violations; END turns any into status 1 after
# skipping the queries, and still prints the dump and the statistics, since
# evaluation did finish.  Arithmetic that fails in a constraint's body stops
# the run there, like any other failure.
function run_constraints(   c, violations) {
	violations = 0
	for (c = 1; c <= constraint_n; c++)
		violations += constraint_check(constraint_rule[c])
	return violations
}

# Reports each row that satisfies constraint r and returns how many there
# were.  The rows come out in the typed order of -s, so the report is the same
# under both engines and every awk.  A constraint with no named variables
# has at most one row and says only that it is violated.
function constraint_check(r,   rows, i) {
	limit_at_statement(r, "")
	query_find(r, 1)
	if (query_ground) {
		if (query_rows > 0)
			violation_print(r, 0)
		return query_rows > 0
	}
	rows_sort(sort_order, sort_rank, sort_key, found_n, rule_head_arity[r])
	for (i = 1; i <= found_n; i++)
		violation_print(r, sort_order[i])
	rows = found_n
	found_clear()
	return rows
}

# One violation of constraint r, by found row id (0 for a constraint with no
# named variables): "constraint violated: X=1, Y=2", with the label after
# "constraint" when there is one, so that a single pattern finds both.
function violation_print(r, id,   line, sep, k) {
	line = "constraint"
	if (rule_label[r] != "")
		line = line " " rule_label[r]
	line = line " violated"
	sep = ": "
	for (k = 1; k <= rule_head_arity[r]; k++) {
		line = line sep rule_var_name[r, rule_head_val[r, k]] "=" \
			format_value(found_val[id, k])
		sep = ", "
	}
	stderr_line(source_where(rule_line[r], rule_col[r]) ": error: " line)
}

# --------------------------------------------------------------- queries ---
#
# Queries run after the fixpoint, in source order with any -q queries last.
# A query never restricts what is computed -- every relation is materialised
# in full first, with no magic-sets rewriting.  A query joins exactly like a
# rule; only the leaf differs, in emitting a row instead of inserting a tuple.

function run_queries(   q) {
	for (q = 1; q <= query_n; q++) {
		# A blank line between blocks, so several results stay
		# distinguishable.
		limit_at_statement(query_rule[q], "")
		if (q > 1)
			row_print("")
		query_run(query_rule[q])
	}
}

# Everything a query prints, each row and the blank line between blocks,
# goes through row_print(), because -n, -E and a dump run have to suppress
# the lot.  Rows come out in the order the evaluator reached them, which is
# unspecified and which the two engines genuinely differ on -- so letting
# them into a dump would make two engines that agree on the whole model
# look as though they disagreed.
# The queries still run under AWKLOG_DUMP, so that a dump run takes the same
# path as the run it stands for: the constraints before them still decide
# its exit status, and the queries, printing nothing, cannot change it or a
# relation.
function row_print(line) {
	if (query_output)
		output_add(line)
}

# Standard output is all or nothing.  Rows and the dump are only collected
# here, and output_write(), the one writer of standard output, prints them as
# END's last step, so that a run stopped by an error or a failure in a later
# query writes no row at all.  The cost is that output does not stream: it is
# held in memory until the run is done.
function output_add(line) {
	grow(out_line, ++out_n, line)
}

function output_write(   j) {
	for (j = 1; j <= out_n; j++)
		print out_line[j]
}

function query_run(r,   i) {
	# Under -s the rows are kept and sorted once the last is in, since no
	# order can be decided before then -- unless nothing will be printed.
	query_find(r, opt_sort && query_output)
	# No columns means a ground query -- including one whose only
	# variables are anonymous, since those are never projected -- and a
	# ground query answers true or false.
	if (query_ground) {
		row_print(query_rows > 0 ? "true" : "false")
		return
	}
	# Each query is sorted on its own, so the blank-line-separated blocks
	# stay intact.
	if (found_keep) {
		rows_sort(sort_order, sort_rank, sort_key, found_n,
			rule_head_arity[r])
		for (i = 1; i <= found_n; i++)
			row_print(row_format(found_val, sort_order[i],
			    rule_head_arity[r]))
		found_clear()
	}
}

# Runs the body of query r against the finished relations.  Its rows go to
# query_emit(), which prints each one at once or, when keep is set, keeps it
# in the found rows for the caller.  query_rows counts the rows found, and a
# ground query stops at the first.
function query_find(r, keep,   n) {
	array_clear(query_seen)
	# Belt and braces: join() unbinds at every level on the way out, the
	# ground short-circuit included, so this is already empty.  A query
	# must not inherit a binding from anything.
	array_clear(bind_has)
	query_rows = 0
	query_ground = (rule_head_arity[r] == 0)
	found_keep = keep
	found_n = 0
	join_stop = 0
	# A query scans complete relations, never a delta: evaluation has
	# finished, and delta_lit is left pointing at whatever body position
	# the last rule run designated.
	delta_lit = 0
	negation_indexes(r)
	n = plan_rule(r, 0)
	join(r, n, 1)
	# Cleared on the way out too: a ground query leaves the flag set, and
	# the next query reads the same flag inside join().
	join_stop = 0
}

# Columns are the named variables in order of first appearance.
# Two bindings of the anonymous variables can project one row, so rows are
# deduplicated on their encoded values rather than on the printed text: a
# symbol and a string can print alike in text format and are still distinct.
function query_emit(r,   k, n, key, vals) {
	query_rows++
	# A ground query stops at its first row, unless arithmetic in it may
	# fail: which bindings an engine meets before that row depends on the
	# order it stored the rows in, and so would whether the run fails.
	if (query_ground) {
		if (rule_fallible_n[r] == 0)
			join_stop = 1
		return
	}
	n = rule_head_arity[r]
	key = ""
	# The row is row 1 of vals, the shape found_add() and row_format() read.
	for (k = 1; k <= n; k++) {
		vals[1, k] = bind_val[rule_head_val[r, k]]
		key = key SUBSEP vals[1, k]
	}
	if (key in query_seen)
		return
	grow(query_seen, key, 1)
	if (found_keep) {
		found_add(vals, n)
		return
	}
	# A row nobody will see is not worth formatting; it has been counted
	# and deduplicated above, which is all -v and a ground query need.
	if (!query_output)
		return
	row_print(row_format(vals, 1, n))
}

# A sorted query's rows are dropped once printed rather than held until
# the run ends.
function found_clear() {
	array_clear(found_val)
	sort_clear()
	found_n = 0
}

# ----------------------------------------------------------------- order ---
#
# One total order over values, which both -s and the orderings <, <=, > and
# >= use, through key_cmp(), so that the two cannot drift apart.  -s sorts
# rows by their values, not by their printed text, so that 9 comes before 10
# and a symbol never sorts by how it happens to look.  The order is relic's:
#
#	- across types, integers before symbols before strings;
#	- integers numerically;
#	- symbols by spelling and strings by contents, bytewise as unsigned
#	  bytes, a prefix before any longer value.
#
# Rows compare column by column from the first.  Found rows are distinct, and
# two distinct rows differ in some column, so the order is total and the
# output does not depend on the order evaluation found them in: it is the
# same under both engines and under every awk.
#
# POSIX awk has no sort function, so rows_sort() is a bottom-up merge sort
# over row numbers: O(n log n) comparisons, each a step against the step
# limit, and no recursion for a large result to drive deep.  It sorts rows
# by the ranks and keys its caller passes, one per column, worked out once
# per row rather than at every comparison: a query's or a constraint's in
# sort_rank[] and sort_key[]; the relation dump's lines, each one text
# column; and the values of a join aggregate, which may fold while a query
# holds its rows there, so it passes arrays of its own.

# Keeps row 1 of vals, n columns wide, with its values' ranks and keys.
# A row is charged once, as a stored tuple is, for all its columns.
function found_add(vals, n,   k, bytes) {
	found_n++
	bytes = 0
	for (k = 1; k <= n; k++) {
		found_val[found_n, k] = vals[1, k]
		bytes += length(found_val[found_n, k])
	}
	sort_row(found_n, found_val, found_n, n)
	charge(1, bytes)
}

# Makes row i of the sort from columns 1 to n of row j of vals: their ranks
# in sort_rank[] and keys in sort_key[].
function sort_row(i, vals, j, n,   k) {
	for (k = 1; k <= n; k++) {
		sort_rank[i, k] = value_rank(vals[j, k])
		sort_key[i, k] = value_key(vals[j, k])
	}
}

# Puts the row numbers 1 to n into order[] in the order of their columns 1
# to width, by rank[row, column] and key[row, column].
function rows_sort(order, rank, key, n, width,   run, lo, mid, hi, i, j, k) {
	for (i = 1; i <= n; i++)
		order[i] = i
	# Merge neighbouring sorted runs of length run into runs twice as long,
	# until one run holds everything.  [lo, mid) and [mid, hi] are the two
	# runs being merged.
	for (run = 1; run < n; run *= 2) {
		for (lo = 1; lo + run <= n; lo += 2 * run) {
			mid = lo + run
			hi = lo + 2 * run - 1
			if (hi > n)
				hi = n
			i = lo
			j = mid
			for (k = lo; k <= hi; k++) {
				# Take from the right run only when its head is
				# strictly smaller, which keeps the sort stable.
				if (j <= hi && (i >= mid || rows_cmp(rank, key,
				    order[j], order[i], width) < 0)) {
					merge_tmp[k] = order[j]
					j++
				} else {
					merge_tmp[k] = order[i]
					i++
				}
			}
			for (k = lo; k <= hi; k++)
				order[k] = merge_tmp[k]
		}
	}
}

# Negative, zero or positive as row a sorts before, with or after row b.
function rows_cmp(rank, key, a, b, width,   k, order) {
	step_take()
	for (k = 1; k <= width; k++) {
		order = key_cmp(rank[a, k], key[a, k], rank[b, k], key[b, k])
		if (order != 0)
			return order
	}
	return 0
}

function sort_clear() {
	array_clear(sort_rank)
	array_clear(sort_key)
	array_clear(sort_order)
	array_clear(merge_tmp)
}

# Negative, zero or positive as encoded value a sorts before, with or after b.
# Two integers are the common case in a join, and need no rank and no decode.
function value_cmp(a, b) {
	if (substr(a, 1, 2) == "n:" && substr(b, 1, 2) == "n:")
		return key_cmp(1, substr(a, 3) + 0, 1, substr(b, 3) + 0)
	return key_cmp(value_rank(a), value_key(a), value_rank(b), value_key(b))
}

# A value's place among the types: 1 integer, 2 symbol, 3 string.
function value_rank(v) {
	return index("nsq", substr(v, 1, 1))
}

# What a value compares by within its type: an integer's number, or the
# decoded text of a symbol or string.  Text compares decoded, because the
# escapes of value_escape() do not keep byte order: its \S for a SUBSEP byte
# would sort after "0".
function value_key(v) {
	if (substr(v, 1, 2) == "n:")
		return substr(v, 3) + 0
	return value_decode(substr(v, 3))
}

# The order itself, on ranks and keys: by type first, then integers
# numerically and text bytewise.
#
# Text compares bytewise only in the C locale: BWK awk and gawk --posix
# compare strings by the locale's collation otherwise, which would change
# which orderings hold, and so the derived relations and the constraints'
# verdicts, not only the order -s prints.  The wrapper sets LC_ALL=C, and
# init() refuses a direct run whose awk does not compare bytewise.
# Appending "" makes a text comparison a string comparison by rule, whatever
# awk thinks of a value that looks like a number.
function key_cmp(rank_a, x, rank_b, y) {
	if (rank_a != rank_b)
		return rank_a < rank_b ? -1 : 1
	if (rank_a != 1) {
		x = x ""
		y = y ""
	}
	if (x < y)
		return -1
	if (x > y)
		return 1
	return 0
}

# ---------------------------------------------------------------- output ---
#
# Three formats, one column at a time.  README.md documents them as stable.
#
#	text	symbols and numbers bare, a string always quoted with the
#		escapes of the source language, so it reads back as source
#		with its type.
#	csv	RFC 4180: a quote is doubled, and a field is quoted when it
#		holds a comma, a quote, CR or LF, or has a leading or trailing
#		space.
#	tsv	escaped, never quoted: backslash, tab, newline and CR become
#		\\, \t, \n and \r, so every row is one line and every column
#		one field.
#
# In csv and tsv a one-column row holding the empty string is written as ""
# and \e, never as an empty line; see row_format().
#
# csv and tsv drop the type: neither spells the symbol foo apart from the
# string "foo", nor 42 apart from "42".  text keeps it, as source does.

function format_field(v) {
	if (opt_format == "csv")
		return csv_quote(value_decode(substr(v, 3)))
	if (opt_format == "tsv")
		return tsv_escape(value_decode(substr(v, 3)))
	return format_value(v)
}

# Columns 1 to n of row i of vals as one line in the output format, made
# safe to print: a blank line only ever separates blocks, so no row may
# print as one.  The only row that would is a single column holding the
# empty string under csv or tsv (text quotes it, and a second column brings
# a separator).  csv quotes that field, which RFC 4180 allows for any field.
# tsv has no quoting, so it writes \e, an escape that stands for the empty
# string; a value that really holds a backslash and an e is written \\e, as
# every backslash is doubled.  \e is written only here, where it is needed:
# an empty field beside others stays empty, so most output is unchanged,
# and a reader that maps \e to nothing along with the other escapes reads
# every row right.
function row_format(vals, i, n,   row, k) {
	row = format_field(vals[i, 1])
	for (k = 2; k <= n; k++)
		row = row FIELDSEP format_field(vals[i, k])
	if (row != "")
		return row
	if (opt_format == "csv")
		return "\"\""
	return "\\e"
}

# The text spelling of an encoded value, also what a diagnostic quotes back:
# a string always in quotes, so that it reads apart from a symbol or an
# integer.
function format_value(v,   text) {
	text = value_decode(substr(v, 3))
	if (substr(v, 1, 1) == "q")
		return text_quote(text)
	return text
}

# The inverse of value_escape(): \\ is a backslash, \S the SUBSEP byte.
function value_decode(s,   out, i, c) {
	if (index(s, "\\") == 0)
		return s
	out = ""
	for (i = 1; ; i++) {
		c = substr(s, i, 1)
		if (c == "")
			break
		if (c != "\\") {
			out = out c
			continue
		}
		i++
		c = substr(s, i, 1)
		out = out (c == "S" ? SUBSEP : c)
	}
	return out
}

function text_quote(s) {
	return "\"" escape_text(s, 1) "\""
}

# tsv leans on the same escapes as a quoted text value, minus the quote
# itself, which tsv has no reason to touch.  A field with none of them is
# returned untouched, which is the common case and skips the scan.
function tsv_escape(s) {
	if (index(s, "\\") == 0 && index(s, "\t") == 0 && index(s, "\n") == 0 &&
	    index(s, "\r") == 0)
		return s
	return escape_text(s, 0)
}

# The source language's string escapes, built with a character loop rather
# than gsub(): POSIX leaves a backslash in a gsub() replacement undefined
# outside \& and \\.
function escape_text(s, quotes,   out, i, c) {
	out = ""
	for (i = 1; ; i++) {
		c = substr(s, i, 1)
		if (c == "")
			break
		if (c == "\\")
			out = out "\\\\"
		else if (c == "\"" && quotes)
			out = out "\\\""
		else if (c == "\n")
			out = out "\\n"
		else if (c == "\t")
			out = out "\\t"
		else if (c == "\r")
			out = out "\\r"
		else
			out = out c
	}
	return out
}

# RFC 4180.  Leading and trailing spaces are preserved by the standard but
# eaten by a good many readers, so a field carrying one is quoted too.
#
# A field holding a newline is quoted and stays as it is, which is what the
# standard asks for and what makes such a row span lines.  -s sorts rows
# before they are formatted, so it is unaffected; a consumer that reads the
# output line by line is not, and tsv, which escapes instead of quoting, is
# the format for it.
#
# gsub() is safe here, unlike in escape_text(): the replacement holds no
# backslash, which is the only thing POSIX leaves undefined in one.
function csv_quote(s) {
	if (s !~ /[,"\n\r]|^ | $/)
		return s
	gsub(/"/, "\"\"", s)
	return "\"" s "\""
}

# ------------------------------------------------------------------ dump ---
#
# Every relation, whole, in an order that does not depend on the engine --
# the test suite compares this between -D naive and -D semi, and the two
# insert their tuples in different orders by construction.  Rows therefore
# go out sorted rather than as stored, each line compared whole and bytewise
# as one text column of rows_sort(); the order only has to be the same for
# both engines, not the typed order of -s.  A predicate's own line carries
# its size, so that a relation the other engine left empty is a difference
# and not a silence.
#
# A value is printed with its type letter and always quoted, so that the
# symbol foo, the string "foo" and the number 42 stay three distinct rows and
# a value holding a newline stays on one line.

function dump_relations(   p, k, a, t, line, n, i) {
	charge_off = 1
	n = 0
	for (p = 1; p <= pred_n; p++) {
		n = dump_add(n, predicate_label(p) "\t#\t" pred_tuple_count[p])
		for (k = 1; k <= pred_tuple_count[p]; k++) {
			t = pred_tuple[p, k]
			line = predicate_label(p)
			for (a = 1; a <= pred_arity[p]; a++)
				line = line "\t" dump_value(tuple_arg[t, a])
			n = dump_add(n, line)
		}
	}
	rows_sort(sort_order, sort_rank, sort_key, n, 1)
	for (i = 1; i <= n; i++)
		output_add(sort_key[sort_order[i], 1])
	sort_clear()
}

# Keeps a dump line as row n + 1 of the sort, ranked as text so that
# key_cmp() compares it bytewise, and returns the new row count.
function dump_add(n, line) {
	n++
	sort_rank[n, 1] = 3
	sort_key[n, 1] = line
	return n
}

function dump_value(v) {
	return substr(v, 1, 1) text_quote(value_decode(substr(v, 3)))
}

# ------------------------------------------------------------ statistics ---

function print_stats(   p) {
	note("read " stat_lines " line(s) from " stat_files " file(s)")
	note(pred_n " predicate(s), " stat_input_facts " input fact(s), " \
		stat_rules " rule(s), " query_n " query(s), " \
		(max_stratum + 1) " stratum(s)")
	if (constraint_n > 0)
		note(constraint_n " constraint(s)")
	decl_stats()
	if (stat_dup_facts > 0)
		note(stat_dup_facts " duplicate fact(s) collapsed")
	if (stat_undefined > 0)
		note(stat_undefined " undefined predicate(s) treated as empty")
	if (stat_unused > 0)
		note(stat_unused " derived predicate(s) never used")
	if (stat_unused_stated > 0)
		note(stat_unused_stated " stated predicate(s) never used")
	# Only -c skips evaluation, so these would otherwise print a row of
	# zeros that reads as a result rather than as "not run".
	if (!opt_check) {
		note(stat_derived_facts " derived fact(s) in " stat_iterations \
			" iteration(s), " stat_rule_runs " rule run(s), " \
			stat_tuple_scans " tuple scan(s)")
		# The counts run to the end of the run, output included, and
		# nothing is refunded, so each is the smallest limit the run
		# passes with: -S at the steps, and -L at the cells, unless the
		# bytes ask for more.
		note("used " used_text(cells_used, CELL_LIMIT, "cell(s)") ", " \
			used_text(bytes_used, BYTE_LIMIT, "byte(s) of strings") \
			", " used_text(steps_used, STEP_LIMIT, "step(s)"))
	}
	if (stat_indexes > 0)
		note(stat_indexes " index(es) built")
	if (stat_folds > 0)
		note(stat_folds " fold(s), " stat_memo_hits " memo hit(s)")
	# Relation sizes and strata are per predicate and grow with the program,
	# so they are held back until -v -v.  Predicates come out in order of
	# first appearance, which is stable for a given source.  The tuple count
	# comes first because a relation's size is what a -v -v reader is
	# usually after; recursive and declared are printed only when they hold.
	if (opt_verbose >= 2)
		for (p = 1; p <= pred_n; p++)
			note(predicate_label(p) ": " pred_tuple_count[p] \
				" tuple(s), stratum " stratum[p] \
				((p in pred_recursive) ? ", recursive" : "") \
				decl_mark(p))
}

# "5 of 100 cell(s)", or "5 cell(s) (no limit)" for a limit of 0.
function used_text(used, limit, unit) {
	if (limit > 0)
		return used " of " limit " " unit
	return used " " unit " (no limit)"
}
