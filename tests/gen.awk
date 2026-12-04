# gen.awk -- random safe, stratified Datalog programs for differential testing.
#
#	awk -v seed=N -f tests/gen.awk > prog.dl
#
# The program is a function of the seed alone, under any awk: awk's own
# rand() is seeded and sequenced differently by every implementation, so the
# generator carries its own Park-Miller generator, whose products stay below
# 2^46 and are therefore exact in a double.  A failing seed reported under
# mawk reproduces under BWK awk.
#
# What it emits, and why each program is legal by construction:
#
#	- a few base predicates holding only facts, possibly duplicated;
#	- derived predicates, each given a level.  A rule for a predicate of
#	  level L reads positively any base predicate or any derived one of
#	  level <= L -- itself included, which is where recursion, mutual
#	  recursion and rules with two recursive literals come from -- and
#	  negates only base predicates or derived ones of level < L.  Every
#	  cycle therefore stays within one level and is positive, so the
#	  program is stratifiable;
#	- sometimes facts for a derived predicate as well, the shape that
#	  seeding deltas with whole relations exists for;
#	- a head, negated literals and comparisons drawn only from variables
#	  some positive literal binds, or from constants, so every rule is
#	  safe; a negated literal may also hold _, which needs no binding;
#	- body literals in shuffled order, so a negation or a comparison is
#	  often written before the literal that binds it;
#	- any of the six comparators in any program.  An ordering in a mixed
#	  program orders values of different types, which every awk must do
#	  alike, and = and != are where foo, "foo" and 42 have to stay
#	  distinct;
#	- arithmetic: comparisons with an expression of one or two
#	  operators on one side, over bound variables and small integer
#	  constants, sometimes with the second operation in parentheses;
#	- bit operations: comparisons with a call of band, bor, bxor, shl
#	  or shr on one side, over bound variables and constants from 0 to
#	  2^53 - 1, with shift counts from 0 to 54;
#	- integer constants that are not negative, now and then spelled in
#	  binary, octal or hexadecimal, which changes no value;
#	- text functions: comparisons with a call of one of them on one
#	  side, over bound variables and constants of any type; substr
#	  takes small integer constants, so no call fails;
#	- aggregates: now and then "A = reducer { atom }" over a predicate of
#	  a lower level, as a negation reads, its atom mixing variables bound
#	  outside the braces with locals, sometimes with a filter; sum stands
#	  mostly in numeric programs, since a symbol in its group fails the
#	  run, and bor now and then only there, since a negative value in its
#	  group fails the run, and the result is bound for what follows;
#	- programs that fail at run time on purpose: a divisor drawn from
#	  data that holds 0, an operand bound to a symbol or a string, and
#	  now and then a factor of 2^52, which overflows; a bit operation on
#	  a negative integer, a symbol or a string, a shift by 54, and a shl
#	  of a wide value.  The driver
#	  checks that such a run fails under every engine and awk alike;
#	- a query or two at random, then one for each derived predicate that
#	  no rule or query reads yet, so that awklog has no unused predicate
#	  to warn about.
#
# The first line is a comment summarising what the program contains, which
# tests/fuzz.sh tallies so that a run can show it exercised something.

