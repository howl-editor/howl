# Howlscript reference

This is a concise and authoritative description of Howlscript: what the compiler
accepts, and what it means. To learn the language, start with the
[manual](https://howlscript.io/manual/).

Howlscript compiles to Lua for LuaJIT 2.1 and Lua 5.2 to 5.5, so its values,
operators and standard library are those of the Lua it runs on. [Lua
versions](#lua-versions) says how it adapts to each.

In the examples, a comment like `-- 12` gives the value of the expression on its line,
and `-- error: ...` gives the compile error the line causes. Where the Lua is the clearest way to
say what something means, the example shows it. `howlscript compile -e 'code'` prints
the Lua for any snippet.

- [Lexical structure](#lexical-structure)
- [Layout](#layout)
- [Values](#values)
- [Assignment and scope](#assignment-and-scope)
- [Functions](#functions)
- [Calls](#calls)
- [Control flow](#control-flow)
- [Comprehensions](#comprehensions)
- [Classes](#classes)
- [Lua versions](#lua-versions)

## Lexical structure

### Comments

A comment starts with `--` and runs to the end of the line. A first line starting with
`#!`, as in `#!/usr/bin/env howlscript`, is skipped too, so a script can be run
directly. There are no block comments, so `--[[` is an error: in Lua it would start
one, ending at `]]`, and Howlscript would instead comment out the rest of the line,
or leave the lines after it as code. A comment starting with `[[` is written `-- [[`.

`--` right after a name is the decrement operator, so a comment after code needs a
space before it: write `x -- note`, not `x--note`. After `]` it's an error, as `++`
and `--` only follow a name.

```howl
x = 1 -- a comment, after a space
x--             -- decrements x
t.count--       -- decrements t.count
t[i]--          -- error: '--' only follows a name; write -= 1 here
x--note         -- error: unexpected 'note'
y = a --[[ b ]] + c  -- error: Howlscript has no block comments, so '--[[' comments out the rest of its line only; ...
```

### Names and keywords

A name is made of ASCII letters, digits and `_`, and doesn't start with a digit.
Names starting with `__hs` are reserved for the compiler.

These are the keywords:

```
and  break  class  continue  do  else  elseif  false  for  if  in  local  nil
not  or  return  switch  then  true  unless  when  while  with
```

- `extends` only means something after a class name, and `get`, `set` and `meta` at
  the start of a class item (see [Properties](#properties) and
  [Metamethods](#metamethods)). Elsewhere they're ordinary names, and so are
  `import`, `from`, `using` and `export`.
- `is_a` is an infix operator between two expressions (see
  [Classes](#classes)); as a name it's ordinary, so `is_a(x)` still calls a
  function of that name.
- `super` always refers to the parent class (see [Classes](#classes)), so it can't be
  assigned to.
- `self` is an ordinary name, which `=>` declares as a method's first parameter.
- `goto` starts a [`goto`](#goto-and-labels) statement at the start of one. Like the
  Lua keywords that Howlscript doesn't use, `end`, `function`, `repeat` and `until`,
  it can't be a variable name.
- Any keyword works as a table key, a field name and a method name: `{end: 1, if: 2}`,
  `t.end`, `assert.true(x)`, `obj:end()`.

```howl
range = {start: 1, end: 10}
print(range.end)  -- 10
end = 10          -- error: 'end' is a Lua keyword and can't be used as a variable name
```

### Numbers

Numbers are written as in Lua and LuaJIT: `42`, `3.14`, `.5`, `1e3`, `314.16e-2`,
`0xff`, `0xA23p-4`, and LuaJIT's `10LL`, `10ULL` and imaginary `2i`, which are an
error on other Luas. A letter or `_` right after a number is an error, as in `12abc`.

### Strings

- **Quoted strings:** `'single'` and `"double"` quoted strings take Lua's escapes,
  and `\u{XXX}` on every Lua. They can span lines, and keep the line breaks. So a
  missing closing quote shows up as an unterminated string further on, and the
  error names the last string that ran over a line break.
- **Interpolation:** double quoted strings interpolate `#{expr}`, so `"#{a} + #{b}"` is
  `tostring(a) .. " + " .. tostring(b)`, with Lua's `tostring`, even where a local
  has its name. The expression can hold strings and braces of its own, and an empty
  `#{}` is an error. `\#` is a `#` that doesn't start one,
  so `"\#{a}"` is the text `#{a}`. Single quoted strings don't interpolate, and take
  only Lua's escapes.
- **Long strings:** `[[long]]` strings work as in Lua. Their text is used as it is,
  without escapes or interpolation, and a line break right after `[[` is dropped.
  They have no levels (`[==[long]==]`), so text that contains `]]` goes in a quoted
  string.

```howl
name = 'World'
greeting = "Hello, #{name}!"
summary = "#{#items} items, #{sum(items)} in total"   -- any expression
pattern = '#{x}'           -- single quotes: the text #{x}, as it is
row = 'a\tb\n'
two_lines = 'one
two'                       -- 'one\ntwo'
ffi.cdef([[
  int strlen(const char *s);
]])                        -- the line break right after [[ isn't part of the text
```

### Operators

Lua's operators, with Lua's precedence, from lowest to highest:

| Operators | Notes |
|---|---|
| `or` | |
| `and` | |
| `<` `>` `<=` `>=` `==` `!=` `~=` | `!=` is an alias for `~=` |
| `is_a` | Howlscript's own: a class on the right, or a Lua type name as a string, binding tighter than the comparisons, so `a is_a C == b is_a C` compares two tests (see [Classes](#classes)) |
| `\|` | bitwise or |
| `~` | bitwise exclusive or |
| `&` | bitwise and |
| `<<` `>>` | shifts |
| `..` | right associative |
| `+` `-` | |
| `*` `/` `//` `%` | `//` is floor division |
| `not` `#` `-` `~` | unary; `~` is bitwise not |
| `^` | right associative |

As in Lua, the unary operators bind tighter than comparisons, `^` binds tighter
than unary minus, and the bitwise operators bind tighter than comparisons, unlike
in C. Two forms that Lua takes are errors, as they're nearly always mistakes: a
`not` on the left of a comparison, which negates only the value next to it, and
comparisons chained like `0 < x < 10`, which compare the first one's boolean.
Parentheses write either on purpose.

```howl
y = -2^2              -- -(2^2), which is -4
z = 6 & 3 == 2        -- (6 & 3) == 2, which is true
if not name == 'main' -- error: 'not' binds tighter than '==', so this is (not a) == b; write a != b, or not (a == b)
  run()
if 0 < x < 10         -- error: comparisons don't chain, so this compares the boolean before '<'; write a < b and b < c
  ok()
f = (not a) == b      -- the explicit form
```

Assignment and its update operators are statements (see
[Assignment and scope](#assignment-and-scope)).

### Bitwise operators and floor division

Not every Lua has the bitwise operators and `//`, so they compile to the fastest
form the target Lua has, which costs nothing over writing that Lua by hand:

- **Lua 5.3 and later:** they stay as they are.
- **LuaJIT:** LuaJIT 2.1 built since July 2026 has the bitwise operators, and they
  stay as they are. Older builds get calls to the functions of LuaJIT's `bit`
  library, which the JIT compiles to the same machine code. The targets `luajit-2026`
  and `luajit` tell them apart (see [Lua versions](#lua-versions)).
- **Lua 5.2:** calls to the functions of its `bit32` library.
- **`//`:** LuaJIT and Lua 5.2 have no `//`, not even LuaJIT built since July 2026,
  so there it becomes `math.floor(a / b)`.

The functions are made locals on the first line, only those used, and a chain of the
same `&`, `|` or `~` is a single call:

```howl
x = a & b | c | d
y = n // 2
```

```lua
-- Lua 5.3 and later
local x = a & b | c | d
local y = n // 2

-- LuaJIT built before July 2026
local __hs_floor = math.floor local __hs_band, __hs_bor = require('bit').band, require('bit').bor local x = __hs_bor(__hs_band(a, b), c, d)
local y = __hs_floor(n / 2)
```

The results are the Lua's own, and they differ beyond small non-negative values.
LuaJIT works on signed 32-bit integers (64-bit for its `1LL` numbers), Lua 5.2 on
unsigned 32-bit ones, and Lua 5.3 and later on 64-bit integers, where a float
without an integer value is an error:

| | LuaJIT | Lua 5.2 | Lua 5.3 and later |
|---|---|---|---|
| `12 & 5`, `12 \| 5`, `3 << 4` | 4, 13, 48 | 4, 13, 48 | 4, 13, 48 |
| `~5` | -6 | 4294967290 | -6 |
| `0x80000000 \| 0` | -2147483648 | 2147483648 | 2147483648 |
| `1 << 32` | 1 | 0 | 4294967296 |
| `-1 >> 28` | 15 | 15 | 68719476735 |
| `1.5 & 1` | 0 | 0 | error: number has no integer representation |
| `7.5 // 2` | 3 | 3 | 3.0 |

LuaJIT's `1LL` and `1ULL` numbers work with the bitwise operators, but not with `//`,
as `math.floor` raises an error for them. Their `/` divides as integers already,
rounding toward zero: `-7LL / 2LL` is `-3LL`.

Portable Lua has no bitwise operators, as no form loads on every Lua, while `//`
becomes `math.floor(a / b)` there:

```howl
x = a & 1         -- error, in portable Lua: '&': portable Lua has no bitwise operators; compile for a target
```

`;` and `\` aren't used, and `!` only in `!=`. Each is an error with a hint:
statements end at the end of the line, methods are called with `:`, and functions
with `()`.

## Layout

A block is a run of lines indented deeper than the line that opens it, all at the
same indentation. Any amount of indentation works, of spaces, tabs or both. A line
indented deeper than the block it's in is an error, unless it continues the line
before it.

As editors show tabs at different widths, a line's indentation must be the same as
that of the lines it's compared with, or start with it, character for character.
Otherwise which line is deeper would depend on the tab width, so it's an error:

```howl
if ready
	start()     -- indented with a tab
    finish()    -- error: this line's indentation mixes tabs and spaces unlike line 2's, so which is deeper depends on the tab width; indent both alike
```

A statement ends at the end of its line, so there's one statement per line. It
continues on the next line when the line ends with a binary operator, `,`, `=` or an
update operator such as `+=`. The continuation line must be indented deeper than the
line the statement starts on:

```howl
total = price +
  shipping            -- continues the line before, which ends with +
total = price
  + shipping          -- error: unexpected indentation
```

In the second, `total = price` is a whole statement, so the deeper line after it
continues nothing.

The headers of `if`, `unless`, `elseif`, `while`, `for`, `with`, `switch`, `when` and
`class` end at the end of their line too.

Inside `{ }` and the parentheses of a call, a line break separates entries, like a
comma, and the indentation of the lines doesn't matter. Inside grouping parentheses,
`[ ]` indexes and list comprehensions, a line break is just whitespace, except before
`.` and `:`. A chain can't continue on the next line anywhere, as a line starting
with either is a statement of a [`with`](#with) block.

```howl
size = {
  width: 80           -- the line break separates the entries
  height: 24
}
total = (price
  + shipping)         -- in grouping parentheses, the line break is whitespace
names = (list
  :map(f))            -- error: expected ')' to close the '(' on line ..., near ':'
```

A line starting with `-` or `~` would read both ways in `{ }` and call parentheses:
as a new entry, or as continuing the line before, as in grouping parentheses. So a
new entry starting with either needs a `,` at the end of the line before, and an
expression continues with the operator at the end of the line:

```howl
f(total
  - discount)         -- error: a line break separates entries here, so this '-' would start a new one; ...
f(total,
  -discount)          -- f(total, -discount)
f(total -
  discount)           -- f(total - discount)
```

A block can open inside brackets. Its lines must be indented deeper than the line
where the enclosing statement or bracket entry starts. The block ends at the first
line indented less, or at a closing bracket:

```howl
events.connect('saved', (args) ->
  log.info(args.path)
)

foo(a, (x) ->
  print(x)
, b)
```

A body can also follow on the same line, as in `-> x + 1`, `if c then a else b`,
`for x in *t do f(x)`, `while c do f()`, `do f()`, `when 1 then a` and `else b`. Such
a body is a statement, which runs to the end of the line and can be a list. So
`f = -> 1, 2` returns two values. Inside call arguments, with or without
parentheses, and in a table, a `,` ends it instead, as it separates the entries
there:

```howl
f(-> a, b)                        -- passes a function returning a, and b
pcall((...) -> obj:m(...), res)   -- passes a function and res
t = {f: -> 1, g: 2}               -- two keys
```

To return several values from a function there, put it in parentheses, or give it a
block:

```howl
f((-> a, b))          -- passes one function, returning a and b
t = {
  f: ->
    1, 2              -- t.f() returns 1 and 2
}
```

In an assignment, a function's list taking the values after it leaves too few for
the targets, which is an error:

```howl
a, b = -> 1, 2        -- error: this one-line function's body runs to the end of the line, taking the values from here on, which leaves 1 value for 2 targets; ...
a, b = (-> 1), 2      -- a function and 2
```

`else` and `elseif` either follow on the same line, or line up with the line where
the `if` starts.

## Values

The values are Lua's: `nil`, `true`, `false`, numbers, strings, tables, functions,
and `...` for the extra arguments of a function that takes them.

A table literal needs braces. Its entries are separated by commas, line breaks or
both, and positional values and keyed entries can come in any order:

```howl
t = {1, 2, name: 'x', [key]: v, 'a b': true, :name}
config = {
  width: 80,
  tags: {'a', 'b'}
}
```

- `name: value` sets a key that's a name, and any keyword works as one.
- `'text': value` and `"text": value` set a string key, and `[expr]: value` any key,
  as in `[1]: 'a'` for a number.
- `:name` is short for `name: name`.
- A key needs a space after its colon. `{a:b}` is a method call without arguments,
  which is an error, so write `{a: b}`.
- A nested table needs its braces too: `{a: {b: 1}}`, not `{a: b: 1}`.
- A key given twice is an error, as the later value would replace the earlier one.
  That covers keys written as a name or a quoted string, so `a: 1` and `'a': 2` are
  the same key. Other keys, like `[k]` or a string with an interpolation, only have
  their value when the code runs, so they aren't checked.

The only place a table can leave out its braces is in the trailing named arguments of
a call (see [Calls](#calls)). A `[` that starts a value always starts a list
comprehension (see [Comprehensions](#comprehensions)), so `[1]` is an error.

```howl
t = {a:b}       -- error: method reference without a call; ... or add a space after ':' for a key
t = [1]         -- error: expected 'for' in a list comprehension; table literals use {}
t = {a: 1, 'a': 2}  -- error: 'a' is already given on line ... of this table
```

## Assignment and scope

The first assignment to a name declares a local. Later assignments, including those
inside nested functions, update it:

```howl
count = 0               -- local count = 0
bump = -> count += 1    -- updates the count above
bump()
bump()
print(count)            -- 2
```

An assignment can have several targets and values, and update operators change a
target in place:

```howl
a, b = 1, 2
a += 10              -- also -=, *=, /=, //=, %=, ^=, ..=, &=, |=, <<=, >>=, or=, and=
a++                  -- ++ and -- add or subtract 1
t.count--
a, b = b, a
for x in *list
  total += x         -- error: 'total' would be a new local of each iteration, gone after it; ...
```

- **Targets:** names, fields, indexes, `@x`, `@@x`, `.x` in a `with` block, and
  destructuring patterns. The result of a call can't be assigned to.
- **Values:** with fewer values than targets, the rest get `nil`, or a call's extra
  results, as in Lua. More values than targets is an error, as Lua would drop the
  extra ones: `x = 1, 2`, and `local x = 1, 2` too.
- **Update operators:** `+=` and the others, `++` and `--` work on a single target,
  and not on a pattern. They evaluate the target's object and key once. Like any
  first assignment, one on a new name declares a local: `count += 1` is
  `local count = count + 1`, reading the global `count`. In a loop's body, also
  inside an `if` there, that would be a new local of each iteration, so it's an
  error: the name needs a value before the loop. To update a global, go
  through `_G`, as in `_G.count += 1` (see [Globals](#globals)). There's none for
  `~`, as `~=` compares. `++` and `--` only follow a name, as in `x++` and
  `t.count--`, so an index takes `t[i] += 1`.
- **A statement:** assignment is not an expression. `a = b = 1` is an error, and so is
  `if x = f()`.

### Visibility

A name is new when no local of that name is visible, since assigning to a visible
local updates it. A new name becomes visible after the statement that declares it, so
the right-hand side of `x = x + 1` for a new `x` reads the global `x`. That's how a
global is made local, as in `tonumber = tonumber`. There are two exceptions, where
the new names are visible in their own value:

- **Functions:** when one of the values is a function, so that it can call itself.
- **Blocks:** when the value is a `with` block or a comprehension.

```howl
fact = (n) ->
  return 1 if n <= 1
  n * fact(n - 1)
popup = with Popup()
  .on_close = -> popup:destroy()
```

Until the value is assigned, the new name is `nil`, so only a function in the value
may read it, as it runs later. Reading it anywhere else in the value is an error,
including in a `with` block's target and a comprehension's list:

```howl
tostring, g = tostring, -> 1  -- error: 'tostring' is read in its own value, where it's the new local and still nil; ...
names = [n for n in *names]   -- error: 'names' is read in its own value, ...
```

A table or a parenthesized function isn't an exception: in `t = {get: -> t}`, the `t`
inside is the global one. Parameters and loop variables in the value may
still use the name, as in `names = [names for names in *lists]`. To refer to the
table itself, declare the name first:

```howl
local t
t = {get: -> t}         -- the t inside is this table
```

`local f = value` declares the name after its value, as Lua's `local f = function`
does, so `f` there is the outer one even when the value is a function. That's how a
global is wrapped under its own name. A recursive function leaves out `local`
instead, which takes the place of Lua's `local function f`:

```howl
local tostring = (v) -> v == nil and '-' or tostring(v)  -- the inner tostring is the global
local count = (n) -> n > 0 and count(n - 1)              -- a bug: the inner count is the global
count = (n) -> n > 0 and count(n - 1)                    -- recursive
```

A name first assigned inside a block, like the body of an `if`, a loop or a function,
is local to that block. To use it after the block, declare it before with `local`.

```howl
if ready
  state = 'go'          -- a local of the if's body
print(state)            -- the global state, so probably nil

local status
if ready
  status = 'go'         -- updates the local declared before the if
print(status)           -- 'go'
```

### Declarations

`local a, b` declares names up front, for example for functions that call each other.
`local a, b = 1, 2` also assigns. It can shadow a visible local on purpose.

```howl
local is_even, is_odd           -- declared up front, so each can call the other
is_even = (n) -> n == 0 or is_odd(n - 1)
is_odd = (n) -> n != 0 and is_even(n - 1)
```

### Constants and closing

As in Lua 5.4, a name being declared can take an attribute, written after it in the
assignment that declares it, or in `local`:

- **`<const>`** makes a constant: assigning it again is an error, anywhere it's
  visible. The compiler checks it, so it works on every Lua, and the Lua has a plain
  `local`. Otherwise the assignment follows the usual rules, so a function can call
  itself.
- **`<close>`** makes a constant whose value's `__close` metamethod is called when
  it goes out of scope, however the block is left: at its end, by `return` or
  `break`, or by an error, which `__close` receives. It needs Lua 5.4 or later, and is
  an error for other targets, as it can't be had there at no cost. Its name is
  visible after its statement, and a statement can have one.

The assignment must declare all its names: an attribute on a visible local is an
error, and so is an `if` or `unless` after it, which would leave the name unset.

```howl
max <const> = 10
max = 11                          -- error: 'max' is a constant, declared with <const> on line 1

save = (path) ->
  file <close> = File(path, 'w')  -- File's meta has a __close that closes it
  file:write(render())            -- if render() fails, the file is still closed
x = 1
x <const> = 2                     -- error: 'x' is already a local, so this doesn't declare it, ...
```

### Globals

A name that isn't a visible local reads the global of that name, but assigning to it
declares a local. So globals are only set through `_G`:

```howl
_G.VERSION = '1.0'      -- sets the global
print(VERSION)          -- '1.0', reading the global
VERSION = '2.0'         -- declares a local, leaving the global as it is
```

### Destructuring

A table literal used as a target is a pattern, which takes the value assigned to it
apart. Each entry of the pattern reads one value out of the table and assigns it to
the entry's target:

- **By position:** a plain entry reads the next index, so `{first, second} = t` sets
  `first` to `t[1]` and `second` to `t[2]`.
- **By key:** `key: target` reads `t.key`, and `:name` is short for `name: name`.
  String and expression keys work too, as in `'a b': x` and `[k]: y`.
- **Nesting:** a target can be a pattern itself, which takes apart the value read for
  it.
- **Targets:** new or existing names, fields and indexes. New names are declared as
  locals, as in any assignment.

```howl
{:concat, insert: append} = table   -- concat = table.concat, append = table.insert
{numbers: {first, second}} = config -- config.numbers[1] and config.numbers[2]
num, {:message} = result()          -- the first value, and the second value's message
{x: point.x, y: point.y} = coords   -- sets fields of point
{'a b': spaced, [key]: value} = t
```

The value is evaluated once, and each target reads its own path out of it, so
`{numbers: {first, second}, :name} = load_config()` compiles to the equivalent of:

```lua
local first, second, name
do
  local obj = load_config()
  first, second, name = obj.numbers[1], obj.numbers[2], obj.name
end
```

A value missing from the table gives `nil`. Taking apart `nil` itself is an error when
it runs, as indexing `nil` is in Lua.

Patterns work in two places:

- **Assignments**, as above, where they can be mixed with other targets.
- **`for` loops**, where it takes each value apart:

```howl
for {left, right} in *{{1, 2}, {3, 4}}
  print(left + right)               -- 3, then 7
for i, {:name} in ipairs(people)
  print(i, name)
```

Parameters can't be patterns: take a plain parameter and destructure it in the body
(see [Functions](#functions)).

### Scope

A function parameter, a `for` variable or a comprehension variable may not shadow a
local that's visible where it's declared:

```howl
item = list.selected
f = (item) -> item.text        -- error: parameter 'item' shadows the local declared on line 1
```

`_` is exempt, and so is the `self` of a method defined inside another method. An
explicit `local x` may still shadow, since it says so:

```howl
f = (buf) -> buf.text                 -- fine: a different name
for _, entry in ipairs(entries)
  for _, tag in ipairs(entry.tags)    -- _ can be reused
    print(tag)
g = ->
  local buffer = other_buffer         -- shadows on purpose
  buffer.text
```

## Functions

```howl
add = (a, b = 1) -> a + b                     -- add(2) is 3
greet = -> print('hi')
log = (fmt, ...) -> print(fmt:format(...))
noop = ->
```

- **Arrows:** `->` makes a function. `=>` makes a method, which takes `self` first,
  so a `self` among its parameters is an error. A `->` function can take `self` as an
  ordinary parameter:

  ```howl
  obj = {n: 1, add: (self, x) -> self.n + x}
  obj:add(2)                                  -- 3
  f = (self, x) => x                          -- error: '=>' already takes self; drop the self parameter, or use '->'
  ```
- **Body:** a statement on the same line, or an indented block. A function without
  either is empty.
- **Parameters:** names, optionally followed by `...`, which must be last.
- **No `@x` parameters:** to set a field from a parameter, assign it in the body, as
  in `new: (size) => @size = size`.
- **No destructured parameters:** a parameter can't be a pattern. Take a plain one and
  [destructure](#destructuring) it in the body:

  ```howl
  area = ({:width, :height}) -> width * height   -- error: Howlscript has no destructured parameters; ...
  area = (size) ->
    {:width, :height} = size
    width * height
  area({width: 3, height: 4})                     -- 12
  ```
- **Defaults:** any parameter except `...` can have a default, used when the argument
  is `nil`. Parameters are handled in the order they're written, so a default can use
  earlier parameters.
- **`...`** is only available in functions that take it, not in functions nested in
  them, and at the top of a file.

```howl
pad = (s, width = #s + 2, fill = ' ') -> s .. fill:rep(width - #s)
pad('ab')               -- 'ab  ', as width defaults to #s + 2
pad('ab', nil, '-')     -- 'ab--': a nil argument gets the default too

log_later = (fmt, ...) ->
  args = {...}          -- the function below can't use ..., so keep the values
  -> print(fmt:format(unpack(args)))
```

### Returning

Expressions have values and statements don't, as in Lua. When a function's last
statement is an expression, such as a value, a call, a `with` block or a
comprehension, or a list of them (`-> a, b`), the function returns its values. A
function ending in any other statement, such as an assignment, returns nothing.

```howl
pair = -> 1, 2                    -- returns 1 and 2
double = (x) -> x * 2             -- returns x * 2
store = (t, v) -> t.value = v     -- returns nothing: an assignment has no value
```

`if`, `unless`, `switch`, `do` and loops are statements, so they have no value (see
[Blocks as expressions](#blocks-as-expressions)). A function ending in one returns
only what its body returns with `return`, and nothing otherwise. A call ending one of
its branches is only called, and a value there does nothing, which is an error (see
[Statement checks](#statement-checks)):

```howl
sign = (n) ->
  if n < 0
    return -1
  elseif n > 0
    return 1
  else
    return 0

report = (ok) ->
  if ok
    log.info('done')    -- called, not returned: report returns nothing
  else
    log.error('failed')

broken = (n) ->
  if n < 0
    -1                  -- error: this expression does nothing; only calls can be statements
```

A statement modifier is different: `(v) -> f(v) if v` returns `f(v)` when `v` holds,
and nothing otherwise (see [Statement modifiers](#statement-modifiers)).

`return` alone returns nothing, and `return if c` returns nothing when `c` holds.

A file ending in an expression returns its value too, so a module can end with its
table: `{:open, :close}`. A class is a statement, but one ending a file or function
returns the class, so a module can also end with its class.

### `@` and `@@`

| Form | Means |
|---|---|
| `@` | `self` |
| `@x` | `self.x` |
| `@m(...)` | `self:m(...)` |
| `@@` | `self.__class` |
| `@@x` | `self.__class.x` |
| `@@m(...)` | `self.__class:m(...)` |

A call through `@` or `@@` is always a method call, passing `self` or the class. To
call a function stored in a field without it, such as a callback, write the field out:
`self.on_done(result)`. In a [`with`](#with) block, `.f(...)` is such a plain call,
and `:m(...)` the method call.

```howl
class Counter
  @made: 0                -- a class variable, Counter.made
  new: (step = 1) =>
    @step = step          -- self.step = step
    @@made += 1           -- self.__class.made
    @value = 0
  bump: => @value += @step
  twice: =>
    @bump()               -- self:bump()
    @bump()
    @value

print(Counter(2):twice()) -- 4
print(Counter.made)       -- 1
```

They need a `self`: using them outside a method is an error.

```howl
f = -> @x                 -- error: '@' refers to self, but there's none here; methods are defined with '=>'
g = (@x) => 1             -- error: Howlscript has no @ parameters; take a plain one and assign it in the body, ...
```

## Calls

```howl
print('a', 'b')
obj:method(1)          -- `:` touches both sides
r'\\s+':match(text)    -- a string touching a name is a one-argument call
word = P'x' + S'abc'
types = word {'int', 'char'}   -- so is a table after a name
'%d items':format(n)   -- literals can be receivers
obj:end()              -- method names can be keywords
make()('a').value:upper()
```

- **Parentheses** must touch the function: `f(x)`, not `f (x)`. A call without
  arguments is `f()`.
- **String calls:** a quoted string touching a name or field is a call with that one
  argument, as in `P'x'` or `t.f"x"`. A long string can't be used like that: write
  `f([[x]])`, or `f [[x]]` as a statement.
- **Table calls:** a table literal after a name, a field or a method name is a call
  with that one argument, as in Lua, with or without a space: `word {'if', 'else'}`,
  `t.f{a: 1}`, `obj:m {a: 1}`. The table must start on the same line. At the start
  of a statement, a table after a space starts the arguments of a
  [call without parentheses](#calls-without-parentheses) instead, so only there does
  `f {a}, b` pass both values to `f`:

  ```howl
  f {a}, b          -- f({a}, b)
  x = f {a}, b      -- error: 2 values for 1 target; ..., as a call with a table after it takes only the table; ...
  ```
- **Method calls:** `obj:m(args)`. A `:` is a method call when it touches both its
  receiver and the name, and a key separator when followed by a space.
- **No method references:** `obj:m` without a call is an error. Wrap it in a function
  instead: `(...) -> obj:m(...)`.
- **Chains:** `.x`, `[k]`, `(args)`, `:m(args)` and string calls must touch what they
  apply to, so a chain can't be split over lines. A line starting with `.` or `:` is
  a statement of a [`with`](#with) block.

### Named arguments

Trailing `key: value`, `'text': value`, `[expr]: value` and `:name` arguments make up
one table, passed as the last argument. Inside parentheses they can sit on separate
lines:

```howl
menu.add(
  label: 'Open',
  shortcut: 'ctrl+o'
  action: ->
    files:open()
)
settings.define(name: 'tab_width', default: 4, :scope)
```

The last call is `settings.define({name = 'tab_width', default = 4, scope = scope})`
in Lua. Positional arguments come first, so `f(a, b, key: 1)` is `f(a, b, {key = 1})`,
and a positional argument can't follow the named ones. A nested table needs its
braces: `events.register('saved', parameters: {path: 'The path saved'})`. As in a
table, a key can't be given twice.

The function receives them as one table:

```howl
area = (size) -> size.width * size.height
area(width: 3, height: 4)       -- 12
area(width: 3, 4)               -- error: positional arguments must come before the named ones
area(width: 3, width: 4)        -- error: 'width' is already given on line ... of these named arguments
```

### Calls without parentheses

A call that is a statement of its own can leave out its parentheses. Its arguments,
named ones included, run to the end of the line, or on to a deeper indented line
after a trailing `,`:

```howl
describe 'Buffer', ->
  it 'inserts text', ->
    buffer:insert 'x', 1
    assert.equal 'x', buffer.text
    assert.same {'x', 'y'},
      lines                     -- continues after the trailing ,
  VC.register 'git', find: find_git
```

Only one call per line can do this. Calls in its arguments need their parentheses,
and so do calls inside brackets and calls whose value is used. That way it's always
clear which arguments belong to which call. A block opened on the following lines
starts afresh, as in `describe` above. Calls with a table as their only argument
are the exception, as their argument is always clear (see [Calls](#calls)).

```howl
assert.equal 1, f(x)                -- not f x
it 'works', -> assert.is_true(ok)   -- not assert.is_true ok
foo(a, -> bar(b))                   -- not bar b
buf = Buffer(mode)                  -- not Buffer mode
return f(a)                         -- not f a
assert.same {1}, f {1}              -- assert.same({1}, f({1}))
lpeg = require 'lpeg'               -- error: only a call that is a statement of its own can leave out its parentheses; write require('lpeg') here
```

The first argument must be on the same line, after a space. It must also start with
something that can't continue the expression before it:

- a name, number or string;
- `not`, `nil`, `true` or `false`;
- `{`, `@`, `@@`, `#`, `...`, `->` or `=>`;
- `:name` (short for `name: name`) or `.field` (in a `with` block);
- the parameter list of a function, as in `f (x) -> x`.

So `f -1` is a subtraction, `f ~1` an exclusive or, and `f (x)` and `f [x]` are
errors.

```howl
n = f -1        -- f - 1
print (x)       -- error: no space is allowed between a function and the '(' of its call, as in f(x)
print x, -1     -- print(x, -1): the first argument starts with a name
```

## Control flow

```howl
if x > 0
  print('positive')
elseif x == 0
  print('zero')
else
  print('negative')

unless done then retry()

switch value
  when 1, 2 then print('small')
  when 3
    print('medium')
  else print('large')

with Window()
  .title = 'Notes'
  :show()

for i = 1, 10, 2 do print(i)
for k, v in pairs(t)
  continue if k == 'skip'
  print(k, v)
for item in *items[2,]
  print(item)
while busy() do wait()
```

### Conditionals

- **`if`** takes any number of `elseif` branches and an optional `else`. A branch's
  body follows `then` on the same line, or is an indented block, which a `then`
  ending the line may precede.
- **`unless c`** is `if not c`. It takes an `else` branch but no `elseif`.
- **Conditions** are expressions, not assignments: `if x = f()` is an error.
- **No value:** `if`, `unless` and `switch` are statements, and give no value. So
  `label = if n == 1 then 'item' else 'items'` is an error: assign or return in the
  branches instead, or use `and` and `or` when the value can't be false or nil:
  `label = n == 1 and 'item' or 'items'`. At the end of a function too, an `if`
  returns only what its branches return with `return` (see [Returning](#returning)).

```howl
label = if n == 1 then 'item' else 'items'  -- error: 'if' is a statement and gives no value; ...

local label           -- declared first, as a name first assigned in a branch is local to it
if n == 1
  label = 'item'
else
  label = 'items'

label = n == 1 and 'item' or 'items'   -- or this, as neither value is false or nil
```

### `switch`

`switch value` is followed by `when` clauses on the lines below, indented deeper and
lined up, and optionally by an `else` lined up with them.

- **Values:** a `when` takes one or more values, separated by commas. An `and` or
  `or` after a literal is an error there, as in `when 'a' or 'b'`, which is always
  `'a'` whatever is switched on.
- **Matching:** it compares with `==`, with the `when` value on the left. The value
  switched on is evaluated once.
- **Bodies:** the body follows `then` on the same line, or is an indented block, and
  `else` takes its body directly.
- **No value:** like `if`, a `switch` is a statement and gives no value.

```howl
local kind
switch next_token()           -- called once
  when 'if', 'unless'         -- 'if' == value or 'unless' == value
    kind = 'conditional'
  when 'for', 'while' then kind = 'loop'
  when 'do' or 'with'         -- error: 'or' after a literal always gives the same side, so this compares a single value; ...
    kind = 'block'
  else kind = 'other'
```

### `with`

`with target` evaluates `target` once, and runs the block below it with these
shortcuts:

- **`.x`** is the target's field `x`.
- **`:m(args)`** calls the method `m` on the target. As a statement it can leave out
  its parentheses.
- **Where:** they work in expressions and nested functions too, and in nested `with`
  blocks they refer to the innermost target.

A line starting with `.` or `:` is always such a statement. The target is an
expression, not an assignment, so to name it, assign it first: `file = File(p)`, then
`with file`. Used as a value, a `with` block gives its target.

```howl
button = with Button('OK')
  .width = 80                         -- button.width = 80
  :on 'click', -> .label = 'Clicked'  -- button:on(...), and .label is button.label

with window
  .title = 'Notes'                    -- window.title
  with .status_bar
    .text = 'Ready'                   -- window.status_bar.text
```

### Loops

- **Numeric:** `for i = start, stop[, step]`, as in Lua.
- **Generic:** `for a, b in exprs`, as in Lua.
- **Over a list:** `for x in *list` goes over the values of `list`, from 1 to `#list`,
  with a single loop variable. `list` and its length are taken once, before the loop,
  so values added to `list` in the body aren't visited. A slice limits it:
  `*list[start, stop, step]`, where each part is optional (`*t[2,]`, `*t[,,2]`) and
  they default to 1, `#list` and 1. Negative values count from the end, as in Python's
  slices: a start of `-n` starts at the n-th value from the end, `#list + 1 - n`, so
  `*t[-2,]` gives the last two values, and a stop of `-n` stops n values before the
  end, `#list - n`, so `*t[1, -1]` leaves out the last value. A negative step needs
  both a start and a stop, as the defaults would give nothing: `*t[-1, 1, -1]` goes
  backwards. Slices only work here.
- **Destructuring:** loop variables can be patterns: `for {a, b} in *pairs_list`.
- **Assigning:** the body can assign the loop variables, also in Lua 5.5, which makes
  them constants (see [Lua versions](#lua-versions)).
- **`while c`** loops while `c` holds. There's no `repeat … until`: a loop whose
  condition comes after its body is `while true`, with `break if done` where the
  condition goes.
- **Bodies:** the body follows `do` on the same line, or is an indented block.
- **`break`** leaves the loop, and **`continue`** goes on with the next iteration. It
  compiles to a `goto`. To leave several loops at once, [`goto`](#goto-and-labels) a
  label after them.
- **No value:** a loop is a statement and gives no value; a comprehension collects
  values.

With `t = {10, 20, 30, 40, 50}`:

| Loop | Goes over |
|---|---|
| `for x in *t` | 10, 20, 30, 40, 50 |
| `for x in *t[2,]` | 20, 30, 40, 50 |
| `for x in *t[,,2]` | 10, 30, 50 |
| `for x in *t[1, -1]` | 10, 20, 30, 40 |
| `for x in *t[2, -2]` | 20, 30 |
| `for x in *t[-2,]` | 40, 50 |
| `for x in *t[-3, -1]` | 30, 40 |
| `for x in *t[-1, 1, -1]` | 50, 40, 30, 20, 10 |

```howl
s = t[1, 2]                 -- error: slices can only be used in loops, as in 'for x in *t[2,]'
for x in *t[,,-1] do f(x)   -- error: a negative step needs a start and a stop, as in *t[-1, 1, -1]
```

### `goto` and labels

`goto name` jumps to the label `::name::`, as in Lua, which it compiles to. The
compiler checks Lua's rules, so the Lua always loads:

- **Visible labels:** a label is visible in its whole block and the blocks inside
  it, in the same function. A `goto` jumps to a visible label, so not into a block,
  nor out of a function, including a `with` block or comprehension compiled to one
  (see [Blocks as expressions](#blocks-as-expressions)).
- **Locals:** a `goto` can't jump forward into the scope of a local declared before
  the label, which a first assignment does, unless the label ends its block, where
  those locals' scopes have ended. Declare such a name with `local` before the
  `goto`.
- **Names:** a label can't be declared where a label of its name is visible, as in
  Lua 5.4.
- **Statements:** a label is a statement of its own, with no modifier, and can
  follow a `return`, `break`, `continue` or `goto`, as a `goto` can reach it.

```howl
for row in *grid
  for cell in *row
    goto found if cell == target  -- leaves both loops
::found::

for i = 1, 3
  goto next if i == 2
  x = i * 10
  print(x)
  ::next::                        -- fine: the label ends its block, past x's scope

for i = 1, 3
  goto skip if i == 2             -- error: this goto would jump into the scope of 'y', declared on line 14 before the label 'skip', ...
  y = i
  ::skip::
  print(i)
```

### Statement modifiers

A statement can end with a modifier: `if cond`, `unless cond`, or `for x in xs`, which
can filter with an `if` or `unless` of its own:

```howl
print(x) if x
retry() unless done
print(item) for item in *items if item.visible
```

Modifiers are separate from the `if` and `unless` statements, and apply to the whole
statement:

- **Values:** a modified expression at the end of a function is returned when the
  condition holds, so `(v) -> v if v` returns `v`, or nothing.
- **Statements:** `return x if c` returns only when `c` holds, and `x = 1 if c`
  assigns only then. It declares `x` outside the condition, where it can be used.
- **New names in a `for`:** a `for` modifier runs its statement as the body of the
  loop, so a name it declared would be a local of each iteration. That's an error:
  in `total += x for x in *items`, `total` needs a value before the loop.
- **Binding:** a modifier binds to the innermost inline body, so in
  `handler: (f) -> open(f) if f` the `if` is part of the function. So does a `for`
  modifier, also inside brackets: in `{add: (t) -> total += x for x in *t}` the loop
  is the function's body.
- **Unclear `for`:** where a comprehension is possible, in `[ ]` and a table's
  positional entries, a one-line function followed by `for` reads both ways, so it's
  an error. Put the function in parentheses for a comprehension of functions, or give
  it a block if it should loop.

```howl
label = 'item' if n == 1      -- local label; if n == 1 then label = 'item' end
print(label)                  -- 'item', or nil
first = (t) -> t[1] if t      -- returns t[1] when t holds, and nothing otherwise
fns = [(-> x) for x in *items]  -- a list of functions, one per item
fns = [-> x for x in *items]    -- error: a one-line function followed by 'for' is unclear here; ...
size += #x for x in *items      -- error: 'size' would be a new local of each iteration, gone after it; ...
```

### Blocks as expressions

Only `with` blocks and comprehensions are expressions, which have values. A `with`
block gives its target, and a comprehension the table it builds:

```howl
window = with Window()
  .title = 'Notes'
doubled = [x * 2 for x in *list if x >= 0]
```

`if`, `unless`, `switch`, `do` and loops are statements, and give no value: using one
as a value is an error. A `do` block runs its body in a scope of its own.

A `with` block or comprehension assigned or returned, or ending a function, is
compiled in place. A comprehension elsewhere in an expression is computed before its
statement, into a local, when it's on the statement's first line and always
evaluated, so not on the right of `and` or `or`. Everything the statement evaluates
before the comprehension is then computed before it too, in the same order. That
works in calls, `return`, and assignments to names and their update operators.

Anywhere else, and for `with` blocks, the block becomes an immediately called
function. That costs a function each time it runs, and in LuaJIT it keeps a loop
around it from being compiled. `return`, `break`, `continue` and `goto` can't be used
in such a block, since they would act on that function.

```howl
n = count([x for x in *list if x > 1])     -- computed before the assignment
ok = ready and count([x for x in *list])   -- on the right of and, so a function called in place
show = (t) ->
  display(with t
    return if .hidden   -- error: 'return' can't be used here, as the expression it's in is compiled to a function; ...
    .shown = true
  )
```

### Statement checks

- **Dead code:** code after `return`, `break`, `continue` or `goto` in the same block
  is an error, unless it starts with a label.
- **Useless expressions:** an expression that isn't a call is only allowed as a
  statement where its value is used: at the end of a function, a file, or a block
  whose value is used. The end of the body of an `if`, `unless`, `switch`, `do` or
  loop isn't such a place.

```howl
a == b                -- error: this expression does nothing; only calls can be statements
f = ->
  return 1
  print('never')      -- error: unreachable code after 'return'
```

## Comprehensions

```howl
list = {3, -1, 4}
squares = [x * x for x in *list if x > 0]         -- {9, 16}
odds = [i for i = 1, 9 unless i % 2 == 0]         -- {1, 3, 5, 7, 9}
lookup = {k, true for k in *{'a', 'b'}}           -- {a: true, b: true}
inverse = {v, k for k, v in pairs({x: 1, y: 2})}  -- {'x', 'y'}: 1 maps to 'x', 2 to 'y'
pairs_table = {unpack(p) for p in *{{'a', 1}, {'b', 2}}}  -- {a: 1, b: 2}
```

- **List:** `[expr for ...]` collects the values of `expr` into a list.
- **Table:** `{key, value for ...}` sets `key` to `value`. With a single expression,
  `{expr for ...}`, `expr` returns both the key and the value, so it must be a call
  or `...`. Any other expression gives a single value, which would set nothing, so
  it's an error.
- **Clauses:** a comprehension takes a single `for` clause, of any of the
  [loop](#loops) forms, including slices. An `if` or `unless` after it skips values.
  A second `for` or filter is an error: nest `for` loops to go over several lists, and
  combine conditions with `and`.
- **No nesting:** a comprehension can't be inside another, in its value, list, filter
  or range, as that's two loops in one expression too. Give the inner one a name with
  a function. A comprehension inside a function in another is fine, as the function
  is a body of its own.

```howl
seen = {x for x in *xs}                     -- error: a table comprehension's one expression gives the key and the value, but this one gives a single value, ...
seen = {x, true for x in *xs}               -- a set
cells = [{x, y} for x in *xs for y in *ys]  -- error: a comprehension takes a single 'for'; ...

cells = {}
for x in *xs
  for y in *ys
    cells[#cells + 1] = {x, y}

doubled = [ [c * 2 for c in *row] for row in *grid]  -- error: a comprehension can't be inside another, ...
double_row = (row) -> [c * 2 for c in *row]
doubled = [double_row(row) for row in *grid]
```

Comprehension variables follow the shadowing rule (see [Scope](#scope)). A
comprehension used as a statement is an error, since its table is thrown away.

## Classes

```howl
class Inventory
  new: (size) =>
    @size = size
    @items = {}
  add: (name) =>
    @items[#@items + 1] = name
  describe: => "#{#@items} of #{@size}"

class BackPack extends Inventory
  @count: 0                  -- a class variable
  helper = -> 'local to the class body'
  new: (size) =>
    super(size * 2)
    @@count += 1
  add: (name) =>
    error('full') if #@items >= @size
    super(name)
  describe: => 'a backpack, ' .. super:describe()
  :helper                    -- short for helper: helper
  get weight: => #@items     -- a read-only property
  meta {__tostring: => "BackPack(#{@size})"}
  @sizes = {'small', 'large'}  -- class body code runs with self = the class

pack = BackPack(1)           -- size 2, as BackPack's new doubles it
pack:add('map')
print(pack.weight)           -- 1, through the property
print(pack:describe())       -- 'a backpack, 1 of 2'
print(pack)                  -- 'BackPack(2)', through __tostring
print(BackPack.count)        -- 1
```

- **Declaring:** `class Name` or `class Name extends parent` declares the local
  `Name`, where `parent` is any expression. A class is a statement, not an expression,
  and its name is a plain name, not a field.
- **Members:** `name: value`, `'text': value` and `[expr]: value` add a member, and
  `:name` is short for `name: name`. A member is shared by all the instances, which
  read it from the class until they set a field of that name, so a table member is
  one table for all of them: give each instance its own in `new`. `@name: value`
  sets a class variable, such as a class method. A member or class variable given
  twice in a class is an error, as in a table, while a member and a class variable
  can share a name.
- **Properties:** `get name: value` and `set name: value` give the getter and the
  setter of a property (see [Properties](#properties)).
- **Metamethods:** `meta {...}` gives the metamethods of the instances (see
  [Metamethods](#metamethods)).
- **Constructor:** `new` is the constructor. A class without one calls its parent's.
- **`super`:**
  - `super(...)` calls the parent's version of the current method: in `new` the
    parent constructor, in a class method `@name:` the parent class's `name`, and in
    an accessor the parent's accessor (see [Properties](#properties));
  - `super:m(...)` calls any parent method on self;
  - `super.x` reads from the parent class, and `super` alone is the parent class.

  It works in the methods of a class that extends another, including functions
  inside them. A member keyed by an expression evaluates the key again for `super()`.
- **Class body:** the body can also hold statements, which run with `self` being the
  class. Names assigned in it are locals of the body that every method can see,
  unless a local of that name is visible from outside the class: as anywhere,
  assigning it then updates that local, so use `local` for one of the body's own.
  Each of the body's locals is `nil` until its assignment runs, so reading it in the
  body before then, outside a function, is an error. `self` can't be assigned or
  declared with `local` there, nor in the functions in the body that see it, as the
  body adds the members through it.

The forms of `super`:

```howl
class Shape
  @create: (kind) => "shape #{kind}"
  area: => 0
  name: 'shape'

class Square extends Shape
  @create: (kind) => super(kind) .. '!'  -- Square:create('x') is 'shape x!'
  new: (side) => @side = side
  area: => @side * @side + super()       -- Shape's area, on self
  describe: => "#{super.name}, #{super:area()}"   -- 'shape, 0'
```

**A class body runs top to bottom.** The class is created and assigned to its name
at the `class` line, and its members and statements then run in order. Members are
added with `rawset`, since the parent's base may already have a `__newindex`.

```howl
class Config
  defaults = {width: 80}
  width: defaults.width      -- 80, as defaults is already assigned
  height: sizes.height       -- error: 'sizes' is read before line 6 assigns it, so it's still nil here; ...
  get_height: => sizes.height  -- fine: the method runs later
  sizes = {height: 24}
  @default = Config()        -- Config is the class already
  self = nil                 -- error: 'self' is the class in a class body, and can't be assigned
```

**`is_a` tests class membership, or a Lua type.** `x is_a C` follows `x`'s class
and its parents, and is true when it reaches `C`: so it holds for an instance of `C`
or of one of its subclasses, and for `C` and its subclasses themselves, whose class
is their own. It's false for a value that isn't in that chain — an instance of an
unrelated class, or a number, string, table or nil. A string on the
right is a Lua type name instead, compared with `type(x)`, so `x is_a 'string'` is
`type(x) == 'string'`; it can be any expression that gives a string. The names are
those of `type`: `nil`, `boolean`, `number`, `string`, `table`, `function`, `thread`
and `userdata`, and LuaJIT's `cdata`, the type of the values its FFI library
creates, so `ffi.istype` tells those apart. A string is always a type name, never a
class, so a string literal on the right must be one of these names: `x is_a 'Wolf'`
is an error. Anything on the right that is neither a string nor a class, such as the
`nil` of a misspelt class name, is an error when it runs. It's an operator (not a
reserved word, so `is_a(x)` still calls a function of that name), and compiles to a
helper prepended on the first line, with no runtime library to load. Like any binary
operator, it binds looser than `not`, so `not x is_a C` would test `(not x) is_a C`.
That's an error: write `not (x is_a C)`.

```howl
class Animal
class Wolf extends Animal
a = Wolf() is_a Animal     -- true: Animal is a parent of Wolf
b = Wolf() is_a Wolf       -- true: an instance of the class itself
c = Animal() is_a Wolf     -- false: Animal is above Wolf, not below
d = Wolf is_a Animal       -- true: the class itself
e = 'thread' is_a Animal   -- false: a value that isn't an instance
f = 7 is_a 'number'        -- true: a Lua type, as type() gives it
g = Wolf() is_a 'table'    -- true: an instance is a table
h = 7 is_a 'string'        -- false
i = not (7 is_a 'string')  -- true
j = not 7 is_a 'string'    -- error: 'not' binds tighter than 'is_a', so this is (not x) is_a C; write not (x is_a C)
k = Wolf() is_a 'Wolf'     -- error: 'Wolf' isn't a Lua type name; type() gives nil, boolean, ...
l = Wolf() is_a Wolff      -- fails when it runs: is_a needs a class or a type name on the right, got nil
```

### Properties

```howl
class Chunk
  new: (buffer, start_pos, end_pos) =>
    @buffer = buffer
    @start_pos = start_pos
    @end_pos = end_pos

  get empty: => @end_pos < @start_pos

  get text: => @buffer:sub(@start_pos, @end_pos)
  set text: (text) =>
    @buffer:replace(@start_pos, @end_pos, text)

chunk = Chunk(buffer, 1, 5)
print(chunk.empty)    -- false, from the getter
print(chunk.text)     -- the text from 1 to 5, from the getter
chunk.text = 'howdy'  -- replaces it, through the setter
chunk.empty = true    -- fails when it runs: property 'empty' is read-only
```

- **Accessors:** `get name: value` gives the property `name` a getter, and
  `set name: value` a setter. The value is an expression, normally a method: the
  getter takes no parameters, and the setter takes the value. A property with only a
  getter is read-only, and one with only a setter is set-only.
- **Placement:** the getter and the setter are separate class items, given in either
  order and each at most once. They normally go together, the getter first.
- **Use:** reading a property calls its getter, and assigning to it calls its setter.
  So `@text = text` in `new` goes through the setter too. Setters, like
  constructors, return nothing.
- **Errors:** assigning to a property without a setter is an error,
  `property 'x' is read-only`. So is reading one without a getter,
  `property 'x' is write-only`. Both are reported where the property is used.
- **Inheritance:**
  - A subclass inherits its parent's properties.
  - An accessor in a subclass replaces the parent's of the same kind, and keeps the
    other: a subclass that gives only a getter still has its parent's setter.
  - In an accessor, `super()` calls the parent's getter, and `super(value)` its
    setter.
- **Names:**
  - A property wins over a method or member of the same name, also in a subclass.
  - Within one class, a name can't be both.
  - `get` and `set` only mean this at the start of a class item, followed by a name
    and a colon. Elsewhere they're ordinary names, so methods named `get:` and `set:`
    still work. Leaving out the colon, as in `get name => ...`, is an error.

```howl
class Named
  new: (name) => @name = name
  get name: => @_name
  set name: (name) => @_name = name

class Shouting extends Named
  get name: => super():upper()             -- the parent's getter
  set name: (name) => super("<#{name}>")   -- the parent's setter

print(Shouting('ann').name)                -- '<ANN>'

class Quiet extends Named
  get name: => @_name:lower()              -- keeps Named's setter

quiet = Quiet('Ann')
quiet.name = 'BOB'
print(quiet.name)                          -- 'bob'
```

### Metamethods

`meta` followed by a table gives the metamethods of the instances, by their Lua
names: `__tostring`, `__eq`, `__lt`, `__le`, `__len`, `__concat`, `__call`, `__unm`,
`__add`, `__sub`, `__mul`, `__div`, `__mod`, `__pow`, `__pairs`, `__ipairs`, `__mode`
and `__gc`, Lua 5.3's `__idiv`, `__band`, `__bor`, `__bxor`, `__shl`, `__shr` and
`__bnot`, Lua 5.4's `__close` (for [`<close>`](#constants-and-closing)), the
fallbacks `__index` and `__newindex` (below), and two fields: `__metatable`, which
`getmetatable` returns for an instance instead of its metatable, and which makes
`setmetatable` on it an error, and `__name`, which Lua 5.3 and later show in
`tostring` and in some errors. They're all accepted on every Lua, which ignores
those it lacks (see [Lua versions](#lua-versions)), so a class can give each Lua its
own.

`__name` is the class's name unless its `meta` gives another, so on Lua 5.3 and
later an instance of `Wolf` prints as `Wolf: 0x...` rather than `table: 0x...`.

```howl
class Vec
  new: (x, y) =>
    @x = x
    @y = y

  meta {
    __add: (other) => Vec(@x + other.x, @y + other.y)
    __eq: (other) => @x == other.x and @y == other.y
    __tostring: => "(#{@x}, #{@y})"
  }

class Vec3 extends Vec
  new: (x, y, z = 0) =>
    super(x, y)
    @z = z

print(Vec(1, 2) + Vec(3, 4))      -- '(4, 6)'
print(Vec3(1, 2))                 -- '(1, 2)', as Vec3 inherits __tostring
print(Vec3(1, 2) == Vec(1, 2))    -- true, as both have the same __eq
```

- **Inheritance:** subclasses inherit the metamethods and `__metatable`, and a
  subclass's own `meta` replaces those it gives. The inherited copy is the same
  function, so an `__eq` compares the instances of a class and its subclasses. In a
  metamethod, `super(...)` calls the parent's. `__name` isn't inherited, as each
  class has its own.
- **Keys:** they're names or plain strings. Any other key, an entry without a key, a
  name that isn't one of the above and a name given twice are errors.
- **Placement:** a class has at most one `meta`, anywhere in its body. Like a member,
  it's added where it stands.
- **Not members:** a member named after a metamethod or one of the fields, such as
  `__tostring: => @x`, is an error, which suggests `meta`.
- **Names:** `meta` only means this at the start of a class item, followed by `{`.
  Elsewhere it's an ordinary name, so `meta: value` and `@meta(...)` still work.

`__index` and `__newindex` are fallbacks:

- **`__index`** is called with the key, as in `(key) =>`, for a key that the
  instance doesn't have as a field, property or method.
- **`__newindex`** is called with the key and the value for an assignment to a key
  that isn't a field of the instance or a property. Without it, the assignment sets
  a field.
- **Tables:** either can be a table instead, which the key is read from or set in.
- **New fields:** setting a new field in `new` goes through `__newindex` too, so set
  those with `rawset(self, key, value)`.
- **Inheritance:** subclasses inherit the fallbacks.
- **Metatable:** they're called by the base's real `__index` and `__newindex`
  functions, so `getmetatable(obj).__index` isn't the fallback.

```howl
class Window
  new: (win) => rawset(self, 'win', win)
  get title: => @win.title
  meta {__index: (key) => @win[key]}

w = Window({title: 'Notes', width: 80})
print(w.title)          -- 'Notes', through the property
print(w.width)          -- 80, through the fallback
```

### Layout

The classes are laid out as plain tables. This layout isn't settled, and may change,
except for two names that code can rely on: an instance's `__class`, its class,
which `@@` reads, and a class's `__name`, the name from its `class` line.

- **Class object:** holds `__init`, `__base`, `__name` and `__parent`. Its metatable
  looks names up in the base and then the parent, and calling it creates an instance.
- **Instances:** an instance's metatable is the class's `__base`. The base has
  `__index` set to itself, `__class` pointing at the class and `__name` holding its
  name, and it inherits from the parent's base through its metatable.

Properties and fallbacks extend this:

- **Dispatching classes:** a class with properties or fallbacks, or with a parent
  that has them, keeps its properties in its base's `__properties`.
  - That's a table of `{get = f, set = f}` tables by name, including the inherited
    ones.
  - Its base's `__index` and `__newindex` are functions, which try the properties,
    the methods (along the bases), the fallbacks and the instance, in that order.
  - The fallbacks are kept in the base as `__hs_index` and `__hs_newindex`.
- **Inheritance:** metamethods and fallbacks are copied to the base of a subclass
  when it's created, and its properties are set up then.

A class without a parent, properties, fallbacks or metamethods needs none of this,
and compiles to the plain layout alone.

## Lua versions

Howlscript runs on LuaJIT 2.1 and Lua 5.2 to 5.5. The compiler checks what the Lua
running it supports and compiles for that Lua, unless it's given a target: `luajit`
for any LuaJIT 2.1, `luajit-2026` for LuaJIT 2.1 built since July 2026, `5.2`,
`5.3`, `5.4`, `5.5`, or `portable` for Lua that loads on all of them
(`howlscript compile --target`, or `to_lua`'s `target` option). Where Lua's
differences would change what Howlscript means, it makes up for them:

- **Loop variables:** Lua 5.5 makes the variables of a `for` loop constants. There, a
  loop variable that the loop assigns is a local copy of a hidden one, so assigning
  it works on every Lua.
- **`\u{XXX}` escapes:** Lua 5.2 lacks them, so there they become decimal escapes of
  the character's UTF-8 bytes.
- **LuaJIT's FFI numbers:** `10LL`, `10ULL` and `2i` are an error on other Luas, which
  have no such numbers.
- **Bitwise operators and `//`:** where the Lua lacks them, they become calls to its
  bit library and `math.floor(a / b)` (see
  [Bitwise operators and floor division](#bitwise-operators-and-floor-division)).
- **`<close>`:** only Lua 5.4 and later have to-be-closed locals, so `<close>` is an
  error for other targets, while `<const>` works everywhere (see
  [Constants and closing](#constants-and-closing)).

`portable` takes the form that works everywhere for each: loop variables get the
hidden copies, `\u{XXX}` escapes become decimal ones, `//` becomes `math.floor`, and
FFI numbers, bitwise operators and `<close>` are an error.

```howl
sum = 0
for i = 1, 3
  i *= 10       -- in Lua 5.5 and portable: for __hs_i1 = 1, 3 do local i = __hs_i1
  sum += i
sum             -- 60
"caf\u{e9}"     -- 'café'; in Lua 5.2 and portable: "caf\195\169"
x = 10LL        -- error, except in LuaJIT: '10LL': 64-bit integer and imaginary numbers need LuaJIT
y = 7 // 2      -- 3; in LuaJIT, Lua 5.2 and portable: __hs_floor(7 / 2)
```

Otherwise the Lua is the same everywhere, and the differences between Luas show
through:

- **Numbers:** Lua 5.3 and later have integers and floats, so `4 / 2` is `2.0` there,
  and `2` in LuaJIT and Lua 5.2.
- **Library:** `table.unpack` is Lua 5.2's and later's, while LuaJIT has `unpack`.
  Only LuaJIT has `setfenv`; give `load` an environment instead.
- **Metamethods:** LuaJIT ignores `__gc` on tables, and `__len`, `__pairs` and
  `__ipairs` on tables unless it's built with Lua 5.2 compatibility. Lua 5.4 and
  later ignore `__ipairs`. Only Lua 5.3 and later show `__name`.
