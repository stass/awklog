# awklog

awklog is Datalog in AWK: facts, rules, recursion, queries, stratified
negation and aggregates in a single portable AWK program with no
dependencies.

awklog is intended as a small building block for tools such as build systems
or generators that produce C source from formal specifications. It is kept
deliberately small and simple, and is not designed for extremely large datasets.

```prolog
% path.dl
edge(a, b).
edge(b, c).
edge(c, d).

path(X, Y) :- edge(X, Y).
path(X, Z) :- edge(X, Y), path(Y, Z).

path(a, X)?
```

```text
$ awklog path.dl
b
c
d
```

It is two files: `awklog`, a POSIX `sh` wrapper that parses the command line,
and `awklog.awk`, the whole engine. It runs under any POSIX awk. BWK awk (the
one on macOS and the BSDs), mawk and gawk are all tested. It has no other dependencies.

## Contents

- [Install](#install)
- [Usage](#usage)
- [The language](#the-language)
- [Semantics](#semantics)
- [Numbers](#numbers)
- [Output formats](#output-formats)
- [Diagnostics and exit status](#diagnostics-and-exit-status)
- [Running awklog.awk directly](#running-awklogawk-directly)
- [Limits](#limits)
- [Portability](#portability)
- [Design](#design)
- [Deliberately absent](#deliberately-absent)
- [Development](#development)

## Install

Nothing needs building. From a checkout, `./awklog` runs as is: it uses the
`awklog.awk` sitting beside it.

```sh
make install                      # /usr/local/bin/awklog, /usr/local/libexec/awklog.awk
make install PREFIX=$HOME/.local  # anywhere else
make uninstall
```

`make install` records its `LIBEXECDIR` in the installed wrapper, so an
install under any prefix finds its own interpreter.

## Usage

```text
usage: awklog [-EITWcdnsv] [-D mode] [-F format] [-L cells] [-q query]
              [-S steps] [file ...]

  -c          check the program only; do not evaluate or print results
  -d          write the declarations' schema instead of query rows
  -D mode     evaluation engine: semi (default) or naive
  -E          write every declared relation instead of query rows
  -F format   output format: text (default), csv or tsv
  -h          print this message and exit
  -I          join without indexes: every positive literal scans its relation
  -L cells    stop past this many stored cells (default 2097152; 0: none)
  -n          suppress query output
  -q query    run a query after loading the program; repeatable
  -s          sort each query's rows by value
  -S steps    stop past this many evaluation steps (default and 0: none)
  -T          require declarations for stated relations; warn if one is unread
  -v          verbose diagnostics; repeatable
  -W          treat warnings as errors

With no file operands the program is read from standard input.

Environment:
  AWK               awk to run (default: awk)
  AWKLOG_AWK        path to awklog.awk
  AWKLOG_LIBEXEC    installed awklog.awk, used when no sibling copy exists
```

Every file named on the command line is part of one program, as if they were
concatenated; with no files, or where a file is named `-`, the program is read
from standard input.
Queries written in the program run first, in source order, then each `-q` in
the order given. When more than one query runs, a blank line separates their
results.

```sh
awklog examples/graph.dl
awklog -s -q 'path(X, Y)?' examples/graph.dl
awklog -s -F csv -q 'unreachable(X, Y)?' examples/graph.dl
awklog -c examples/policy.dl          # check only: silent and exit 0 if the program is sound
awklog facts.dl rules.dl              # one program from several files
```

`-v` reports what was read and what evaluation cost, on standard error; a
second `-v` adds one line per predicate:

```text
$ awklog -v -v -n examples/graph.dl
awklog: read 40 line(s) from 1 file(s)
awklog: 5 predicate(s), 5 input fact(s), 6 rule(s), 4 query(s), 2 stratum(s)
awklog: 42 derived fact(s) in 4 iteration(s), 10 rule run(s), 123 tuple scan(s)
awklog: used 55 of 2097152 cell(s), 512 of 536870912 byte(s) of strings, 123 step(s) (no limit)
awklog: 3 index(es) built
awklog: edge/2: 5 tuple(s), stratum 0
awklog: node/1: 6 tuple(s), stratum 0
awklog: path/2: 13 tuple(s), stratum 0, recursive
awklog: cyclic/1: 3 tuple(s), stratum 0
awklog: unreachable/2: 20 tuple(s), stratum 1
```

The `used` line gives what the run used of each budget of [Limits](#limits),
with the limit after `of`: cells and their bytes of strings, both bounded by
`-L`, and steps, bounded by `-S`. They are counted to the end of the run,
output included. They are cumulative charges, not peak live memory: the run
passes with `-S` set to its steps and `-L` set to the larger of its cells and
its bytes divided by 256, rounded up, and fails with less (a limit is at
least 1, since 0 means none). Steps depend on the engine (`-D`) and on `-I`;
cells and bytes do not. `-c` evaluates nothing, so it prints neither this
line nor the one before it.

When there are any, `-v` also counts constraints, declarations, duplicate
facts and the warnings: `undefined predicate(s) treated as empty`,
`derived predicate(s) never used` and, under `-T`, `stated predicate(s)
never used`.

`-D naive` selects the naive evaluator, which re-runs every rule until nothing
changes. It computes exactly what the default semi-naive evaluator does, only
more slowly; it exists as the reference the test suite checks the fast engine
against.

`-I` turns the join indexes off (see Design), so that every literal scans its
whole relation; a negation with a `_` and a domain check still look values
up in an index. The output is byte for byte the same, query rows in the same
order; only the work differs, which `-v` shows. Like `-D naive`, it is there
as a reference for the tests and for timing.

The `examples/` directory has three complete programs: `graph.dl`
(reachability over a graph with a cycle), `project.dl` (a task tracker) and
`policy.dl` (access control with a policy check). Each one lists, at the top,
the commands worth running on it.

## The language

A program is a sequence of facts, rules, constraints, queries and
declarations, each ended by a `.` or, for a query, a `?`. Whitespace and line breaks between tokens do
not matter; `%` starts a comment that runs to the end of the line.

```prolog
% Facts: ground rows of a relation.
status(parser, todo).
status(planner, todo).
depends(planner, parser).
priority(parser, 10).
title(parser, "Rewrite parser").
initialized.                        % a zero-arity predicate: simply true

% Rules: the head holds wherever the body does.
unfinished(X) :- status(X, todo).
blocked(X) :- depends(X, Y), unfinished(Y).
ready(X) :- unfinished(X), not blocked(X).
urgent(X) :- unfinished(X), priority(X, P), P >= 10.
even(X) :- priority(X, P), P mod 2 = 0.  % arithmetic inside a comparison

% Constraints: a rule with no head, whose body must never hold.
:- status(X, S), S != todo, S != done.
known_deps :: :- depends(_, Y), not status(Y, _).    % one with a label

% Queries.
ready(X)?                           % one column per named variable
depends(X, Y), unfinished(Y)?       % a query may be a whole body
blocked(parser)?                    % no variables: prints true or false
```

**Names.** A predicate is identified by its name *and* its arity, so `foo/1`
and `foo/2` are unrelated predicates. Predicate names and symbols begin with a
lowercase ASCII letter, variables with an uppercase one; after the first
letter, both may use `A-Z a-z 0-9 _`.

**`not` is a reserved word.** It introduces a negated literal, so there can be
no predicate, symbol or label called `not`.

**Values** come in three types:

| type | written as | notes |
|---|---|---|
| symbol | `parser`, `todo`, `foo_bar` | an identifier starting with a lowercase letter |
| string | `"Rewrite parser"` | escapes `\\` `\"` `\n` `\t` `\r` and no others; a string may not span lines, nor hold a raw control byte other than tab and carriage return (see below) |
| integer | `0`, `10`, `-42`, `0o17`, `0xff`, `0b101` | decimal digits, or `0o` and octal digits, `0x` and hexadecimal digits or `0b` and binary digits, with an optional `-` sign before them; see [Numbers](#numbers) |

**Control bytes.** A string literal may not hold a raw control byte: any of
0x00 to 0x1f other than tab (0x09) and carriage return (0x0d), or DEL
(0x7f). Each is a syntax error at the byte, `control byte '\x1b' in string
literal` for an ESC, so no C0 control sequence written into a program
reaches a terminal through the output. A raw newline ends the line and with
it the literal, which is then unterminated. The escapes `\n`, `\t` and `\r`
still give a newline, tab and carriage return. Every byte from 0x80 up may
stand raw, UTF-8 included, and standard output writes it as it is, so a C1
control such as 0x9b, raw or as UTF-8 U+009B, passes through to the
terminal unchanged. A program file given to the wrapper may hold no NUL
byte, even in a comment (see [Diagnostics](#diagnostics-and-exit-status)).

**Adjacent strings join.** Two or more string literals with only spaces,
tabs, line breaks and comments between them are one string, the parts
joined with nothing between them, so a long text can be written over
several lines:

```prolog
note(mouse,
  "A mouse event carries a signed X count dx and Y count dy, each -2048 "
  "to 2047, and the switch state b, 0 to 7.").
```

Each part is a literal of its own: it may not span lines, it takes the
escapes above, and an unterminated part or a control byte is reported at
the part that holds it. This holds wherever a string literal stands, a
`-q` query and a `join` separator included. Parts join only within one file,
all the `-q` queries counting as one: a string that ends one file and a
string that starts the next are two strings, even where a statement runs on
from one file into the next. Nothing remembers the parts: output and `-E`
write the joined value. So a comma left out between two string arguments
joins them, and the atom has one argument fewer; for a declared relation the
fact then states an undeclared one, which `-T` refuses (`note/1 has no
declaration, and -T requires one`; see `-T` below).

**Variables** are local to the rule, constraint or query they appear in.
`_` is the anonymous variable, and every `_` is a different one:
`pair(_, _)` matches any pair, not only pairs of equal values.

**Comparisons** are `=`, `!=`, `<`, `<=`, `>` and `>=`. Either operand may
be an expression: integer arithmetic with `+`, `-`, `*`, `/`, `mod`, unary
`-` and parentheses, as in `N < M * 2` or `X mod 2 = 0`, and calls of the
text functions below. Unary minus binds tightest,
then `*`, `/` and `mod`, then `+` and `-`, all left-associative. `/`
truncates toward zero and `mod` takes the sign of the dividend: `-7 / 2` is
`-3` and `-7 mod 2` is `-1`. `mod` is an operator only directly after an
operand, so it stays usable as a symbol and as a predicate name.

A `-` where a term or an operand begins, followed by an integer on the same
line with only spaces and tabs between, is that integer's sign: `-42` and
`- 42` are the same constant, and `X > -1` compares two plain terms. A line
break or a comment between the two is a syntax error in a body atom or a
fact, and elsewhere makes the `-` a unary minus.
After an operand, `-` subtracts, so `X-1` is `X - 1`. Expressions stand in
comparisons and in the arguments of a head, and a head's expression is
computed as if assigned by an `=` at the end of the body: `next(L + 1) :-
level(L).` is `next(N) :- level(L), N = L + 1.`. A head needs a body for
that: a fact states its row as written, so its arguments are plain terms
(`a fact's arguments are terms; a computed value needs a rule with a
body`). The arguments of a body atom, a query's first atom included, hold
plain terms too (`an atom's arguments are terms`), since an expression
there could be computed only after every scan, too late to look the row
up. A `_` cannot be an operand, and neither
can a symbol or a string, which is an error where it is written (`symbol foo
cannot be an operand of '+'`). An `=` with an unbound
variable on one side assigns it (see Semantics below); every other
comparison only tests.

**Text functions.** An expression may also call a function on the text of
a value: a string's bytes, a symbol's spelling, or an integer's digits.
The bitwise functions `band`, `bor`, `bxor`, `shl` and `shr` work on the
integer itself, not on its text.

| call | result |
|---|---|
| `cat(A, B, ...)` | the string of its arguments' texts joined; one argument or more |
| `length(A)` | the integer number of bytes in A's text |
| `upper(A)`, `lower(A)` | the string of A's text with the ASCII letters changed case; every other byte is kept |
| `substr(A, P, N)` | the string of the bytes of A's text at positions `P` to `P + N - 1` (the first byte is position 1) that exist: `substr("hello", 4, 10)` is `"lo"`, and a range wholly outside the text is `""` |
| `index(A, B)` | the integer position of the first B's text in A's text, `0` if absent, `1` if B's text is empty |
| `min(A, B)`, `max(A, B)` | the lesser or greater of two values by the order comparisons use (see Semantics); either may be of any type |
| `hex(V, W)` | the string of V's lowercase hexadecimal digits, padded with zeros on the left to at least W digits; V an integer from 0 to 2⁵³ − 1, W from 1 to 16 |
| `oct(V, W)` | the string of V's octal digits, padded with zeros on the left to at least W digits; V an integer from 0 to 2⁵³ − 1, W from 1 to 22 |
| `band(A, B)`, `bor(A, B)`, `bxor(A, B)` | the integer whose bits are the AND, the OR or the exclusive OR of the bits of A and B; A and B integers from 0 to 2⁵³ − 1 |
| `shl(A, N)`, `shr(A, N)` | the integer A shifted left or right by N bits, `A * 2^N` or `A / 2^N` rounded down; A an integer from 0 to 2⁵³ − 1, N from 0 to 53 |
| `symbol(V)` | the symbol V spells: V a symbol, which is its own value, or a string the lexer would read as a symbol |
| `is_symbol(V)` | the integer `1` when `symbol(V)` accepts V, else `0` |
| `integer(V)` | the integer V spells: V an integer, which is its own value, or a string the lexer would read as an integer literal; within ±(2⁵³ − 1) |
| `is_integer(V)` | the integer `1` when `integer(V)` accepts V, else `0` |
| `matches(A, P)` | the integer `1` when the whole of A's text matches pattern P, else `0`; P a string literal (see below) |

```prolog
full(P, N) :- person(P, First, Last), N = cat(First, " ", Last).
short(W) :- word(W), length(W) <= 3.
setting(K, V) :- line(S), I = index(S, "="), I > 0,
    K = substr(S, 1, I - 1), V = substr(S, I + 1, length(S) - I).
next_port(M) :- setting("port", V), M = integer(V) + 1.
rgb(C, S) :- color(C, R, G, B), S = cat(hex(R, 2), hex(G, 2), hex(B, 2)).
group_bits(F, G) :- file(F, Mode), G = band(shr(Mode, 3), 0o7).
```

The third rule splits `"port=8080"` into the strings `"port"` and
`"8080"`, the fourth reads `"8080"` as the integer `8080` and gives
`8081`, the fifth spells `color(tan, 210, 180, 140)` as `"d2b48c"`, and
the last reads the group's three permission bits out of a file mode: `4`
from `file(notes, 0o644)`.
A result of `cat`, `upper`, `lower`, `substr`, `hex` or `oct` is always a
string, never the symbol or integer its text spells: `cat(1, 2)` is `"12"`,
not `12`; `symbol` and `integer` convert it.

`symbol` is how a string becomes a symbol, so that a name read as text, or
cut out of one, joins relations keyed by symbols and equals symbol
constants. The string must be a word the lexer reads as a symbol: an ASCII
lowercase letter, then ASCII letters, digits and underscores, other than
the keyword `not` (`not_` and `nothing` are names). Any other value fails
the run where the call is written: `value of symbol is the string "Start",
not the spelling of a symbol`, `value of symbol is the integer 42`.
`is_symbol` asks the same question and never fails, so a rule can test a
name before it converts it, or list the inputs that spell none. Here names
come out of `"{kind:name}"` placeholders, and the kind must be one of a
declared vocabulary (see Declarations below):

```prolog
#decl kind(name: symbol).
#decl field(kind: kind, name: symbol).
kind(user). kind(date).
part(P, K, N) :- placeholder(P), C = index(P, ":"),
    K = substr(P, 2, C - 2), N = substr(P, C + 1, length(P) - C - 1).
field(KS, NS) :- part(_, K, N), is_symbol(K) = 1, is_symbol(N) = 1,
    KS = symbol(K), NS = symbol(N), kind(KS).
malformed(P) :- part(P, K, _), is_symbol(K) = 0.
malformed(P) :- part(P, _, N), is_symbol(N) = 0.
```

`placeholder("{date:start}")` gives `field(date, start)`, and
`placeholder("{date:Start}")` and `placeholder("{user}")` are reported by
`malformed` instead of stopping the run. A comparison of `is_symbol` over a
plain term with a term cannot fail, so it runs before `symbol` wherever it
is written (see [Semantics](#semantics)).

`integer` is how a string becomes an integer that arithmetic can take. The
string must spell an integer literal as the lexer reads one: decimal
digits, or `0o`, `0x` or `0b` and digits of that base, leading zeros
allowed, with a `-` directly before them or not; no `+`, no space, no
fraction or exponent, and no uppercase prefix. So `integer("0o755")` is
`493`, `integer("-0x1F")` is `-31` and `integer("0b101")` is `5`, and
`is_integer("0xff")` is `1`, while `is_integer("0XFF")` is `0`. A string
that spells a literal in another base is an integer's spelling like any
other, so a rule that lists malformed input with `is_integer(S) = 0` does
not list `"0x10"`. The value
must lie within ±(2⁵³ − 1), the range of every integer (see
[Numbers](#numbers)), and an integer argument is its own value. Any other
value fails the run where the call is written: `value of integer is the
string "12a", not the spelling of an integer`, `value of integer is the
string "0xg", not the spelling of an integer`, `value of integer is the
string "9007199254740992", outside the exact integer range`, `value of
integer is the string "0o400000000000000000", outside the exact integer
range`, `value of integer is the symbol port`. `is_integer` asks the same
question and never fails, and guards `integer` wherever it is written, as
`is_symbol` guards `symbol`.

`matches` tests a value's text against a pattern, a byte at a time, and
never fails:

```prolog
bad_tag :: :- devs_block(_, T, _), matches(T, "[A-Z]{4}") = 0.
bad_digest :: :- release_file(_, D), matches(D, "[0-9a-f]{64}") = 0.
```

A pattern is a sequence of items, each of which may be followed by one
count. An item is:

| item | matches |
|---|---|
| a byte other than those below | itself |
| `.` | any one byte, a newline included |
| `[...]` | one byte of the class: bytes, and ranges such as `a-z` by byte value |
| `[^...]` | one byte not of the class, a newline included |
| `\` and a byte | that byte |

and a count is `?` (zero or one), `*` (zero or more), `+` (one or more),
`{n}` (exactly n), `{n,}` (n or more) or `{n,m}` (from n to m). The match
is anchored at both ends: `matches("abc", "b")` is `0`, and `".*b.*"` is
how to ask whether a text holds a `b`. There are no groups, alternation,
anchors or backreferences, and outside a class the bytes
`. [ ] { } ? * + \` and also `( ) | ^ $` stand for themselves only after
a `\`; the last five mean nothing, and refusing them unescaped keeps a
later pattern language from changing what an existing pattern matches.
A count after a count, or at the start, is refused. Inside a class,
`\` makes the next byte literal, `]` ends the class, `^` negates only
directly after the `[`, and `-` between two bytes is a range whose ends
must be in order; a `-` first or last is itself, and every other byte is
itself. A pattern works on bytes, as `length` does, so `"."` does not
match `"é"` and `".."` does.

The pattern is a string literal (adjacent parts joined), never a variable
or another expression, so that every pattern is checked when the program is
read: a malformed one is a syntax error (see
[Diagnostics](#diagnostics-and-exit-status)) and a call never fails. Its
own escapes come after the string literal's, so a pattern's `\` is written
`\\`: `"v1\\.0"` matches only `"v1.0"`, as `"v1[.]0"` does. The pattern
language is awklog's own, not the awk's regular expressions, which the
awks do not agree on, and a match takes time in proportion to the text's
length times the number of items, whatever the pattern: no input makes it
backtrack.

Like every function name, `matches` is not reserved: `matches(a, b).` is a
fact and `matches(T, "[a-z]+")` alone in a body is an atom of a relation
`matches/2`. So `not matches(T, "...")` negates that relation, and draws
the undefined-predicate warning when there is none; the test is written
`matches(T, "...") = 0`.

`length`, `substr` and `index` count **bytes, not characters**. In UTF-8,
`"é"` is two bytes, so `length("café")` is `5`, `index("café", "é")` is `4`,
and `substr("café", 1, 4)` keeps only the first byte of the `é`, a string
that is no longer valid UTF-8. `upper("café")` is `"CAFé"`.

`substr`'s position and length must be integers. Anything else stops the run
where the call is written, as an arithmetic failure does:
`position of substr is the symbol first`. `hex`'s value must be an integer
from 0 to 2⁵³ − 1 and its width one from 1 to 16, or the call fails the
same way: `value of hex is -1, not from 0 to 9007199254740991`, `width of
hex is 17, not from 1 to 16`. `oct` takes the same value and a width from
1 to 22, and fails the same way: `value of oct is -1, not from 0 to
9007199254740991`, `width of oct is 23, not from 1 to 22`. A value with more
digits than the width keeps them all, so `hex(4096, 1)` is `"1000"` and
`oct(493, 1)` is `"755"`. `symbol` fails as described
above, and the bitwise functions as described below. Every other argument
may be any value, so no other call fails, except one whose result would be
longer than 65,536 bytes: `string longer than 65536 bytes`. Calls nest like
parentheses, toward the same depth limit (see [Limits](#limits)), and a `_`
cannot be an argument. Calling a function with the wrong number of
arguments (`substr takes 3 arguments, not 2`), or a name that is no
function (`unknown function 'reverse'`), is a syntax error.

The operands of `band`, `bor` and `bxor`, and the value `shl` or `shr`
shifts, must be integers from 0 to 2⁵³ − 1, and a shift count one from 0
to 53. Anything else fails the run where the call is written: `first
operand of band is -1, not from 0 to 9007199254740991`, `second operand of
bxor is the string "7"`, `count of shl is 54, not from 0 to 53`. A string
is refused even when it spells an integer; `integer` converts it. `shr`
drops the bits it shifts out, so `shr(A, 53)` is `0`. `shl` fails when a
set bit would leave the range, `integer overflow: shl(1, 53)`, so
`shl(0, 53)` is `0` but `shl(4503599627370496, 1)`, which is 2⁵³, fails.
There is no bitwise NOT: an integer has no word width for it to complement
within, and the negative numbers it would give are no operands. Flip the
low `W` bits with `bxor(A, shl(1, W) - 1)` for `W` up to 52, or all 53 with
`bxor(A, 0x1fffffffffffff)`. Masks and flag words read most plainly in
hexadecimal, binary or octal (see [Numbers](#numbers)), though a result is
written in decimal: `band(0xff0f, 0x0ff0)` is `0x0f00`, 3840,
`bxor(0b1100, 0b1010)` is `0b0110`, 6, `band(0o644, 0o222)` is 128, and
`hex(shl(0x1, 52), 1)` is `"10000000000000"`.

The function names are not reserved. A literal that begins with one and
`(` is a call only when a comparator or an operator follows the closing
parenthesis, so `length(a, 4).` is a fact and `length(W, N)` an atom, while
`length(S) > 3` is a call. `not` takes an atom, never a call.

**Aggregates.** `V = reducer { group }` folds a group of rows into one
value and binds it to `V`, or, when `V` is already bound, tests that it
equals that value. The group is a body of its own: positive atoms,
negations and comparisons, separated by commas, in any order.

```prolog
size(C, N) :- course(C), N = count { takes(_, C) }.
credits(P, S) :- student(P), S = sum(K) { grade(P, _, K), K > 0 }.
roster(C, L) :- course(C), L = join(P, ", ") { takes(P, C) }.
best(C, M) :- course(C), M = max(G) { grade(_, C, G) }.
access(U, M) :- user(U), M = bor(F) { holds(U, R), flag(R, F) }.
```

| reducer | result | over no rows |
|---|---|---|
| `count` | the integer number of rows | `0` |
| `sum(X)` | the integer sum of `X` | `0` |
| `bor(X)` | the integer OR of the bits of every `X`; each an integer from 0 to 2⁵³ − 1 | `0` |
| `min(X)`, `max(X)` | the least or greatest `X`, by the order comparisons use | no value: the binding is dropped |
| `join(X, "sep")` | the string of the texts of `X`, separated by `sep`, in the order comparisons use | `""` |

A variable inside the braces that also occurs outside them is **shared**:
it is bound before the aggregate runs, and the group holds the rows that
match its value. Every other variable inside the braces is local to the
group, so it is not a column of a query and does not bind anything outside.
Above, `C` is shared and `P`, `K` and `G` are local. The group of each
`course` value is folded once, and a course with no rows still gets a row:
`0` from `count`, `sum` and `bor`, `""` from `join`. `X` must be a named variable
local to the group and bound by an atom of it.

The group is joined as a rule body is, and each of its **solutions** is one
combination of matched rows, one per positive atom, that passes its tests:
`S = sum(K) { takes(P, C), credits(C, K) }` adds the credits of each
course `P` takes that has a credit row. A group of only negations and
comparisons over shared variables has one solution or none.

A fold counts the **solutions, not the distinct values** of `X`: two
students with equal grades both count, both add to `sum`, and both appear
in `join`, and so do two courses with equal credits above. Under `bor` a
repeated value changes nothing, since the OR of a value with itself is that
value: `access` above holds the union of the flags of a user's roles,
however many of them grant one flag. `join` orders its values by the total order comparisons use (see
Semantics), so its text does not depend on the order the rows were stored
in; equal values are repeated.

A reducer's name is a word of the language only before its braces:
`count`, `sum` and `join` stay usable as predicates and symbols. `min`,
`max` and `bor` are also two-argument functions, and the braces tell them
apart: `M = min(X) { p(X) }` is an aggregate, `M = min(A, B)` a call. An
aggregate may also stand inside an expression, on either side of a
comparison, or in a head: each such aggregate is computed as if assigned
to a variable of its own first, so `N = count { p(_) } + 1` is
`C = count { p(_) }, N = C + 1`, and `total(sum(X) { p(X) }) :- q.`
is `total(T) :- q, T = sum(X) { p(X) }.` That variable is
never shown as a query's column. An aggregate may not stand inside
another aggregate's braces. A wrong number of arguments
(`join takes 2 arguments, not 1`) is a syntax error. The variables inside
the braces must be bound there, by an atom or as shared variables; nothing
inside braces assigns.

**Constraints** use the headless spelling of answer set programming (clingo,
DLV): `:- body.` states that the body must have no match. It is not
Prolog's `:- goal.`, a directive run at load time; awklog's one directive is
`#decl`, below, and it runs nothing.

**Labels.** A constraint may be named by a label before its `:-`:
`known_deps :: :- depends(_, Y), not status(Y, _).` The label is then part of
every violation the constraint reports (see
[Diagnostics](#diagnostics-and-exit-status)), a name that stays the same when
edits move the constraint to another line; an error found in the
constraint before it runs, such as `unsafe constraint known_deps: ...`,
names it too. A label is a name that starts with a lowercase letter, like a
predicate name, but has a namespace of its own, so it may equal one. No two
constraints in a program may share a label. A label may stand only before
`:-`: one on a fact, rule or query is a syntax error.

**Declarations.** A declaration names a relation's columns and gives each one a type, in the
`name: type` spelling of Soufflé's `.decl`:

```prolog
#decl status(task: symbol, state: symbol).
#decl priority(task: symbol, level: 0..100).
#decl title(task: symbol, text: string).
#decl initialized.
```

A column's type is `integer` (any integer the language accepts), an
interval `lo..hi` of integers, bounds included, `symbol`, `string`, or the
name of a declared relation, a *domain*: the column then holds only values
of that relation's first column.

```prolog
#decl student(name: symbol).
#decl course(code: symbol, title: string).
#decl enrolled(student: student, course: course).
```

Here `enrolled(ann, phy101)` is refused unless `course/2` has a row for
`phy101`. A domain-typed column takes the base type of the domain's first
column, followed through domains if that column names one in turn. A
column name is any word, capitalized or not (`#decl edge(From: symbol, To:
symbol).`). A declaration without columns may leave out its parentheses,
as a fact or an atom may: `#decl initialized.` is `#decl initialized().`,
and `#decl done one.` is `#decl done() one.`. A declaration applies to the
predicate of its name and arity, and only declared relations are checked:
a relation without a declaration takes any value in any column, as before.
`#` followed directly by a name is a directive, `#decl` is the only one
(`unknown directive '#define'`), `:` stands only in a declaration and
before a fact's named argument (below), and `..` only in a declaration.
The type words are words only there: `symbol` stays usable as a predicate
or a symbol.

After its columns, a declaration may list *multiplicity clauses*, separated
by commas, that bound how many rows the relation has. The words are
Alloy's: `lone per C` allows at most one row for each value of the columns
`C`, a key; `some per c` requires a row for each value of the domain of
column `c`; and `one per c` is both. `C` is one column name or several in
parentheses, `per (room, hour)`; without `per`, a clause bounds the whole
relation, so `#decl term(name: symbol) one.` asks for exactly one row.

```prolog
#decl employee(name: symbol).
#decl manager(emp: employee, boss: employee) one per emp.
#decl slot(course: symbol, room: symbol, hour: 9..17) lone per (room, hour).
```

Here every employee has exactly one manager, and a room holds at most one
course in a given hour.

The clause `distinct` is about the source text rather than the relation:
it reports a row that more than one fact states. A relation is a set, so
the row is stored once either way, and no multiplicity clause could see
the repeat. All the program's facts count, from every file; a row a rule
derives is not a statement, so a rule may derive a row a fact states.
`distinct` may stand among the other clauses (`one per reg, distinct`).
A restatement is bad data, handled as a fact that does not fit its
declaration is (see "When a row is stored" below): each is reported at its
fact, naming where the row was first stated, so a row stated three times is
reported twice, and the run stops before evaluation, under `-c` too. A fact
that does not fit is reported once however often it is stated, and `-v`
still counts a restatement among the duplicate facts.

```prolog
#decl reserved(device: symbol, bit: 0..15) distinct.
reserved(iob, 3).
reserved(iob, 3).
```

```text
regs.dl:3:1: error: reserved: row stated twice, first at regs.dl:2:1 (distinct): reserved(iob, 3)
```

`per`, `lone`, `one`, `some` and `distinct` are words only among the
clauses.

Each declaration is checked as it is read: a relation is declared at most
once, whatever the arity (`relation status is declared twice`); its column
names are distinct (`column name repeats: task`); an interval is not empty
(`empty interval 100..0`). A clause names columns of its declaration
(`manager has no column staff`), each once; a key of every column is
refused, since a relation never holds a row twice (`lone per (to, from)
names every column of edge, so it always holds; distinct reports a row
stated twice`, without the part after the semicolon when the declaration has
`distinct`), and so is `lone` on a relation without columns, which holds at
most one row anyway (`lone: flag has no columns, so it always holds`);
`some` and `one` take one column, typed by a domain, whose values they
require (`some per course: column course is not typed by a declared
relation, so it has no values to require`); and no two clauses of a
declaration name the same columns (`lone per emp and one per emp name the
same columns`). `distinct` takes no `per` (`distinct takes no per: it is
about whole rows`), and is given at most once (`distinct is given twice`).
Once the whole program is read, a type other than `integer`, `symbol`,
`string` or an interval must name a declared relation, which may be
declared further on (`unknown type int: a column holds integer,
symbol, string, an interval lo..hi or the values of a declared relation`)
that has a column (`ready has no columns, so it cannot be a domain`), and
first columns typed by domains do not go round in a circle (`domain cycle
through course`); a later column may name its own relation, as in `#decl
employee(name: symbol, manager: employee).` A declaration whose name the program uses
only at another arity is an error, since it would check nothing (`priority
is declared with 2 column(s), but the program uses priority/3`). A
declaration whose name nothing uses is no error, and a declaration defines
nothing: a declared relation that no fact or rule defines is empty, and
reading it draws no undefined-predicate warning.

**Named arguments.** A fact of a declared relation may give its arguments
by column name, `column: term`, in any order:

```prolog
#decl register(id: symbol, device: symbol, address: integer, width: 1..32).

register(id: mouse_y, device: iob, address: 0o764104, width: 16).
register(width: 8, address: 0o764110, id: status, device: iob).
register(keys, iob, 0o764100, 16).
```

The row is the one the positional fact would state, `register(mouse_y, iob,
256068, 16)`, so the types, the clauses, `-T`, `-E` and every message that
quotes a row see no difference. A column name is written as its
declaration spells it, capitalized or not. All of a fact's arguments are
named or none is, and a program may mix the two kinds fact by fact. The
declaration may stand after the fact, or in a later file, as for its
other uses. A value is a term, as in any fact; `width:-4` reads as a
name followed by the rule's `:-`, so a negative value needs a space,
`width: -4`. Only a fact names its arguments: in a rule's head, a body
atom or a query a name is a syntax error (`named arguments stand only in
a fact`).

The argument names are checked as the fact is read: `register mixes named
and positional arguments`, `register: column width is given twice`, and
`write ': -' with a space; ':-' begins a rule's body`. The rest need the
declaration, so they are checked once the whole program is read, at the
fact: the relation must be declared (`register has no declaration, so
its columns have no names`), each name must be one of its columns
(`register has no column adress (its columns: id, device, address,
width)`), and each column must be given (`register: column width is not
given`, `register: columns address, width are not given`). Each of these
stops the run at the first, in source order: like a fact with a variable,
it is a mistake in how the program is written, not bad data.

**Blocks.** A fact followed by braces in place of its `.` heads a block of
facts that share its first argument:

```prolog
register(id: reg_mouse_y, device: iob, address: 0o764104, width: 16) {
  register_devs(mouse_y).
  register_devs(csr).
  cite_lines(iob, 82, 91).
  cite_file(document: usim, file: "iob.c", first: 160, last: 167).
  flagged.
}
```

The head is stated as the fact it is, and each fact inside takes the
block's id, the head's first argument as written, before its own:
`cite_lines(iob, 82, 91).` states `cite_lines(reg_mouse_y, iob, 82, 91)`,
and `flagged.` states `flagged(reg_mouse_y)`. A block is only spelling:
each fact is typed, counted and checked as if written out, at its own line
and column, and the same relation may be stated for the same id outside
the block. Whether the id suits an inner relation's first column is that
relation's declaration's own check. The head and the facts inside may be
positional or named; a named head gives the first column first
(`register: a block's head gives the first column, id, first`), and a
named fact inside names every column but the first, which the block gives
(`cite_file: column register is given by the block`). These two are found
once the program is read and stop the run at the first, as the other
named-argument errors do.

The head needs an argument to share (`a block's head needs an argument to
share`). Only facts stand inside: no rule, query, constraint, label or
declaration (`a block holds only facts`), and no block (`blocks do not
nest`); each fact ends with its own `.`, and a block left open reads to
the end of the input (`expected a fact or '}', found end of input`). A
block is a fact, so `-q` refuses one. A relation called `count`, `sum`,
`bor`, `min`, `max` or `join` cannot head a block: before braces those
words begin an aggregate, as anywhere a literal begins.

**`-T`** makes the declarations complete for every value a program states:
each relation that at least one fact states must be declared, whether or
not rules also derive it, and the first fact of one that is not stops the
run (`size/2 has no declaration, and -T requires one`). A relation that
rules only derive is a helper and needs none, since its values come from
rules over stated ones, and nor does a relation that is only read.
Under `-T` a stated relation that nothing reads is reported too (see
[Semantics](#semantics)), so `-T -W` refuses a misspelt fact relation.

**`-E`** writes every declared relation, its column names and its rows, in
place of the queries' output (see [Output formats](#output-formats)).

**`-d`** writes the declarations themselves, their columns, types and
clauses, in place of the queries' output and without evaluating anything
(see [Output formats](#output-formats)), so a loader can learn the types
from the program without parsing `#decl`.

**When a row is stored**, every value must have its column's type, and an
integer in an interval column must lie within the interval. A fact that
breaks this is bad data: it is reported at the fact and not stored, every
such fact is reported, in source order, and the run stops before
evaluation, once the checks due before stratum 0 (below) have reported the
violations among the facts that remain. Those checks do not see a fact left
out, so a row naming a value that only it held, in a column typed by its
relation, is reported too. A row a rule derives that breaks it
is an error in the program, and stops the run at the rule like a failed
evaluation. This holds for any value a head stores: an
arithmetic result is an integer, a text function's result has the type the
table above gives it, so `cat`'s is a string even when it spells a symbol
or a number and `symbol`'s is a symbol, and an aggregate's result is an integer
from `count`, `sum` and `bor`, a string from `join`, and the folded value from
`min` and `max`. The message names the row and the column:

```text
tasks.dl:4:1: error: priority(parser, high): column level holds integers, not the symbol high
tasks.dl:5:1: error: priority(parser, 110): 110 is outside 0..100 (column level)
```

**Before evaluation**, declared columns also refuse what could never match. A
constant of another type in a declared column of any atom or head is an
error (`the integer 3 can never match column state of status/2, which holds
symbols`), and so is a constant compared by `=` with a variable that a
declared column types. In a negated atom, or compared by `!=`, such a
constant makes the literal always true rather than never: that is a
warning (`the symbol old can never match column years of age/2, which holds
integers, so the literal is always true`), and an error under `-W`.
Inside an aggregate's braces such a constant, in an atom or an `=`, only
leaves the group empty, which an aggregate accepts: a warning too (`...,
so the group is always empty`). A
constant of another type ordered against such a variable by `<`, `<=`, `>`
or `>=` gives the comparison a fixed outcome, because the total order puts
every integer before every symbol and every symbol before every string:
`Y > old` with `Y` an integer is always false, `Y < old` always true. Either
is a warning that says which (`the symbol old orders after every value of
column years of age/2, which holds integers, so the comparison is always
false`), and an error under `-W`. A domain-typed column is checked by its
base type here, not by its domain. A
variable that declared columns of positive atoms
or of the head give two types is an error too (`variable 'S' can never match:
column state of status/2 holds symbols, column level of priority/2 holds
integers`). Only declared columns give a type: an expression, an assignment
or an aggregate never does. Inside an aggregate's braces, a shared variable
keeps the type the rest of the body gives it, but the group's own atoms never
type one, since an aggregate succeeds on an empty group too. An interval
is not checked here: a constant outside it simply never matches, and an
ordering against one draws no warning.

**At its check point**, each row of a relation with domain-typed columns is
looked up in its domains, and each multiplicity clause counts the rows of
each key. That needs the relation and its domains complete,
so these checks are interleaved with the strata: a declaration's check
point is the latest of the points at which its relation and its domains are
complete, which for a relation without rules is before stratum 0, and
otherwise the end of its stratum. A relation of facts over a derived domain
is therefore checked only once the domain is derived. A row outside a domain
is reported at the declaration, once per column, quoting the row:

```text
school.dl:3:1: error: enrolled(bob, phy101): phy101 is not a value of course (column course)
```

A clause names the key it finds violated, and for too many rows, quotes
them all:

```text
staff.dl:2:1: error: manager: 2 rows for emp=ann (one per emp): manager(ann, bob), manager(ann, cat)
staff.dl:2:1: error: manager: no row for emp=dan (one per emp)
staff.dl:3:1: error: term: no row (one)
```

Like violated constraints, every violation due at a check point is
reported: declarations in source order, for each its domains and then its
clauses, and the rows of each in the `-s` order, a key where its first row
comes, so the report is the same under either
evaluator; the run then
stops with status 1, runs no later stratum, constraint or query, and prints
no query row (the relation dump still shows what was computed). A domain
only bounds what the column may hold, so a later column may name its own
relation, and each link of a chain of domains is checked by its own
declaration. An evaluation failure in a stratum stops the run there, before
that stratum's check point. `-c` evaluates nothing, so it runs only the
checks due before stratum 0: those of relations of facts over domains that
hold only facts.

A constant written in a domain-typed column, or compared by `=` or `!=`
with a variable such a column types, is looked up in the domain at the
domain's own check point, under `-c` too for a domain that holds only
facts. One that is not a value of the domain is an error where the literal
could never match (`the symbol mht101 can never match column course of
enrolled/2, which holds values of course`), the always-true warning in
a negated atom or a `!=`, and the always-empty warning inside an
aggregate's braces. In a head it is an error, since the rule would derive
a row the declaration refuses (`the rule derives seen(d, X), but d is not
a value of reach (column name of seen/2)`).

A declaration states that a relation exists and how it is used. It adds no
rule and no fact, so deleting a declaration never changes the rows a
program computes: the run computes the same rows or, where a fact names
its arguments, stops, since the names then have no columns. Renaming or
reordering a declaration's columns changes which row a named fact states,
which is what naming them means. What a declaration can change is which
diagnostics the program draws: the declaration's own checks go with it;
under `-T` a stated relation left undeclared is an error; and two warnings a
declaration silences come back. A declared relation is defined, so one with
no facts and no rules in this run draws no undefined-predicate warning, and
a relation whose rows a declaration's checks read is read, so one only used
that way draws no unused-predicate warning (see [Semantics](#semantics)).
The checks read a relation as the domain of a column of a declared relation
the program names, as the domain a `some per` or `one per` clause takes its
values from, and as the domain a rule's constant in a domain-typed column
is checked against; under `-E` every declared relation is read, since the
export writes it. Under `-W` those warnings are errors, so there deleting
a declaration can stop a run that passed. Under `-E` a declaration also
chooses what is written: deleting one removes its relation from the
export, and under `-d` it is what is written. `-v` counts declarations and
`-v -v` marks each declared predicate.

## Semantics

Evaluation is bottom-up. Every rule is applied until no new row can be
derived, and then the queries read the finished relations. The order of
rules in a file, and of literals in a body, does not change the rows of a
run that succeeds. Whether a run fails can depend on where a literal that can
fail sits relative to a guard: `r(0). r(1). r(X), Q = 1 / X, length(X) > 1?`
stops with a division by zero, and `r(X), length(X) > 1, Q = 1 / X?` does not.
The guard rules under Semantics below give the exact order.

- **Relations are sets.** A fact stated twice, or a row derived twice, is one
  row. A query prints each distinct row once.
- **Recursion** may be direct or mutual, and cyclic data is fine: evaluation
  stops when a round derives nothing new.
- **Safety.** Every variable in a rule's head, in a negated literal, in a
  comparison, its expressions included, or shared with an aggregate's braces
  must be bound: by a positive literal of the same body, or by an assignment
  (below). A `_` in a negated literal
  is the one exception (see Existential negation below). The same holds for
  the variables of a query or a constraint. Anything else is rejected before
  evaluation, with the location of the offending literal.
- **`=` binds an unbound variable.** When one side of `=` is a named
  variable that nothing else binds, and every variable of the other side is
  bound, the `=` assigns that variable the other side's value:
  `next_level(C, M) :- level(C, L), M = L + 1.` Either side may be the
  variable (`L * 2 = M` assigns `M`), and the value may be a constant, a
  variable or an expression. Assignments may feed one another in any written
  order, as in `X = Y + 1, Y = Z * 2, n(Z)`. An `=` whose sides are both
  bound only compares them. `X = X + 1`, two `=` that each wait for
  the other, and `_ = 3` assign nothing, and are unsafe. A negation or a
  comparison over an assigned variable runs after the assignment, wherever
  it is written.
- **Stratified negation.** `not p(X)` is true when that row is absent from
  `p`, and awklog arranges for `p` to be complete before any rule that negates
  it runs. A program in which a predicate depends on itself through a
  negation (`a(X) :- b(X), not c(X).  c(X) :- b(X), not a(X).`) has no such
  arrangement and is rejected.
- **Stratified aggregates.** An aggregate reads its relations whole, so
  they must be complete before it runs: every predicate inside its braces,
  negated or not, lies in a lower stratum than the rule's head, exactly as a
  negated one does. A predicate that depends on itself through an aggregate
  (`deg(X, N) :- edge(X, _), N = count { deg(_, _) }.`) is rejected with
  `program contains recursion through an aggregate: deg/2`.
- **Existential negation.** A `_` in a negated literal matches every value:
  `not edge(X, _)` is true when no row of `edge` has `X` in its first
  column, whatever the second holds, and `not edge(_, _)` is true when
  `edge` is empty. The `_` needs no positive literal to bind it; every named
  variable still does.
- **Values are typed.** `=` and `!=` compare type and value together, so the
  symbol `foo`, the string `"foo"` and the integer `42` are all different
  from each other and from the string `"42"`.
- **Every value is ordered.** `<`, `<=`, `>` and `>=` compare any two values
  by one total order, the one `-s` sorts by:
  - integers first, then symbols, then strings;
  - integers numerically, so `9` comes before `10` and `-20` before `-3`;
  - symbols by spelling and strings by contents, byte by byte as unsigned
    bytes, a prefix before any longer value: `""` before `"a"` before `"ab"`,
    and `"Z"` before `"a"` before any byte above 0x7f.

  An ordering never fails, whatever its operands hold, so text can be
  compared too: `released(P, D), D >= "2024-01-01"` keeps the ISO dates from
  2024 on. Values of different types order by type alone, so `X < foo` is
  true for every integer and `X > 0` for every symbol and string. That holds
  for constants too: an ordering against a constant of another type is legal,
  and is decided by type.
- **Arithmetic can fail.** Every operand must be an integer and every
  result must lie within ±(2⁵³ − 1), the range of every integer (see
  [Numbers](#numbers)). A step fails on an operand that is not an integer
  (a symbol or a string from the data, say), on a result beyond that range,
  and on a zero divisor. A text function fails only as described
  under [The language](#the-language): `substr` on a position or length
  that is no such integer, `hex` or `oct` on a value or width outside its
  range,
  `symbol` on a value that spells no symbol, `integer` on one that spells
  no integer within that range, `band`, `bor`, `bxor`, `shl` and `shr` on
  an operand or a count outside its range, `shl` on a result beyond that
  range, and `cat`, `upper`, `lower`
  or `substr` on a result longer than 65,536 bytes. An aggregate fails when `sum` meets a value that is no such
  integer or reaches a total beyond that range (its partial sums may pass
  it, in whatever order the rows come), when `bor` meets a value that is
  no integer from 0 to 2⁵³ − 1 (`operand of bor is -1, not from 0 to
  9007199254740991`), and when `join` would build a
  string longer than 65,536 bytes; it is reported at the aggregate's
  variable. Whether an aggregate fails does not depend on
  the evaluator, but when several of its values are bad, `sum` or `bor`
  names the first it meets in the order the rows are stored, so which one
  it names may. The first failure stops the run,
  reported at the operator or call that failed (see
  [Diagnostics](#diagnostics-and-exit-status)). A comparison without an
  operator or a call never fails, and neither does one whose only call is
  `is_symbol` or `is_integer` of a plain term, or `matches` of a plain
  term and its pattern; each runs as soon as its
  variables are bound, before every comparison that can fail, wherever it
  is written: so in
  `ratio(N, D), N / D > 3, D != 0` the guard `D != 0` keeps the zero
  divisor away from the division, and in `raw(T), S = symbol(T),
  is_symbol(T) = 1` the guard keeps a bad name away from `symbol`. An
  `is_symbol`, `is_integer` or `matches` over an argument that can fail,
  such as `is_symbol(substr(T, 2, 5))`, can fail too and runs among the
  others.
  Comparisons that can fail run last, and so do aggregates: each
  time, the first one written whose inputs are bound runs next, so one of
  them guards another only when it runs first. A guard over a variable an assignment computes runs as
  soon as that assignment has, so in `r(N, M), Q = N / D, D != 0, D = M - 1`
  the guard still protects the division; but `E = N / (M - 1)` written
  before `D = M - 1, D != 0` runs first and is not protected.
- **An undefined predicate is empty.** A predicate used in a body or query but
  given no facts and no rules is treated as an empty relation, with a warning
  on standard error. This lets a program run when the file holding some of its
  facts is left out. A declared predicate is defined by its declaration,
  so `#decl blocked(from: symbol, to: symbol).` lets
  `ok(X, Y) :- edge(X, Y), not blocked(X, Y).` run without the warning in a
  run that states no `blocked` rows. An undeclared misspelt predicate in a
  body shows up as this warning and not as an error. Once the relation is
  declared, a misspelt fact relation such as `colur(a).` beside
  `#decl colour(node: symbol).` draws no warning in a plain run: `colour/1`
  is just empty, and `colur/1` is a stated relation, which only `-T`
  reports, as undeclared or, if it is declared too, as never used.
- **A derived predicate nothing reads draws a warning.** A predicate defined
  by at least one rule, but named in no rule body (negated or not), in no
  constraint, in no query (in the program or given with `-q`) and in no
  declaration's checks, is reported at the head of its first rule. Under
  `-E` every declared relation counts as read, since the export writes
  it. Such a rule computes nothing anyone sees, and the usual cause is a
  misspelt head, which would otherwise quietly drop the check the rule was
  written to be.
- **Under `-T`, a stated predicate nothing reads draws a warning.** A
  predicate that only facts state, and that no rule, constraint, query or
  declaration's check reads, and that `-E` does not export, is reported at
  its first fact, so
  `colur(red).` next to a program that reads `colour/1` fails under `-W`.
  Without `-T` a fact file may carry relations a given program has no use
  for, and such a predicate draws no warning; one that rules also define
  draws only the derived-predicate warning. Both kinds of warning come out
  in source order.
- **Constraints** run once every stratum is complete, before any query. A
  row that satisfies a constraint's body is a violation; a binding whose
  expression fails is not one, but stops the run as a failure. Every
  violation is reported on standard error (see
  [Diagnostics](#diagnostics-and-exit-status)), and once all constraints
  have run the program exits with status 1 without printing any query
  result. A constraint defines nothing, and the predicates in its body count
  as used. `-c` checks constraints like the rest of the program but does not
  evaluate them, so a constraint the data violates still passes `-c`. `-n`
  hides query rows only: violations are still reported, and the run still
  fails.

## Numbers

An integer lies within ±(2⁵³ − 1), ±9,007,199,254,740,991. awklog stores
integers as the host awk stores numbers, IEEE-754 doubles on every awk it is
tested with, and within that range a double holds every integer exactly, so
each integer is one value with one spelling, and arithmetic on it is exact.

A literal outside the range is an error where it is written, in a fact, a
rule, a query, `-q` or a `#decl` interval:

```text
$ printf 'n(9007199254740993).\n' | awklog
<stdin>:1:3: error: integer 9007199254740993 is outside the exact range -9007199254740991..9007199254740991; write it as a string
```

A step of arithmetic whose result would leave the range fails (`integer
overflow: 9007199254740991 + 1`). The bound is one less than 2⁵³ because
the exact sum 2⁵³ + 1 rounds to 2⁵³, so only a result strictly inside 2⁵³
is known to be exact. A leading zero is not significant, so `007` and `7`
are one value; it selects no base, so `017` is 17. `/` and `mod` are
computed with `int()`, which truncates, and never with an awk's `%`; a
computed zero is always `0`, never `-0`, and so is the literal `-0`.

An integer literal may also be written in octal after the prefix `0o`, in
hexadecimal after `0x`, or in binary after `0b`: `0o755` is 493, `0xff` is
255 and `0b101` is 5, in a fact, a rule, a query, `-q` or a `#decl`
interval (`mode: 0..0o7777`, `byte: 0..0xff`). Hexadecimal digits may be
upper or lower case, mixed freely (`0xAbC` is 2748), and there is no
exponent, so `0x1e3` is 483. It is the same integer however it is spelled,
so `p(0x1f)`, `p(0o37)`, `p(0b11111)` and `p(31)` are one fact, and output
writes it in decimal; `hex` and `oct` spell a value in another base. The
largest literals are `0x1fffffffffffff`, `0o377777777777777777` and `0b`
followed by 53 ones. The prefix is lowercase only, and an uppercase one is
reported at its `0`: `integer prefix '0X' must be lowercase: '0x'`. A sign
joins a prefixed literal as it joins decimal digits (`-0x10` is -16), and
the range error quotes the literal as written: `integer 0x20000000000000
is outside the exact range ...`. A prefixed literal runs to the end of its
word, and every byte after the prefix must be a digit of its base, so a
stray byte is reported where it stands: `'8' is not an octal digit`, `'g'
is not a hexadecimal digit`, `'2' is not a binary digit`, and `'_' is not
a hexadecimal digit` for `0xffff_0000`, since there is no digit
separator; the prefix alone is `expected a hexadecimal digit after '0x'`.
So `0x1fmod 2` is an error where `31mod 2` is legal; a space before `mod`
avoids it. An operator or `..` ends the word, so `0xe+1` is 15.

Larger numbers, such as 64-bit identifiers, hashes and timestamps in
nanoseconds, are written as strings or symbols. Equality on those is exact,
but an ordering compares them as text, byte by byte, and not as numbers:
`"9" > "10"`.

## Output formats

A row is one line: its columns are the query's named variables, in the order
they first appear in the query. A query with no named variables prints `true`
or `false`. Rows come out in whatever order evaluation reaches them. That
order is not specified, and it differs between `-D naive` and `-D semi`, so
use `-s` wherever it matters.

These formats are stable, and the rules below are their specification:

- **text** (default). Columns are separated by one space. Symbols and integers
  are printed as they are. A string is always printed in double quotes, with
  the same escapes as the source language, so every value reads exactly as it
  would be written in a program and reads back with its type: the symbol
  `foo` prints as `foo`, the string `"foo"` as `"foo"`, the integer `42` as
  `42` and the string `"42"` as `"42"`.
- **csv** (RFC 4180). Columns are separated by commas. A field is quoted when
  it contains a comma, double quote, CR or LF, or begins or ends with a space.
  Inside quotes, a double quote is doubled. Nothing else is escaped. A row
  whose only field is the empty string is written as `""`.
- **tsv**. Columns are separated by one tab. Fields are never quoted. A
  backslash, tab, newline and carriage return are written as `\\`, `\t`, `\n`
  and `\r`, so every row is exactly one line and every column exactly one
  field. A row whose only field is the empty string is written as `\e`; an
  empty field in a row of two or more columns is left empty, as the tabs
  around it already show it. A value holding a backslash and an `e` is
  written `\\e`, so the two never meet, and a reader may treat `\e` as one
  more escape, standing for nothing.

No row in any format prints as an empty line, because a blank line only
ever separates the blocks of two queries (or of two relations under `-E`).

csv and tsv print a value without its type, so the symbol `foo` and the
string `"foo"` look alike there, as do the integer `42` and the string
`"42"`, and a query can print two rows that look identical but are distinct.
text never does.

**`-s`** sorts each query's rows by their values, not by their printed text.
Rows compare column by column, from the first, and values compare by the
order `<` uses (see [Every value is ordered](#semantics)), so `9` comes before
`10` and an integer before any symbol.

This is the order relic's `-s` sorts by. It is total, since no two rows of a
result are equal, so a sorted result is the same under both engines and
every awk. Each query is sorted on its own, so the blank-line-separated
blocks stay intact, and the output format does not affect the order: a csv
value holding a newline sorts with its row. Byte order needs the C locale,
since BWK awk and gawk `--posix` otherwise compare strings by the locale's
collation; the wrapper always runs awk with `LC_ALL=C`, and `awklog.awk` run
directly refuses an awk that would collate.

**`-E`** writes every relation the program declares with `#decl` (see
[The language](#the-language)) in place of the queries' rows, as rows of
the chosen format, so another program can read the relations without
parsing Datalog. The export carries names, column names and values but not
column types: those stay in the `#decl` source, and in csv and tsv a symbol
and a string print alike. Each declared relation, in the
order of the declarations, is one block. A block is:

1. a two-column row: the relation's name and arity, `employee/2`, and its
   number of rows, so `employee/2 3` in text, `employee/2,3` in csv and
   `employee/2<TAB>3` in tsv;
2. the column names, in order, as a row: a header line in csv and tsv;
3. exactly that many rows of the relation, written as a query's rows are
   and sorted as `-s` sorts them (in csv a row is one record, which may
   span lines).

The count is what ends a block, so a reader need not look for the blank
line that separates blocks, though no row prints as one. A relation
without columns has no header line, since an empty one would print as an
empty line; its count is 1 or 0, and the one line after the name line
is `true` or `false`, as a query with no named variables prints. A
relation with columns but no rows has the name line, with count 0, and the
header line only. Nothing else reaches standard output: the queries in the
program still run, so one that fails still fails the run, but their rows
are not printed. A run that fails, or that a constraint or a declaration's
check stops, writes no export at all, and the export's lines count toward
`-L` like query rows. A program with no declarations exports nothing. `-s`
changes nothing under `-E`, and `-E` with `-c`, `-n` or `-q` is a usage
error, since each would leave the export unwritten or unread.

```text
$ cat staff.dl
#decl dept(name: symbol).
#decl employee(name: symbol, dept: dept).
dept(sales). dept(support).
employee(bob, support). employee(ann, sales).
$ awklog -E -F csv staff.dl
dept/1,2
name
sales
support

employee/2,2
name,dept
ann,sales
bob,support
```

Each block in csv or tsv is a header and its rows after one extra first
line, so a spreadsheet or a database's bulk loader takes it once that line
is cut off.

**`-d`** writes the program's declarations in place of the queries' rows:
the schema a loader needs, with no data files. It evaluates nothing: it
reads, checks and loads the program as `-c` does, so a program that fails
`-c` writes no schema, and the queries do not run. Each declaration, in the
order of the declarations, is a `relation` line, followed by a `column` line
for each of its columns, in order, and a `clause` line for each of its
clauses, in the order they are written:

- `relation NAME ARITY`;
- `column NAME POSITION COLUMN TYPE BASE`, where `POSITION` counts from 1,
  `TYPE` is the column's type as declared (`integer`, `symbol`, `string`,
  an interval `LO..HI` written in decimal whatever base the source used, or
  the name of the relation that is its domain), and `BASE` is `integer`,
  `symbol` or `string`, the type its values carry, which for a domain is
  the domain's own base, followed through a domain over a domain;
- `clause NAME WORD [COLUMN ...]`, where `WORD` is `lone`, `one`, `some` or
  `distinct` and the columns are those after its `per`, in column order,
  not the order the `per` lists them in; a clause without `per` and
  `distinct` have none.

The fields are separated by a tab under `-F text` and `-F tsv`, and by a
comma under `-F csv`. No field ever needs quoting or escaping, since each is
a word, an integer or an interval, so the three formats differ only in the
separator. A program with no declarations writes nothing. The lines count
toward `-L` like query rows. `-c` changes nothing under `-d`, and `-d` with
`-E`, `-n` or `-q` is a usage error.

```text
$ cat devices.dl
#decl device(name: symbol).
#decl register(id: symbol, dev: device, width: 1..0x20)
	one per dev, lone per (width, id), distinct.
$ awklog -d -F csv devices.dl
relation,device,1
column,device,1,name,symbol,symbol
relation,register,3
column,register,1,id,symbol,symbol
column,register,2,dev,device,symbol
column,register,3,width,1..32,integer
clause,register,one,dev
clause,register,lone,id,width
clause,register,distinct
```

## Diagnostics and exit status

Errors and warnings go to standard error as `file:line:column: message`. A
program read from standard input is called `<stdin>`, and a query given with
`-q` is called `<query>`:

```text
bad.dl:2:8: syntax error: expected ')', found 'c'
rules.dl:1:1: error: unsafe rule: variable 'X' in the head of p/1 is not bound by a positive body literal or an assignment
<stdin>:1:1: error: program contains recursion through negation: a/1
<query>:1:8: syntax error: expected a term, found end of input
```

An error in the program stops the run at the first one; there is no error
recovery. A fact whose named arguments do not fit its declaration is such
an error, and so is a block written wrongly:

```text
devices.dl:40:1: syntax error: a block's head needs an argument to share
devices.dl:44:3: syntax error: a block holds only facts
devices.dl:44:3: syntax error: blocks do not nest
devices.dl:40:1: error: register: a block's head gives the first column, id, first
devices.dl:47:3: error: cite_file: column register is given by the block
```

A fact inside a block is reported at its own line and column, the head at
the block's start. A malformed pattern of `matches` is reported at its
string literal, naming the pattern as the literal would spell it and the
offending byte's position in the pattern itself, after the literal's
escapes:

```text
rules.dl:7:44: syntax error: pattern "[A-Z{4}": '[' at byte 1 is not closed
rules.dl:7:44: syntax error: pattern "*a": nothing to repeat at byte 1
rules.dl:7:44: syntax error: pattern "a{3,2}": count at byte 2 runs backwards
rules.dl:7:44: syntax error: pattern "[z-a]": range at byte 2 runs backwards
rules.dl:7:44: syntax error: pattern "a|b": '|' at byte 2 must be escaped
rules.dl:7:44: syntax error: pattern "[]": class at byte 1 is empty
rules.dl:7:44: syntax error: pattern "a{3": count at byte 2 is malformed
rules.dl:7:44: syntax error: pattern "a{9007199254740992}": count at byte 2 is outside the exact integer range
rules.dl:7:44: syntax error: pattern "a\\": '\' at byte 2 escapes nothing
rules.dl:7:44: syntax error: the pattern of matches is written as a string literal
```

Errors in the data are listed in full, and then the run stops
with status 1: every fact that does not fit its declaration, every
restatement of a row of a `distinct` relation, every violation of a `#decl`
due at a check point (see [The language](#the-language)), and every violated
constraint (below). Usage errors carry no location: `awklog: unknown output
format: json`, `awklog: notes.dl: cannot open`.

**Standard output is all or nothing.** Query rows and the export of `-E` are
held back until the last query has run, and the schema of `-d` until the
checks `-c` runs have passed. A run that stops with an error, a failed
evaluation or a violated constraint writes no row at all, not even those of
the queries that ran before the failure. The exit status is the signal to
read: an empty standard output is also what a query with no rows produces,
so a pipeline that consumes awklog's output should check its status, with
`set -o pipefail` or its equivalent, rather than take empty output for an
empty answer.

A program file that holds a NUL byte anywhere, comments included, is refused
by the wrapper before awk runs, with status 1 and the first NUL's line and
column: `notes.dl:3:12: syntax error: NUL byte in program`. BWK awk ends a
line at a NUL and silently drops the rest of it, where mawk and gawk read on,
so the same file would otherwise mean different things under different awks.
The check covers ordinary program files only, since the wrapper must read a
file twice: standard input, a pipe, any path under `/dev` and any symbolic
link are not checked, and there a NUL in a string literal is the error above
under mawk and gawk but cuts the line short under BWK awk. Every file is
checked before any is parsed, so with several files a NUL in a later one is
reported ahead of a syntax error in an earlier one.

Every message awklog writes to standard error is printable ASCII. A
message quotes file names, queries, values and stray bytes as they are, and
a terminal acts on the control sequences and invisible format characters
those may hold, so `awklog.awk` writes each byte outside 0x20 to 0x7e --
every control byte, DEL, and every byte from 0x80 up, which takes in each
byte of a non-ASCII UTF-8 character -- as `\xHH` in lowercase hex. A file
name or a string value holding `é` shows as `\xc3\xa9`. The wrapper's own
messages, which quote option values and file names, show each such byte,
newline included, as `?`:

```text
notes\x1b[7m.dl:6:1: error: constraint violated: X="caf\xc3\xa9"
awklog: unknown output format: ?[31m
```

The escaping makes a message safe to display, not reversible: a name that
holds the four characters `\x1b` reads the same as one that holds an ESC
byte. Standard output is not escaped: query results are written as the
[output formats](#output-formats) describe, UTF-8 and all. Nor is a
message from awk itself: run directly, without the wrapper, `awklog.awk`
leaves a file operand awk cannot open for awk to report (see
[Running awklog.awk directly](#running-awklogawk-directly)).

Warnings say `warning:` where errors say `error:`. They do not stop the run
or change the exit status. The warnings are:

- an undefined predicate ([Semantics](#semantics));
- a derived predicate nothing reads ([Semantics](#semantics));
- under `-T`, a stated predicate nothing reads ([Semantics](#semantics));
- a literal a declaration makes always true ([The language](#the-language));
- an ordering a declaration makes always true or always false
  ([The language](#the-language)).

**`-W`** treats warnings as errors. Each is reported with `error:` in place
of `warning:` and the same text, and, like any error, the first one stops the
run with status 1, always before any output is written. Most warnings come
before evaluation; a few arise only after part of the program has been
evaluated. Stopping at the first matches the rest of awklog: fix it and run
again. A program that
draws no warning runs under `-W` exactly as without it, so
`awklog -c -W rules.dl` is a check that fails on anything doubtful:

```text
$ awklog -c -W rules.dl
rules.dl:4:1: error: predicate eror/1 is derived but never used
```

**A violated constraint** is reported once per violating row, at the
constraint's location, with its named variables in order of first appearance
and their values written as the text format writes them. A constraint with
no named variables says only that it is violated. A labelled constraint has
its label after the word `constraint`, and its location is the label's:

```text
checks.dl:12:1: error: constraint violated: X=planner, S="blocked"
checks.dl:12:1: error: constraint violated: X=storage, S="on hold"
checks.dl:15:1: error: constraint violated
checks.dl:17:1: error: constraint has_lead violated: T=deploy
checks.dl:18:1: error: constraint no_orphans violated
```

Here, unlike every other error, the first violation does not stop the run. A
violation is a fact about the data, not a mistake in the program, and a
constraint exists to list every bad row. So every constraint runs, every
violation is reported (constraints in source order, each one's rows in the
order `-s` sorts by), and then the run exits with status 1 without printing
any query result. `-W` does not change this; a violation is an error
already.

**An evaluation failure** is reported at the operator or call that failed,
with the operands that failed it, and like any other error the first one
stops the run: no later binding, stratum, constraint or query runs, and
nothing is printed on standard output. Whether a program fails does not depend on the
evaluator (`-D`) or on `-I`, but when several bindings would fail, which one
is met first, and so reported, may:

```text
prices.dl:9:18: error: operand of '*' is the symbol foo
```

| status | meaning |
|---|---|
| 0 | success, including a run that printed warnings without `-W` |
| 1 | an error in the program or a query: syntax, safety or stratification; a violated constraint; a failed evaluation or a row a declaration refuses; a crossed [limit](#limits); with `-W`, also any warning |
| 2 | a usage error: an unknown option, format or mode, `-E` with `-c`, `-n` or `-q`, `-d` with `-E`, `-n` or `-q`, a limit that is not a number in its range, a locale that changes how awk counts or orders text, or maps case for a program that calls `upper` or `lower`, or an on/off switch other than 0 or 1 when `awklog.awk` runs directly, a file operand that is missing, unreadable or a directory, or `awklog.awk` not found |

## Running awklog.awk directly

The wrapper is only a convenience. The engine runs on its own under any awk:

```sh
LC_ALL=C awk -f awklog.awk graph.dl
LC_ALL=C awk -v awklog_query='path(a, X)?' -v awklog_format=csv -f awklog.awk graph.dl
```

Every option has an `awklog_*` variable: `awklog_query` (several queries
separated by newlines), `awklog_format`, `awklog_mode`, `awklog_sort`,
`awklog_quiet`, `awklog_check`, `awklog_scan` (`-I`), `awklog_cells` (`-L`),
`awklog_steps` (`-S`), `awklog_typed` (`-T`), `awklog_export` (`-E`),
`awklog_schema` (`-d`), `awklog_verbose` and `awklog_werror`. Each can also be given as an
`AWKLOG_*` environment variable, which is how the wrapper passes them. The
environment is used because `awk -v` interprets backslash escapes in its
value and would corrupt a query holding a `\n` inside a string. When both
are set, `-v` wins, unless its value is empty: an empty `-v` assignment
counts as not given, so it cannot clear a setting the environment makes.
Mind that same escape processing when passing a query with `-v` yourself.
The on/off switches (`awklog_check`, `awklog_quiet`, `awklog_scan`,
`awklog_sort`, `awklog_typed`, `awklog_export` and `awklog_werror`) take
`0` or `1`; any other value is a usage error rather than a quiet "off". The
limits (`awklog_cells` and `awklog_steps`) take decimal digits, as `-L` and
`-S` do; anything else, or a number past the limit's maximum, is a usage
error.

Three things the wrapper does are not done without it. It runs awk with
`LC_ALL=C`, because awklog counts columns and lengths and compares text in
bytes, and under another locale awk may not: gawk counts characters under
UTF-8, so a diagnostic would point at the wrong column; BWK awk and gawk
`--posix` compare strings by the locale's collation, so an ordering on text
could hold or fail differently (`"Z" < "a"` is false under `en_US.UTF-8`)
and change the derived relations and the constraints' verdicts, not only
the order `-s` prints. A direct run checks the awk in hand before it reads
anything, and if that awk does any of this it stops with
`awklog: the locale changes how awk counts or orders text; run with
LC_ALL=C` and status 2. An awk that behaves as in the C locale anyway, as
mawk does under any UTF-8 locale, runs as usual. A program that calls
`upper` or `lower` also needs `toupper()` and `tolower()` to change the
ASCII letters alone; a locale whose case mapping changes other bytes (a
Latin-9 one, or on some hosts a UTF-8 one under mawk) is refused when the
program is read, with `awklog: the locale maps the case of bytes other than
ASCII letters; run with LC_ALL=C` and status 2. That is why the commands
above set `LC_ALL=C`. A file operand awk cannot read is reported by awk
itself, in its own words and with the name unescaped. And no file is checked
for a NUL byte: under mawk and gawk a NUL in a string literal is still the
control byte error, and one outside strings and comments an unexpected
character, but BWK awk ends a line at a NUL, so a direct run under it reads
that line only up to the NUL.

Diagnostics go to `/dev/stderr`. On a system without it, set `AWKLOG_STDERR`
(or `-v awklog_stderr=`) to another file.

## Limits

awklog is meant for small-to-medium programs: hundreds of rules and tens of
thousands of facts. A join reads a literal whose arguments are partly bound
through an index on those arguments, so in `p(X, Z) :- a(X, Y), b(Y, Z).`
each row of `a` costs about as many row comparisons as `b` has rows with
that `Y`, not all of `b`. A literal with nothing bound still scans its whole
relation, so a body whose literals share no variables costs the product of
their sizes. awklog orders each body so that already-bound variables and
small relations are used first, and recursion only revisits rows that are
new.

Indexes cost memory: about one entry per row of a relation for each set of
its argument positions some literal looks it up by, plus a key and a count
for each distinct combination of values at those positions. Which sets are
used comes from the program text, not the data, so the number of indexes is
bounded by the program; they are kept for the whole run. That holds for a
literal read only once, too: a query such as `edge(X, 5)?` builds a full
index of `edge` on its second column, costing one scan and about one entry
per row, though a single scan would have answered it.

An aggregate joins its group once for each new set of values of its
shared variables, each atom reading the rows that match its bound arguments
(the shared variables, any constants and what the group's earlier atoms
bound) through the same index a join would use:
`N = count { takes(_, C) }` for every course reads only that course's rows
of `takes`, so its cost is about the size of `takes` in all. Under `-I`, or
when nothing in an atom is bound, that atom scans the whole relation instead, so
the same program costs the number of courses times the size of `takes`.
The result is kept for the rest of the run, one cell each, so a set of
values met again costs one lookup.

A domain check reads every row of its declared relation once, at the
check point, and looks each domain-typed value up in the domain: one
lookup of the row for a domain of one column, else one in the domain's
index on its first column, built at the first lookup unless a join built
it already, and charged one cell per distinct value. So the checks cost
about one scan of each relation with a domain-typed column and at most one
index per domain. A `lone` clause scans its relation once and keeps
one cell per distinct key; a `some` clause scans its column's domain once
and looks each value up in the relation's index on the column, built and
charged like a domain's. The checks due at a check point first only
count, reading the rows in storage order, and charge these tables to `-L`
as they go; only a check that finds a violation then reads its rows again,
sorted, to report them in the `-s` order, and of a `one` clause only the
side that failed. That second pass sorts, once per violated check, the
relation for `lone`, the domain for `some`, and for a domain check only the
rows outside it, and is charged nothing, since the run stops right after
it. So a cell or byte limit crossed at a check point
stops the run before anything due there is reported, located at the
declaration being checked:

```text
staff.dl:2:1: error: more than 2097152 cells while checking declarations; the checks need a larger -L
```

The lines `-E` and `-d` write are charged as query rows are, and a
crossing while writing them is located at the declaration being written:

```text
staff.dl:2:1: error: more than 2097152 cells while writing the export; the export needs a larger -L
```

The join recurses once per body literal, so a statement (a rule body, a
query or a constraint) holds at most 256 literals, those inside an
aggregate's braces included: `statement longer than 256 literals`. An expression holds at most 128 steps, each operand, operator and
call one (`expression longer than 128 steps`), and at most 32 levels of
parentheses, unary minus and calls (`expression nested more than 32 levels
deep`). Each is a syntax error at the literal, step or level that is one too
many.

A string a text function computes holds at most 65,536 bytes, so that a
rule that doubles a string each round stops within a few steps instead of
filling memory before the byte budget below can charge it: `string longer
than 65536 bytes`, an evaluation failure at the call. `cat` adds up its
parts' lengths before it joins them. A name (a predicate, symbol, variable
or label) holds at most 65,536 bytes too, a syntax error at the name (`word
longer than 65536 bytes`). A string literal has no such cap, so a fact may
carry a long text, and `length` reads it whole; `symbol` refuses one longer
than a name, since no program could spell its symbol (`value of symbol is a
string longer than 65536 bytes`), and `is_symbol` gives it `0`. `integer`
does not quote back a string that long either: `value of integer is a
string longer than 65536 bytes`, or, when it spells an integer literal
past the range, `value of integer is a string of digits longer than 65536
bytes, outside the exact integer range`.

Every table that grows with the data is charged one **cell** per entry:
stored tuples, the distinct keys of an index a negation or a domain
looks values up in, the results of aggregates and the
values a `join` aggregate holds while it sorts them, the rows a query or
constraint has seen and the rows it keeps for sorting, and the lines held
for standard output, the export's included.
Nothing is refunded. Past the cell limit, `-L` (2,097,152 by default, at most
4,294,967,296; `-L 0` for none), the run stops with status 1:

```text
loop.dl:2:1: error: more than 2097152 cells in stratum 0; the program may not terminate or needs -L
```

A rule that computes a new value every round, such as
`n(Y) :- n(X), Y = X + 1.`, never reaches a fixpoint, and the cell limit is
what stops it.

Evaluating a stratum, the error is located at the stratum's first rule and
names its number, which the program text fixes, so both engines report the
same crossing; afterwards it is located at the constraint or query. A rule
looks up the index of each negation with a `_` before its join, and is
charged for it even when the join never reaches that negation, so that the
cells a run takes are the same under both engines and under `-I`. Loading facts is charged
too, under `-c` as well, since the limit guards memory and the facts take
it; a crossing there is located at the fact and says only that the limit
was crossed:

```text
big.dl:9:1: error: more than 2097152 cells while loading facts; the facts need a larger -L
```

The bytes of the stored values have a budget of
256 per cell of the limit (536,870,912 by default), reported the same way as
`more than 536870912 bytes of strings`. The default is a guard for memory,
not a budget: a cell costs from about 450 bytes (mawk, a two-column tuple of
integers) to about 2.2 KB (gawk, eight columns), so a run stopped by the
default has taken about 1 to 2.5 GB under most programs, and up to about
5 GB for wide tuples under gawk. The program text itself is not counted;
a program of stated facts takes about 1.3 KB (mawk) to 3 KB (gawk) per
three-column fact in all, its text and its charged cell included.
Join indexes are not charged either, beyond the one cell per distinct key
of an index a negation or a domain looks values up in: which ones a run
builds depends on its plans, which differ between the engines, and each
holds about one entry per row of its relation.

A join that stores nothing grows no table, so the **step limit**, `-S`, counts
the candidate tuples joins and aggregates examine, and the comparisons sorts
make, `join`'s included, and stops the run past it:

```text
pairs.dl:3:1: error: more than 1000000 evaluation steps in stratum 0; the program may not terminate or needs -S
```

It is located at the rule whose join was running, or at the constraint or
query, since step counts differ between the engines in any case. There is no step limit by default
(`-S 0`), since how long a program deserves to run is the caller's call. The
two engines examine different numbers of tuples, and so do runs with and
without `-I`, so whether a run near the step limit crosses it depends on
the engine. `-v` reports how many cells, bytes and steps a run used, which
are the smallest limits it passes with ([Usage](#usage)).

Output does not stream. Query rows are kept in memory and written only when
the run is done, so that a failed run writes none (see
[Diagnostics](#diagnostics-and-exit-status)); a query with many rows costs
memory for all of them, and nothing appears on standard output until the
last query has run.

Under BWK awk, string operations cost time proportional to the length of the
line being scanned, so one very long line is slow to read in: 20,000 facts
take about 0.5 s written one per line, but about 8 s written on a single line.
Keep to roughly one statement per line and this does not come up.

## Portability

`awklog.awk` uses POSIX awk only: no gawk extensions, no arrays of arrays, no
`asort`, no `length()` of an array, no whole-array `delete`, and no external
command. The wrapper is POSIX `sh`. The test suite runs every case under
each of these, and all pass:

- BWK awk 20200816 (macOS `/usr/bin/awk`)
- mawk 1.3.4
- gawk 5.4.1
- gawk 5.4.1 `--posix`

## Design

awklog aims to be small enough to read in one sitting, so it favours plain
code over clever code and gives up speed where speed would cost clarity.

**Two files.** The `awklog` wrapper parses the command line with `getopts`,
checks the options and file operands, and runs awk on `awklog.awk`. It passes
settings in the environment (`AWKLOG_*`) rather than with `awk -v`, because
`-v` would process backslash escapes in a query. `awklog.awk` does everything
else.

**One pass, then a pipeline.** awk's main loop only collects source lines,
with the file and line number each came from. All the real work happens in
`END`, in order:

1. **Lex and parse.** A hand-written lexer walks a (line, column) cursor over
   the saved lines, so every token knows its `file:line:column` for free.
   Adjacent string literals become one token there, at the first part's
   location, so the parser never sees the parts. The parser is recursive
   descent with one token of lookahead, and a second only to tell whether
   a statement starts with a label, whether a literal that starts with a name
   is an atom or an operand (`foo = X`, `n mod 2 = 1`), and whether a head's
   first argument is named. A literal that starts with a function's name and
   `(` is told apart by a scan past the parenthesized group, which stops at
   the end of the statement or at a lexical error, left for the parser to
   report in its turn; only those literals pay for it. So is an aggregate,
   by a scan past `V =`, the reducer's name and its arguments to the `{`,
   and on to the token after the `}`, which tells an aggregate alone from
   one inside an expression; only a literal that starts with a variable,
   or a reducer's name, pays for that. A group's literals follow its
   aggregate in the body's numbering, each marked with the aggregate whose
   braces hold it, and every variable records whether it occurs inside
   braces, outside, or both. An aggregate inside an expression, and an
   expression in a head, are rewritten there into what a user could
   write: a variable the parser makes up (`_1`, a name no text can spell)
   assigned by the aggregate or by an `=` at the end of the body, which
   the planner then places like any other. An expression is
   parsed into a postfix program, in which a call is one step that pops its
   arguments, so evaluating it is a loop over a value stack. The pattern
   of a `matches` call is compiled there, once per distinct pattern, into
   a list of items, each a class of byte ranges and a count; a match keeps
   the set of text positions the items so far can reach, one pass over
   the text per item, rather than backtracking. Rules, queries
   and constraints all become *rules*: a query is a rule whose head is its
   list of named variables, and a constraint is a query whose rows are
   violations. A fact, which must be ground, is kept as one compact record
   instead (the key of its row and where it stands), since a program may
   state far more facts than it has rules. A block is spelling the parser
   undoes: once its head is stored, the head's first argument is put in
   place before each inner fact's own arguments, so every fact inside is
   stored as if written out, at its own location. Everything gets an
   integer id and lives in flat arrays (`rule_lit_pred[r, i]`,
   `term_val[r, i, k]`, …), since POSIX awk has no nested arrays. Each variable
   becomes a small numbered slot, so evaluation never looks up a name.
   A literal with a base prefix is converted digit by digit by the engine
   and never by the awk, whose string-to-number conversion reads `"0x1f"`
   as 31 under some awks and as 0 under others; decimal digits, which every
   awk converts alike, keep its conversion.
2. **Load facts** into the tuple store (below), once each declaration is
   attached to the predicate of its name and arity. Before that, a fact
   whose arguments are named, kept with its names in the order written,
   has its row rebuilt in its declaration's column order: the declaration
   may come later in the program, so the parser cannot do it. A fact that
   does not fit its declaration is reported and not stored, and loading
   goes on; the run stops after the checks due before stratum 0.
3. **Check safety.** For each rule, collect every variable that some positive
   literal binds. A comparison or negation over those alone that cannot fail
   is a filter the planner may place among the positive literals. Every
   other one waits, and a closure then appends to a fixed *tail* the first
   waiting literal that is ready, one that cannot fail before one that can,
   in source order, until none is: an `=` is ready when it can assign, and
   anything else when its variables (a negation's `_` aside) are bound. What
   an assignment assigns counts as bound from then on. A literal left over,
   or a head variable never bound, is unsafe. An aggregate waits like a
   literal that can fail, and is ready once its shared variables are bound;
   it then assigns its variable, or tests it when it is bound already. Each
   group is checked first, on its own: its atoms and its shared variables
   bind everything its other literals read, and those that can fail form
   the group's tail. This ignores the
   order the body is written in, because evaluation reorders it anyway. The
   same stage warns about a predicate that is read but never defined, one
   that is derived but never read, and under `-T` one that only facts state
   and nothing reads, and runs the static checks of declared columns.
4. **Stratify.** Build the predicate dependency graph (an edge from each rule
   head to each body predicate, marked positive or negative; every atom
   inside an aggregate's braces gives a negative edge) and take its
   transitive closure, by a depth-first walk from each predicate. A negative
   edge whose target leads back to its source is recursion through negation
   or an aggregate, and the program is rejected. Otherwise a simple relaxation over the list of
   edges gives each predicate the lowest stratum such that it sits at or above
   what it uses and strictly above what it negates. The closure costs one
   walk of the reachable graph per predicate, and the check and each
   relaxation pass one test per edge, rather than a test for every pair of
   predicates; none needs an SCC algorithm.
5. **Evaluate** one stratum at a time, lowest first. Lower strata are
   complete and never change while a higher one runs, which is what makes
   `not` and aggregates well defined. The first binding whose expression fails stops the
   run. The declaration checks are interleaved with the strata: those due before
   stratum 0 run first, and after each stratum's fixpoint those of the
   declarations whose relation and domains it completed. Violations at a
   check point are all reported and stop evaluation there.
6. **Check constraints** against the finished relations, in source order.
   Each runs like a query, keeping and sorting its rows; if any constraint
   has a row, they are all reported and the run fails here.
7. **Run queries** against the finished relations, in source order and then
   `-q` order. A query joins exactly like a rule, but the last step makes a
   row instead of storing a tuple. Under `-s` a query keeps its rows and
   sorts them, with a merge sort over the same comparison that `<` uses,
   since POSIX awk has no sort function. The rows go to a buffer, which is
   written to standard output only once the last query has run without
   failure. Under `-E` the queries' rows are dropped, and the declared
   relations go to the same buffer once the queries are done. Under `-d`
   nothing is evaluated, and the declarations go to the buffer once the
   checks `-c` runs have passed. One function
   writes standard output, and `make lint` checks that nothing else does.

**Values and tuples.** Every constant is stored with a type tag: `s:foo` for
a symbol, `q:foo` for a string, `n:42` for a number. That's why `foo`,
`"foo"` and `42` never compare equal. A row of a relation (a tuple) is stored
once, under a key made of the predicate id and its encoded arguments joined
with awk's `SUBSEP` byte. A repeated fact or re-derived row is therefore one
hash lookup, and relations are sets for free. Two details keep that key
honest. No string can hold a `SUBSEP` byte, which is a control byte the
lexer refuses, and a backslash or `SUBSEP` inside a string is escaped all the
same, as defense in depth, so no string can forge another row's key. And
numbers are written with `%d`, exact on every integer in range, rather than
leaving the spelling to the host awk.

**Declarations steer nothing but named facts.** Once the program is read,
each fact whose arguments are named has its row put in its declaration's
column order, before anything else reads the fact. Loading checks each fact
of a declared relation against its column types, the one function that
stores a tuple checks a derived row the same way, the static checks read
declared columns, and the domain and multiplicity checks run at check
points between the strata; nothing that plans or evaluates reads a
declaration, and `make lint` checks that only the store and functions named
`decl_*` or `static_*` do, and that a `decl_*` function is called elsewhere
only to parse a declaration, order the named facts, attach the
declarations, run a check point, report `-v` statistics, check each fact
against its declaration and under `-T` require one, under `-E` write the
declared relations out, under `-d` write the declarations out, and, for the
two warnings about predicates, ask whether a relation is declared and find
the relations their checks read as domains. Each of these but the ordering
can only refuse or report, and the ordering states the row the names give
or stops the run, so deleting a declaration never changes the rows a run
computes: the run computes the same rows or, where a fact names its
arguments, stops. Renaming or reordering a declaration's columns changes
which row a named fact states, which is what naming them means. Deleting
one can remove the declaration's own errors and add others: under `-T`
deleting a stated relation's declaration is an error of its own; deleting
the declaration of a relation with no facts and no rules brings back its
undefined-predicate warning; and deleting the one declaration whose checks
read a relation as a domain leaves that relation unread, so it may draw an
unused-predicate warning. Under `-W` those warnings are errors. A row's
base type is checked once, when it is first stored, so the check costs the
same under either evaluator and is not charged against `-L` or `-S` beyond
the row itself. A check at a check point reads complete relations only, so
it sees the same rows under either evaluator, and what it charges does not
depend on the evaluator either. A domain check looks values up in the
domain's index on its first column, which is built and charged like a
negation's, once, and then shared with any negation or join that needs it.

**Joins.** A rule body is evaluated by a recursive nested loop over one
shared set of variable bindings. Each level scans the relation for its
literal, binds what it can, recurses into the next literal, then undoes its
own bindings. Nothing is materialised between literals, and the recursion is
only as deep as the body is long. A negation is a single key lookup, because
safety guarantees all its arguments but `_` are bound. With a `_`, the key is
the values at the other positions, looked up in the relation's index on
those positions, the one a join with those positions bound reads (below).
It is built, unless a join built it already, and charged one cell per
distinct key, before the first rule, query or constraint holding such a
negation runs; a negated relation is complete by then, so the charge is the
same whoever built the index. Charging before the join, rather than when it
first reaches the negation, makes the cells the same under both engines.
These indexes are built under `-I` too, which only makes joins scan.
A comparison is a test on the current bindings. A positive literal with
nothing bound scans its whole relation. One with every argument bound, by
variables or constants, is a single key lookup in the tuple store. One with
some arguments bound reads its rows from an index on exactly those
positions: for each combination of values there, the list of rows holding
it, in the order the relation stores them. An index is built by one scan the
first time a literal needs it, and the tuple store adds every new row to each
index of its relation, so it stays current while recursion grows the
relation. A lookup reads the length of its list once before its loop, as a
scan reads the size of the relation, and so meets the same rows in the same
order as a scan: bindings, derivations and output are identical with the
indexes off (`-I`); only the number of rows examined, which `-v` reports as
tuple scans, goes down. The delta literal of a semi-naive round still scans
its delta. Before each run of a rule, the body is reordered: filters go first
as soon as their variables are bound, then the positive literal with the
most bound arguments, then the smallest relation, then the earliest in the
source. The tie-breaks make the order deterministic, and indexes do not
change it. The tail that the safety check fixed, every comparison with an
operator in it and every literal that reads an assigned variable, is left
out of that reordering and runs after every positive literal, in the tail's
order. An assignment there binds its variable, recurses into the rest of
the tail, and unbinds it. That gives up pruning: in `p(X, Y) :- n(X), m(Y),
X + 1 > 5.` the test cannot cut `n` down before `m` is scanned. In exchange,
the bindings that reach the tail are the complete ones that pass every
test placed before it, whatever order those took, and the tail's order
depends on the program's text alone, so each such binding fails or not
whichever evaluator meets it. Both evaluators visit every such binding of
the finished relations, since a failed binding derives nothing. That is why
a program fails under one evaluator exactly when it fails under the other,
assignments or not.

An aggregate in the tail folds its group: it runs the group through the
same join as a body, with the shared variables bound, and adds each
solution to the fold where a body would derive a head. The group is planned
as a body is, its tests that can fail after everything else, once, when it
first runs, and its plan sits in the join's plan past the body's positions,
so the fold's bindings and the body's never meet. The relations it reads are
complete, so the result depends on them and the shared values alone: it is kept, under the aggregate and those
values, for the rest of the run, and `-v` counts the folds and the lookups
that found a kept result. `count`, `sum` and `bor` do not depend on the
order of the rows: `sum` adds each value in three limbs of 26 bits, carrying
after each row, so no partial sum rounds and only the total is checked
against the exact range, and `bor` because OR is commutative and
associative and the OR of two values below 2⁵³ is below 2⁵³, so its result
needs no final check. `min`, `max` and `join` take the order comparisons use, and
`join` sorts its values with the merge sort of `-s` before it joins them.
So an aggregate gives the same result, and fails or not, under both
evaluators, with or without `-I`, and under every awk. The run stops at the first
failure it meets, and which one that is depends on the order an evaluator
reaches the bindings in, so two evaluators may report different ones; for
the same reason, when several values in one `sum` or `bor` are bad, which one it
names depends on the order the evaluator stored the rows in.

**Semi-naive evaluation.** Within a stratum, every rule first runs once over
the full relations. After that, any missing derivation must use a row that
is new since then. So the loop keeps a *delta* (the rows the last round
added) and re-runs only the rules that read a predicate this stratum
derives. Each such rule runs once per such body position, with that position
reading the delta and the rest reading full relations. Those rule runs, and
the predicates that keep a delta, are listed once per stratum, so the
bookkeeping of a round grows with its delta, not with the number of rules
and predicates in the program. The first delta is the whole relation rather
than just the new rows. That costs a little repeated work, but it can't miss
derivations from a predicate that has both facts and rules. A stratum that
reads nothing it derives never enters the loop.

## Deliberately absent

- An interactive mode. `-q`, `-v` and repeated runs cover the same ground,
  and keeping the engine batch-only means an error always ends the run.
- Floating point.
- A bitwise NOT, and bit operations on negative integers. Both need a word
  width, which an integer here does not have; `bxor` with a mask of the
  width wanted complements within it.
- JSON output.
- Types for undeclared relations, or types that flow through expressions
  and assignments. Inferring them needs a fixpoint over the rules whose
  soundness is hard to get right; declaring a helper relation takes one
  line.

## Development

```sh
make test     # every case under -D semi, -D naive and -D semi -I, under every
              # awk found, then 25 random programs through both engines,
              # and through -D semi with and without -I
make sweep    # the same, but fail unless BWK awk, mawk and gawk are all installed
make fuzz     # 500 random programs, checked the same way (FUZZ="count seed")
make lint     # sh -n, awk parse check, a grep for non-POSIX constructs, and
              # checks that stderr and stdout each have one writer and that
              # only the store and the checks read declarations
```

Each case in `tests/cases/` is a program with its expected output, which the
semi-naive engine must also produce with `-I`. Every case also runs through
both evaluators, and through the semi-naive one with `-I`, with the whole
model dumped, and the three dumps must match; a run stopped by an error has
no dump, and the three need only agree on its exit status. The dump is a
test hook and is charged against neither `-L` nor `-S`. The dump sorts its
lines with the same merge sort as `-s`, each line compared whole and
bytewise, so its order rests on neither the engine nor the locale. Some cases
are symlinks into `examples/`, so that the commands each example lists are
tested too. A case whose result rests on the awk itself, such as whether it
compares bytes under a given locale, or on which failure an evaluator meets
first, may list a second outcome that is also correct or name the awks it
runs under, and a case that needs a locale which is not installed is skipped
and counted as such.
`tests/gen.awk` writes random safe, stratified programs — recursion, mutual
recursion, negation, comparisons, arithmetic, aggregates, all three value
types, and some
that fail at run time on purpose — and `tests/fuzz.sh` runs each through both
evaluators under every awk: the dumps and exit statuses must match between
the engines and between the awks, and the unsorted output and exit status
must not change under `-I`. A run that fails must print nothing on standard
output and report an error, but which failure it reports is not compared. A
failure names its seed, and the generator carries its own random number
generator, so `awk -v seed=N -f tests/gen.awk` rebuilds the same program
under any awk.

## License

2-clause BSD; see `LICENSE`.