BEGIN {
	if (seed == "")
		seed = 1
	# Any integer seed, negative included, lands on a state in
	# [1, 2^31 - 2]; zero would be a fixed point of the generator.
	rng = ((int(seed) % 2147483646) + 2147483646) % 2147483646 + 1
	# Nearby seeds start nearby; a few steps spread them apart.
	for (i = 0; i < 8; i++)
		rnd(2)

	# Half the programs draw their constants from a few small integers,
	# where joins match often; the others from a mixed pool of all three
	# types.
	numeric = rnd(2)
	if (numeric) {
		ndom = 3 + rnd(4)
		for (i = 1; i <= ndom; i++)
			dom[i] = i - 2
	} else {
		# Symbols, numbers and strings that spell alike across types, plus
		# strings that need quoting and escapes in the dump.  Separated by
		# "|" because the values themselves hold spaces.  A program draws
		# four to six of them, since a wide domain makes joins miss and
		# leaves the derived relations empty.
		npool = split("a|b|c|1|2|-3|\"a\"|\"1\"|\"x y\"|\"q\\\"t\\tz\"|\"\"",
			pool, "|")
		ndom = 4 + rnd(3)
		for (i = 1; i <= ndom; i++) {
			j = i + rnd(npool - i + 1)
			dom[i] = pool[j]
			pool[j] = pool[i]
		}
	}

	npred = 0
	nbase = 1 + rnd(3)
	for (i = 1; i <= nbase; i++)
		pred_new("e" i, arity_pick(), -1)
	nderived = 2 + rnd(5)
	for (i = 1; i <= nderived; i++)
		pred_new("p" i, arity_pick(), rnd(3))

	out_n = 0
	for (p = 1; p <= nbase; p++) {
		n = 4 + rnd(12)
		for (i = 1; i <= n; i++)
			emit_fact(p)
	}
	for (p = nbase + 1; p <= npred; p++) {
		if (rnd(5) == 0)
			emit_fact(p)
		n = 1 + rnd(3)
		for (i = 1; i <= n; i++)
			emit_rule(p, i == 1)
	}
	n = 1 + rnd(2)
	for (i = 1; i <= n; i++)
		emit_query()
	# awklog warns about a derived predicate that nothing reads, so every
	# one left unread gets a query of its own.  These come last and draw
	# no random numbers, so the rest of each seed's program is unaffected.
	for (p = nbase + 1; p <= npred; p++)
		if (!(p in pread))
			emit(atom(p, query_vars(p)) "?")

	printf "%% gen seed=%d numeric=%d facts=%d rules=%d recursive=%d " \
		"negations=%d comparisons=%d arithmetic=%d bits=%d text=%d " \
		"aggregates=%d radix=%d\n", seed, numeric, stat_facts,
		stat_rules, stat_recursive, stat_negations, stat_comparisons,
		stat_arithmetic, stat_bits, stat_text, stat_aggregates,
		stat_radix
	for (i = 1; i <= out_n; i++)
		print out[i]
}

# Uniform in [0, n).
function rnd(n) {
	rng = (rng * 16807) % 2147483647
	return int(rng / 2147483647 * n)
}

# Arity 0 is rare but present: it is the ground-query and "true/false" path.
# Arity 2 is the commonest, being what joins are made of.
function arity_pick(   d) {
	d = rnd(10)
	return d < 1 ? 0 : d < 4 ? 1 : d < 8 ? 2 : 3
}

function pred_new(name, arity, level) {
	npred++
	pname[npred] = name
	parity[npred] = arity
	plevel[npred] = level
}

function const_pick() {
	return radix_spell(dom[1 + rnd(ndom)])
}

# Now and then an integer that is not negative is respelled after a base
# prefix, so that the program means the same with or without it.  The digits
# come from the generator's own loop, never from an awk's conversion, and a
# hexadecimal digit is upper or lower case at random, a leading zero now and
# then.  Anything else is returned as it is.
function radix_spell(v,   base, prefix, digits, d) {
	if (v !~ /^[0-9]+$/ || rnd(4) != 0)
		return v
	base = rnd(3)
	prefix = base == 0 ? "0b" : base == 1 ? "0o" : "0x"
	base = base == 0 ? 2 : base == 1 ? 8 : 16
	digits = ""
	do {
		d = v % base
		v = int(v / base)
		if (d > 9 && rnd(2) == 0)
			digits = substr("ABCDEF", d - 9, 1) digits
		else
			digits = substr("0123456789abcdef", d + 1, 1) digits
	} while (v > 0)
	if (rnd(5) == 0)
		digits = "0" digits
	stat_radix++
	return prefix digits
}

function emit(line) {
	out[++out_n] = line
}

function atom(p, args) {
	return parity[p] == 0 ? pname[p] : pname[p] "(" args ")"
}

function emit_fact(p,   k, args) {
	args = ""
	for (k = 1; k <= parity[p]; k++)
		args = args (k > 1 ? ", " : "") const_pick()
	emit(atom(p, args) ".")
	stat_facts++
}

# A body predicate for a rule whose head has level lv: a positive literal may
# read level <= lv, and a negated one -- or any literal of a predicate's first
# rule, which is its base case -- only level < lv.  Without a base case most
# recursive relations would come out empty and compare trivially equal.
function body_pred(lv, below,   p, tries) {
	for (tries = 0; tries < 20; tries++) {
		# Lean towards the rule's own level, so recursion is common.
		if (!below && rnd(3) == 0)
			p = same_level(lv)
		else
			p = 1 + rnd(npred)
		if (p == 0)
			continue
		if (below ? plevel[p] < lv : plevel[p] <= lv)
			return p
	}
	return 1 + rnd(nbase)
}

function same_level(lv,   p, c, cand) {
	c = 0
	for (p = nbase + 1; p <= npred; p++)
		if (plevel[p] == lv)
			cand[++c] = p
	return c ? cand[1 + rnd(c)] : 0
}

# An argument of a negated literal: sometimes _, so the negation asks only
# about the other positions, else a bound term.
function negated_term() {
	if (rnd(4) == 0)
		return "_"
	return bound_term()
}

# A bound variable if there is one and the dice agree, else a constant.
function bound_term() {
	if (nbound > 0 && rnd(5) != 0)
		return bound[1 + rnd(nbound)]
	return const_pick()
}

# An operand: a bound variable, else a small integer constant -- a symbol or
# a string constant would be refused before evaluation -- and rarely 2^52,
# whose product with anything of magnitude 2 or more overflows.
function arith_operand() {
	if (nbound > 0 && rnd(3) != 0)
		return bound[1 + rnd(nbound)]
	if (rnd(10) == 0)
		return "4503599627370496"
	return rnd(9) - 3
}

# One or two operators over operands; the second operation is sometimes
# parenthesized on the right, so precedence and grouping both get exercised.
function arith_expr(   ops, left, op) {
	split("+ - * / mod", ops, " ")
	left = arith_operand() " " ops[1 + rnd(5)] " " arith_operand()
	if (rnd(3) != 0)
		return left
	op = ops[1 + rnd(5)]
	if (rnd(2) == 0)
		return left " " op " " arith_operand()
	return arith_operand() " " op " (" left ")"
}

# An operand of a bit operation: a bound variable, which in a numeric
# program may hold a negative integer and in a mixed one a symbol or a
# string, so that some calls fail on purpose; else a constant that is
# either small or at a power of two that matters to the exact range.
function bits_operand(   c) {
	if (nbound > 0 && rnd(3) != 0)
		return bound[1 + rnd(nbound)]
	split("0 1 255 65535 4294967296 4503599627370496 9007199254740991",
		c, " ")
	return radix_spell(c[1 + rnd(7)])
}

# A call of one of the five bit operations.  A shift count is a bound
# variable or a constant from 0 to 54, one past the largest legal count,
# and a shl of a wide value overflows, so these fail at times too.
function bits_call(   f, names, n) {
	split("band bor bxor shl shr", names, " ")
	f = 1 + rnd(5)
	if (f <= 3)
		return names[f] "(" bits_operand() ", " bits_operand() ")"
	if (nbound > 0 && rnd(4) == 0)
		n = bound[1 + rnd(nbound)]
	else
		n = rnd(55)
	return names[f] "(" bits_operand() ", " n ")"
}

# A call of a text function over bound variables and constants.  Every one
# takes any value, and substr's positions are small integers, some outside
# the text, so a call never fails.  is_symbol and is_integer of a plain term
# are the calls the planner treats as unable to fail, so they run among the
# early tests.
function text_call(   f) {
	f = rnd(10)
	if (f == 0)
		return "length(" bound_term() ")"
	if (f == 1)
		return "upper(" bound_term() ")"
	if (f == 2)
		return "lower(" bound_term() ")"
	if (f == 3)
		return "cat(" bound_term() ", " bound_term() ")"
	if (f == 4)
		return "substr(" bound_term() ", " (rnd(5) - 1) ", " rnd(4) ")"
	if (f == 5)
		return "index(" bound_term() ", " bound_term() ")"
	if (f == 6)
		return "min(" bound_term() ", " bound_term() ")"
	if (f == 7)
		return "is_symbol(" bound_term() ")"
	if (f == 8)
		return "is_integer(" bound_term() ")"
	return "max(" bound_term() ", " bound_term() ")"
}

function emit_rule(h, base_case,   lv, npos, nneg, ncmp, i, k, p, args, t,
    nlit, lit, j, tmp, head, rec, ops, nops) {
	lv = plevel[h]
	nvar = 0
	nbound = 0
	array_clear(isbound)
	nlit = 0
	rec = 0

	npos = 1 + rnd(3)
	for (i = 1; i <= npos; i++) {
		p = body_pred(lv, base_case)
		pread[p] = 1
		if (plevel[p] == lv)
			rec = 1
		args = ""
		for (k = 1; k <= parity[p]; k++) {
			j = rnd(20)
			if (j < 8 && nvar > 0)
				t = "V" (1 + rnd(nvar))
			else if (j < 17)
				t = "V" (++nvar)
			else if (j < 19)
				t = "_"
			else
				t = const_pick()
			if (t ~ /^V/ && !(t in isbound)) {
				isbound[t] = 1
				bound[++nbound] = t
			}
			args = args (k > 1 ? ", " : "") t
		}
		lit[++nlit] = atom(p, args)
	}

	nneg = rnd(3) == 0 ? 1 + rnd(2) : 0
	for (i = 1; i <= nneg; i++) {
		p = body_pred(lv, 1)
		pread[p] = 1
		args = ""
		for (k = 1; k <= parity[p]; k++)
			args = args (k > 1 ? ", " : "") negated_term()
		lit[++nlit] = "not " atom(p, args)
		stat_negations++
	}

	if (rnd(4) == 0) {
		lit[++nlit] = aggregate_literal(lv)
		stat_aggregates++
	}

	nops = split("= != < <= > >=", ops, " ")
	ncmp = (nbound > 0 && rnd(3) == 0) ? 1 + rnd(2) : 0
	# An expression in a mixed program almost always meets a symbol or a
	# string and fails the run, so those get fewer.
	for (i = 1; i <= ncmp; i++) {
		if (rnd(numeric ? 2 : 6) == 0) {
			# A bit operation takes a share of the arithmetic, since
			# both fail on the same kinds of operand.
			if (rnd(4) == 0) {
				lit[++nlit] = bits_call() " " \
					ops[1 + rnd(nops)] " " bound_term()
				stat_bits++
			} else {
				lit[++nlit] = arith_expr() " " \
					ops[1 + rnd(nops)] " " bound_term()
				stat_arithmetic++
			}
		} else if (rnd(5) == 0) {
			# Out of the plain comparisons, so arithmetic keeps its
			# share.
			lit[++nlit] = text_call() " " ops[1 + rnd(nops)] " " \
				bound_term()
			stat_text++
		} else {
			lit[++nlit] = bound[1 + rnd(nbound)] " " \
				ops[1 + rnd(nops)] " " bound_term()
		}
		stat_comparisons++
	}

	# Fisher-Yates over the body.
	for (i = nlit; i > 1; i--) {
		j = 1 + rnd(i)
		tmp = lit[i]
		lit[i] = lit[j]
		lit[j] = tmp
	}

	args = ""
	for (k = 1; k <= parity[h]; k++)
		args = args (k > 1 ? ", " : "") bound_term()
	head = atom(h, args) " :- " lit[1]
	for (i = 2; i <= nlit; i++)
		head = head ", " lit[i]
	emit(head ".")
	stat_rules++
	stat_recursive += rec
}

# "A = reducer { atom }" over a predicate below level lv.  The atom's
# arguments are variables bound outside the braces, which the group shares,
# locals of its own, _ and constants; the reducer folds a local, so with no
# local only count applies.  A filter compares a local with a bound term.
# The result becomes bound for the literals drawn after it.
function aggregate_literal(lv,   p, k, j, t, args, nloc, loc, f, red, filt,
    ops, res) {
	p = body_pred(lv, 1)
	pread[p] = 1
	args = ""
	nloc = 0
	for (k = 1; k <= parity[p]; k++) {
		j = rnd(10)
		if (j < 3 && nbound > 0) {
			t = bound[1 + rnd(nbound)]
		} else if (j < 8) {
			t = "L" k
			loc[++nloc] = t
		} else if (j < 9) {
			t = "_"
		} else {
			t = const_pick()
		}
		args = args (k > 1 ? ", " : "") t
	}
	f = nloc > 0 ? rnd(5) : 0
	t = nloc > 0 ? loc[1 + rnd(nloc)] : ""
	if (f == 0)
		red = "count"
	else if (f == 1 && numeric)
		red = (rnd(4) == 0 ? "bor(" : "sum(") t ")"
	else if (f == 1)
		red = (rnd(4) == 0 ? "sum(" : "min(") t ")"
	else if (f == 2)
		red = "max(" t ")"
	else if (f == 3)
		red = "min(" t ")"
	else
		red = "join(" t ", \", \")"
	filt = ""
	if (nloc > 0 && rnd(3) == 0) {
		split("= != < <= > >=", ops, " ")
		filt = ", " loc[1 + rnd(nloc)] " " ops[1 + rnd(6)] " " \
			bound_term()
	}
	res = "A" (++nagg_var)
	bound[++nbound] = res
	isbound[res] = 1
	return res " = " red " { " atom(p, args) filt " }"
}

# Queries do not reach the dump, but they still run, and a query that could
# not be evaluated would change the exit status the driver compares.
function emit_query(   p, k, args) {
	p = nbase + 1 + rnd(nderived)
	pread[p] = 1
	args = ""
	for (k = 1; k <= parity[p]; k++)
		args = args (k > 1 ? ", " : "") (rnd(3) == 0 ? const_pick() : "Q" k)
	emit(atom(p, args) "?")
}

# A query over every column of p, all of them variables.
function query_vars(p,   k, args) {
	args = ""
	for (k = 1; k <= parity[p]; k++)
		args = args (k > 1 ? ", " : "") "Q" k
	return args
}

function array_clear(a,   k) {
	for (k in a)
		delete a[k]
}
