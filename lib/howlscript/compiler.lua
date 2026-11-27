-- Copyright 2026 The Howl Developers
-- License: MIT (see LICENSE.md at the top-level directory of the distribution)

-- Compiles the AST from the parser into Lua, in a single pass that also resolves
-- names: an assignment to a name that isn't visible declares a new local.
--
-- The blocks that are values, with and comprehensions, are lowered with a "sink"
-- saying what to do with their value: return it, assign it, or discard it. When
-- such a block is assigned or returned it's lowered in place; anywhere else in an
-- expression it becomes an immediately called function (an IIFE). The other blocks
-- (if, switch, do and loops) are statements, without a value, also as the last
-- statement of a function. Statement modifiers (`f(x) if x`) are separate from the
-- if statement: they pass on the value of the statement they modify.
--
-- Generated names start with `__hs`, which the lexer doesn't allow in source.

-- The JIT only slows code this recursive and branchy down: it keeps recording
-- traces that abort, which made compiling several times slower.
jit.off(true, true)

local Scope = require('howlscript.scope')
local Emitter = require('howlscript.emitter')
local raise = require('howlscript.errors').raise

local concat = table.concat
-- string functions are used directly rather than as methods, since Howl gives
-- strings an __index function that makes method calls slow
local format, match, lower = string.format, string.match, string.lower

local lua_keywords = {}
for kw in ([[
  and break do else elseif end false for function goto if in local nil not or
  repeat return then true until while
]]):gmatch('%a+') do
  lua_keywords[kw] = true
end

-- Lua keywords that Howlscript doesn't reserve, so they can reach the compiler as names
local lua_only = { ['end'] = true, ['function'] = true, ['goto'] = true, ['repeat'] = true, ['until'] = true }

local function valid_name(s)
  return not lua_keywords[s] and match(s, '^[%a_][%w_]*$') ~= nil
end

local function field(name)
  if valid_name(name) then return '.' .. name end
  return '[' .. format('%q', name) .. ']'
end

local function key(name)
  if valid_name(name) then return name end
  return '[' .. format('%q', name) .. ']'
end

-- Lua operator precedences, for parenthesizing
local precedence = {
  ['or'] = 1, ['and'] = 2,
  ['<'] = 3, ['>'] = 3, ['<='] = 3, ['>='] = 3, ['=='] = 3, ['~='] = 3, ['!='] = 3,
  ['..'] = 4, ['+'] = 5, ['-'] = 5, ['*'] = 6, ['/'] = 6, ['%'] = 6, ['^'] = 8,
}
local UNARY = 7

local value_blocks = { With = true, Comprehension = true }
local calls = { Call = true, MethodCall = true, WithCall = true }

-- what Lua accepts as the receiver of a call, index or field access without
-- parentheses (immediately called functions included)
local prefix_kinds = {
  Name = true, Field = true, Index = true, Call = true, MethodCall = true,
  WithCall = true, Paren = true, Self = true, SelfField = true, ClassRef = true,
  ClassField = true, WithField = true, Raw = true, Super = true,
}
for k in pairs(value_blocks) do prefix_kinds[k] = true end

local function raw(code)
  return { k = 'Raw', code = code }
end

-- Expressions that are cheap and without side effects, so they can be evaluated
-- more than once.
local function is_simple(e)
  local k = e.k
  if k == 'Name' or k == 'Self' or k == 'SelfField' or k == 'Number' or k == 'Raw'
    or k == 'Nil' or k == 'True' or k == 'False' then
    return true
  end
  if k == 'String' then
    for _, p in ipairs(e.parts) do
      if type(p) ~= 'string' then return false end
    end
    return true
  end
  return false
end

-- Expressions that are plain lookups, repeated for each name a pattern extracts.
local function is_path(e)
  local k = e.k
  if k == 'Name' or k == 'Self' or k == 'SelfField' or k == 'Raw' then return true end
  return k == 'Field' and is_path(e.obj)
end

-- Whether a loop body has a `continue` for the loop itself.
local stops_continue = { For = true, ForIn = true, While = true, Func = true, Comprehension = true }
local function has_continue(n)
  if n.k == 'Continue' then return true end
  if n.k and stops_continue[n.k] then return false end
  for _, v in pairs(n) do
    if type(v) == 'table' and has_continue(v) then return true end
  end
  return false
end

local DISCARD = { k = 'discard' }
local IMPLICIT_RETURN = { k = 'return', implicit = true }
local FILE_RETURN = { k = 'return', implicit = true, file = true }

-- Lua's metamethods, which a class passes on to its subclasses: Lua looks them up
-- in the metatable itself, so the base of a subclass needs copies of them.
local metamethods = {
  '__tostring', '__len', '__eq', '__lt', '__le', '__concat', '__call', '__unm', '__add',
  '__sub', '__mul', '__div', '__mod', '__pow', '__pairs', '__ipairs', '__mode', '__gc',
}
local is_metamethod = {}
for _, name in ipairs(metamethods) do is_metamethod[name] = true end

-- The runtime support for classes, prepended on the first line of files that need
-- it, so the Lua stays self-contained.
--
-- `__hs_setup(class, own)` runs when a class is created. It copies the metamethods
-- of the ancestors' bases, and the `__index:` and `__newindex:` fallbacks
-- (`__hs_index`, `__hs_newindex`). A class with properties or fallbacks of its own
-- (`own`), or with an ancestor that dispatches, then dispatches too: its base gets
-- `__properties`, a flat table of `{get, set}` by name that starts out with the
-- ancestors' properties, and `__index` and `__newindex` functions that go through
-- the properties, the methods, the fallbacks and finally the instance. Methods are
-- looked up raw along the chain of bases, so that the dispatcher of a parent never
-- runs with the base of a subclass as `self`. It returns the properties table.
--
-- `__hs_hook(class)` runs at the end of a class body. It makes the class's
-- `__inherited` run the setup for a subclass first, for MoonScript subclasses, and
-- then any `__inherited` the class had. The setup is skipped for subclasses that
-- dispatch already, which keeps it from resetting their properties.
local CLASS_SUPPORT = string.gsub([[
local __hs_setup, __hs_hook
do
  local rawget, rawset, getmetatable, pairs, type, error, tostring =
    rawget, rawset, getmetatable, pairs, type, error, tostring
  local inherited_keys = {'__hs_index', '__hs_newindex', ]] ..
  "'" .. table.concat(metamethods, "', '") .. "'" .. [[}
  local function dispatch(b, props)
    rawset(b, '__properties', props)
    rawset(b, '__index', function(o, k)
      local p = props[k]
      if p ~= nil then
        local get = p.get
        if get == nil then error("property '" .. tostring(k) .. "' is write-only", 2) end
        return get(o)
      end
      local a = b
      repeat
        local v = rawget(a, k)
        if v ~= nil then return v end
        a = getmetatable(a)
      until a == nil
      local f = rawget(b, '__hs_index')
      if type(f) == 'function' then return f(o, k) end
      if f ~= nil then return f[k] end
    end)
    rawset(b, '__newindex', function(o, k, v)
      local p = props[k]
      if p ~= nil then
        local set = p.set
        if set == nil then error("property '" .. tostring(k) .. "' is read-only", 2) end
        set(o, v)
        return
      end
      local f = rawget(b, '__hs_newindex')
      if type(f) == 'function' then
        f(o, k, v)
      elseif f ~= nil then
        f[k] = v
      else
        rawset(o, k, v)
      end
    end)
  end
  __hs_setup = function(c, own)
    local b, parent, props = c.__base, c.__parent, nil
    local a = parent and parent.__base
    while a do
      for i = 1, #inherited_keys do
        local k = inherited_keys[i]
        if rawget(b, k) == nil then rawset(b, k, rawget(a, k)) end
      end
      local inherited = rawget(a, '__properties')
      if inherited then
        props = props or {}
        for k, p in pairs(inherited) do
          if props[k] == nil then props[k] = p end
        end
      end
      a = getmetatable(a)
    end
    if own or props then
      props = props or {}
      dispatch(b, props)
    end
    return props
  end
  __hs_hook = function(c)
    local inherited = c.__inherited
    rawset(c, '__inherited', function(cls, child)
      if rawget(child.__base, '__properties') == nil then __hs_setup(child) end
      if inherited then return inherited(cls, child) end
    end)
  end
end
]], '\n%s*', ' ')

local Compiler = {}
Compiler.__index = Compiler

-- the stmt_<Kind> and e_<Kind> methods by node kind, filled in at the end
local stmt_handlers, expr_handlers = {}, {}

local function new(source)
  return setmetatable({
    E = Emitter.new(source),
    n_tmp = 0,
    with_stack = {},
    cls = nil,     -- the class being compiled: { c, b, p, method, static, accessor }
    fn = nil,      -- the function being compiled: { vararg, iife, loop }
    scope = nil,
    needs_invoke = false,
    needs_class_support = false,
    warnings = {}, -- see check_unused
  }, Compiler)
end

function Compiler:error(message, n, len)
  raise(message, n.line or 1, n.col or 1, len)
end

function Compiler:tmp(what)
  self.n_tmp = self.n_tmp + 1
  return '__hs_' .. what .. self.n_tmp
end

function Compiler:push_scope()
  self.scope = Scope.new(self.scope)
end

function Compiler:pop_scope()
  self:check_unused(self.scope)
  self.scope = self.scope.parent
end

-- Warns about the locals of a scope that are never read. Parameters, loop variables
-- and classes aren't tracked, and nor are names starting with '_'.
function Compiler:check_unused(scope)
  for _, decl in ipairs(scope.decls) do
    if decl.tracked and not decl.used then
      local w = self.warnings
      w[#w + 1] = {
        line = decl.line,
        col = decl.col,
        len = #decl.name,
        message = format("'%s' is never used; remove it, or start its name with '_'", decl.name),
      }
    end
  end
end

function Compiler:check_name(name, n)
  if lua_only[name] then
    self:error(format("'%s' is a Lua keyword and can't be used as a variable name", name), n, #name)
  end
end

-- Notes that generated code reads `name`, which can be a local.
function Compiler:uses(name)
  local decl = self.scope:lookup(name)
  if decl then decl.used = true end
end

-- Declares a local assigned or declared at the node `n`, which is tracked for
-- being used.
function Compiler:declare(name, n)
  local decl = self.scope:declare(name, n.line)
  decl.col = n.col
  decl.tracked = string.byte(name) ~= 95 -- '_'
  return decl
end

-- Declares the names that are targets of an assignment (`targets`, a list of
-- nodes that can be patterns), or else of a statement `s`.
function Compiler:declare_all(names, targets, s)
  for _, name in ipairs(names) do
    self:declare(name, targets and self:target_node(targets, name) or s)
  end
end

-- The Name node for `name` among assignment targets, including in patterns.
function Compiler:target_node(targets, name)
  for _, t in ipairs(targets) do
    if t.k == 'Name' and t.v == name then return t end
    if t.k == 'Pattern' then
      for _, entry in ipairs(t.entries) do
        local found = self:target_node({ entry.target }, name)
        if found then return found end
      end
    end
  end
end

-- Whether the node `n` refers to any of the names in the set `names`, leaving out
-- functions inside it with `outside_funcs`.
local function references(n, names, outside_funcs)
  if n.k == 'Name' and names[n.v] then return true end
  if outside_funcs and n.k == 'Func' then return false end
  for _, v in pairs(n) do
    if type(v) == 'table' and references(v, names, outside_funcs) then return true end
  end
  return false
end

-- For an assignment with functions among its values and new names among its
-- targets: when another value uses one of the new names, the values that aren't
-- functions are evaluated into temporaries first. Returns the values to assign.
function Compiler:hoist_values(values, fresh)
  local set = {}
  for _, name in ipairs(fresh) do set[name] = true end
  local needed = false
  for _, v in ipairs(values) do
    if v.k ~= 'Func' and references(v, set) then
      needed = true
      break
    end
  end
  if not needed then return values end

  -- a function's inline body takes the rest of the line, so the functions come
  -- last, and the values before them each give one value
  local tmps, exprs, out = {}, {}, {}
  for _, v in ipairs(values) do
    if v.k == 'Func' then
      out[#out + 1] = v
    else
      tmps[#tmps + 1] = self:tmp('val')
      out[#out + 1] = raw(tmps[#tmps])
      exprs[#exprs + 1] = v
    end
  end
  self.E:w('local ' .. concat(tmps, ', ') .. ' = ')
  self:expr_list(exprs)
  self.E:w('; ')
  return out
end

-- Declares a parameter or loop variable, which may not shadow a visible local,
-- other than one being assigned the value it's in.
function Compiler:bind(name, n, what)
  self:check_name(name, n)
  if name ~= '_' and name ~= 'self' then
    local decl = self.scope:lookup(name)
    if decl and not decl.assigning then
      self:error(format(
        "%s '%s' shadows the local declared on line %d; rename one of them",
        what, name, decl.line), n, #name)
    end
  end
  self.scope:declare(name, n.line)
end

function Compiler:need_self(n)
  if not self.scope:lookup('self') then
    self:error("'@' refers to self, but there's none here; methods are defined with '=>'", n)
  end
end

function Compiler:with_var(n)
  local var = self.with_stack[#self.with_stack]
  if not var then
    self:error('this refers to the target of a with block, but there is none here', n)
  end
  return var
end

function Compiler:super_cls(n, need_method)
  local cls = self.cls
  if not cls or (need_method and not cls.method) then
    self:error(cls
      and "'super' can only be used in a class method; define the method as a class item, as in 'name: =>' or '@name: =>'"
      or "'super' can only be used in a class method", n)
  end
  if not cls.p then
    self:error("'super' needs a parent class, given with 'extends'", n)
  end
  return cls
end

-- Blocks and sinks

function Compiler:stmt(s)
  local handler = stmt_handlers[s.k]
  if not handler then
    self:error('unexpected ' .. s.k, s)
  end
  handler(self, s)
end

-- Compiles a list of statements. The last one's value goes to `sink`, and with
-- `wrap_last` a final return or break is wrapped in do ... end, since Lua code
-- follows it.
function Compiler:block(stmts, sink, wrap_last)
  if sink == DISCARD then sink = nil end
  local n = #stmts
  for i = 1, n do
    local s = stmts[i]
    if i < n and (s.k == 'Return' or s.k == 'Break' or s.k == 'Continue') then
      self:error("unreachable code after '" .. lower(s.k) .. "'", stmts[i + 1])
    end
    if i < n then
      self:stmt(s)
    elseif sink then
      self:tail(s, sink, wrap_last)
    elseif wrap_last and (s.k == 'Return' or s.k == 'Break') then
      stmt_handlers[s.k](self, s, true)
    else
      self:stmt(s)
    end
  end
end

-- Compiles the last statement of a block, sending its value to the sink.
function Compiler:tail(s, sink, wrap)
  local k = s.k
  -- An if, unless, switch or do ending a function gives no value, so the function
  -- returns only what its bodies return with `return`. A call ending a body is just
  -- called, but a value there would do nothing: that's an error, suggesting the
  -- return it likely misses.
  if sink.no_value and k == 'ExprStmt' then
    local e = s.exprs[1]
    if #s.exprs > 1 or not (calls[e.k] or (e.k == 'Safe' and calls[e.e.k])) then
      self:error(format(
        "the '%s' ending this function gives no value, so this does nothing; write 'return' before it to return it",
        sink.no_value), e)
    end
  end

  if k == 'ExprStmt' then
    if #s.exprs == 1 and value_blocks[s.exprs[1].k] then
      return self:lower(s.exprs[1], sink)
    end
    if sink.k == 'discard' then return self:stmt_ExprStmt(s) end
    return self:apply(sink, s.exprs, s.line)
  elseif k == 'If' and s.decorator then
    -- a modifier passes on the value of the statement it modifies: -> f(x) if x
    return self:stmt_If(s, sink)
  elseif k == 'If' or k == 'Switch' or k == 'Do' then
    -- in a file, a value there is reported as doing nothing, without the hint
    local no_value = sink.no_value
    if sink.implicit and not sink.file then
      no_value = k == 'Switch' and 'switch' or k == 'Do' and 'do' or s.unless and 'unless' or 'if'
    end
    return stmt_handlers[k](self, s, no_value and { k = 'discard', no_value = no_value } or nil)
  elseif k == 'With' then
    return self:lower(s, sink)
  elseif k == 'Return' or k == 'Break' then
    return stmt_handlers[k](self, s, wrap)
  elseif sink.k ~= 'discard' and k == 'Class' then
    self:stmt(s)
    return self:apply(sink, { { k = 'Name', v = s.name } })
  end
  self:stmt(s)
end

-- Sends the values of `exprs` to the sink.
function Compiler:apply(sink, exprs, line)
  local E = self.E
  local k = sink.k
  if k == 'discard' then
    return self:stmt_ExprStmt({ k = 'ExprStmt', exprs = exprs, line = line, col = exprs[1].col })
  end
  E:stmt(line)
  if k == 'return' then
    E:w('return ')
    self:expr_list(exprs)
  elseif k == 'assign' then
    self:targets(sink.targets)
    E:w(' = ')
    self:expr_list(exprs)
  end
end

-- Lowers a block used as a value in place, sending its value to the sink.
function Compiler:lower(e, sink)
  local k = e.k
  if k == 'With' then
    return self:lower_with(e, sink)
  elseif k == 'Comprehension' then
    if sink.k == 'discard' then
      self:error('this comprehension does nothing; only calls can be statements', e)
    end
    return self:lower_comprehension(e, sink)
  end
  return self:apply(sink, { e }, e.line)
end

-- If, switch and do take a sink for the last statements of their bodies only from
-- tail(): a modifier's to pass on a value, and otherwise one marking the end of a
-- function, where values have to be returned explicitly.
function Compiler:stmt_If(s, sink)
  local E = self.E
  E:stmt(s.line)

  -- `x = 1 if c` declares x outside the if, where it can be used
  local inner = s.decorator and s.bodies[1][1]
  if inner and inner.k == 'Assign' then
    local fresh, seen = {}, {}
    for _, t in ipairs(inner.targets) do
      if t.k == 'Name' and self.scope:is_fresh(t.v) and not seen[t.v] then
        self:check_name(t.v, t)
        fresh[#fresh + 1] = t.v
        seen[t.v] = true
      end
    end
    if #fresh > 0 then
      E:w('local ' .. concat(fresh, ', ') .. '; ')
      self:declare_all(fresh, inner.targets, s)
    end
  end

  for i, cond in ipairs(s.conds) do
    if i == 1 then
      E:w('if ')
    else
      E:sp(cond.line)
      E:w('elseif ')
    end
    if i == 1 and s.unless then
      E:w('not ')
      self:expr(cond, UNARY)
    else
      self:expr(cond)
    end
    E:w(' then')
    self:push_scope()
    self:block(s.bodies[i], sink)
    self:pop_scope()
  end

  if s.else_body then
    E:sp()
    E:w('else')
    self:push_scope()
    self:block(s.else_body, sink)
    self:pop_scope()
  end
  E:sp()
  E:w('end')
end

function Compiler:stmt_Switch(s, sink)
  local E = self.E
  E:stmt(s.line)
  local subject = s.subject
  local tmp
  if not is_simple(subject) then
    tmp = self:tmp('switch')
    E:w('do local ' .. tmp .. ' = ')
    self:expr(subject)
    E:w(';')
    subject = raw(tmp)
  end

  for i, clause in ipairs(s.clauses) do
    if i == 1 then
      E:sp()
      E:w('if ')
    else
      E:sp(clause.line)
      E:w('elseif ')
    end
    -- the case value goes on the left, so its __eq is the one used
    local cond
    for _, v in ipairs(clause.values) do
      local test = { k = 'Binop', op = '==', l = v, r = subject, line = v.line }
      cond = cond and { k = 'Binop', op = 'or', l = cond, r = test, line = cond.line } or test
    end
    self:expr(cond)
    E:w(' then')
    self:push_scope()
    self:block(clause.body, sink)
    self:pop_scope()
  end

  if s.else_body then
    E:sp()
    E:w('else')
    self:push_scope()
    self:block(s.else_body, sink)
    self:pop_scope()
  end
  E:sp()
  E:w(tmp and 'end end' or 'end')
end

function Compiler:lower_with(s, sink)
  local E = self.E
  local var = self:tmp('with')
  E:stmt(s.line)
  E:w('do local ' .. var .. ' = ')
  self:expr(s.target)
  self.with_stack[#self.with_stack + 1] = var
  -- the value of a with block is its target, which code after the body passes on
  local passes_value = sink and sink.k ~= 'discard'
  self:push_scope()
  self:block(s.body, nil, passes_value)
  self:pop_scope()
  self.with_stack[#self.with_stack] = nil
  if passes_value then
    self:apply(sink, { raw(var) })
  end
  E:sp()
  E:w('end')
end

function Compiler:stmt_Do(s, sink)
  local E = self.E
  E:stmt(s.line)
  E:w('do')
  self:push_scope()
  self:block(s.body, sink)
  self:pop_scope()
  E:sp()
  E:w('end')
end

-- Emits the head of a loop or comprehension clause, up to and including its 'do',
-- binding the loop variables. Returns how many 'end's close it.
function Compiler:loop_head(s)
  local E = self.E

  if s.k == 'For' then
    E:w('for ' .. s.var .. ' = ')
    self:expr(s.start)
    E:w(', ')
    self:expr(s.stop)
    if s.step then
      E:w(', ')
      self:expr(s.step)
    end
    E:w(' do')
    self:bind(s.var, s.var_tok, 'loop variable')
    return 1
  elseif s.k == 'While' then
    E:w('while ')
    self:expr(s.cond)
    E:w(' do')
    return 1
  end

  if s.star then
    local list, i = self:tmp('list'), self:tmp('i')
    local star, start, stop, step = s.star, nil, nil, nil
    if star.k == 'Slice' then
      start, stop, step, star = star.start, star.stop, star.step, star.obj
      if start and start.k == 'Unop' and start.op == '-' and start.e.k == 'Number' then
        self:error("a slice can't start at a negative index; only its stop counts from the end", start)
      end
    end
    E:w('do local ' .. list .. ' = ')
    self:expr(star)
    -- as in MoonScript, a negative stop counts from the end: #list + stop
    local negative = stop and stop.k == 'Unop' and stop.op == '-' and stop.e.k == 'Number'
      and (tonumber(stop.e.v) or 0) > 0
    local max
    if stop and stop.k ~= 'Number' and not negative then
      max = self:tmp('max')
      E:w('; local ' .. max .. ' = ')
      self:expr(stop)
    end
    E:w('; for ' .. i .. ' = ')
    if start then self:expr(start) else E:w('1') end
    E:w(', ')
    if max then
      E:w(format('%s < 0 and #%s + %s or %s', max, list, max, max))
    elseif negative then
      E:w('#' .. list .. ' - ' .. stop.e.v)
    elseif stop then
      self:expr(stop)
    else
      E:w('#' .. list)
    end
    if step then
      E:w(', ')
      self:expr(step)
    end
    E:w(' do')
    local var = s.vars[1]
    local item = list .. '[' .. i .. ']'
    if var.k == 'Pattern' then
      self:bind_pattern(var, raw(item), 'loop variable')
    else
      E:w(' local ' .. var.v .. ' = ' .. item)
      self:bind(var.v, var, 'loop variable')
    end
    return 2
  end

  local names, patterns = {}, {}
  for i, var in ipairs(s.vars) do
    if var.k == 'Pattern' then
      names[i] = self:tmp('item')
      patterns[#patterns + 1] = { var, names[i] }
    else
      names[i] = var.v
    end
  end
  E:w('for ' .. concat(names, ', ') .. ' in ')
  self:expr_list(s.exprs)
  E:w(' do')
  for _, var in ipairs(s.vars) do
    if var.k == 'Name' then self:bind(var.v, var, 'loop variable') end
  end
  for _, p in ipairs(patterns) do
    self:bind_pattern(p[1], raw(p[2]), 'loop variable')
  end
  return 1
end

-- Compiles a loop, which gives no value, also at the end of a function.
function Compiler:loop(s)
  local E = self.E
  local loop = { label = has_continue(s.body) and self:tmp('continue') or nil }
  E:stmt(s.line)
  self:declare_modifier_targets(s)
  self:push_scope()
  local closes = self:loop_head(s)
  local saved = self.fn.loop
  self.fn.loop = loop
  self:block(s.body, nil, loop.label ~= nil)
  self.fn.loop = saved
  if loop.label then
    -- a label ending the body is outside the scope of the body's locals, so the
    -- gotos can jump past them
    E:sp()
    E:w('::' .. loop.label .. '::')
  end
  for _ = 1, closes do
    E:sp()
    E:w('end')
  end
  self:pop_scope()
end

function Compiler:lower_comprehension(c, sink)
  local E = self.E
  local acc = self:tmp('acc')
  local n = c.kind == 'list' and self:tmp('n')
  E:stmt(c.line)
  E:w('do local ' .. acc .. (n and (', ' .. n .. ' = {}, 0') or ' = {}'))
  self:push_scope()

  local closes = 0
  for _, clause in ipairs(c.clauses) do
    E:sp(clause.line)
    if clause.k == 'filter' then
      E:w(clause.unless and 'if not ' or 'if ')
      self:expr(clause.cond, clause.unless and UNARY or nil)
      E:w(' then')
      closes = closes + 1
    else
      closes = closes + self:loop_head(clause)
    end
  end

  if n then
    E:stmt(c.expr.line)
    E:w(format('%s = %s + 1; %s[%s] = ', n, n, acc, n))
    self:expr(c.expr)
  elseif c.vexpr then
    E:stmt(c.kexpr.line)
    E:w(acc .. '[')
    self:expr(c.kexpr)
    E:w('] = ')
    self:expr(c.vexpr)
  else
    -- a single expression gives both the key and the value
    local k, v = self:tmp('k'), self:tmp('v')
    E:stmt(c.kexpr.line)
    E:w('local ' .. k .. ', ' .. v .. ' = ')
    self:expr(c.kexpr)
    E:w(format('; %s[%s] = %s', acc, k, v))
  end

  for _ = 1, closes do
    E:sp()
    E:w('end')
  end
  self:pop_scope()
  self:apply(sink, { raw(acc) })
  E:sp()
  E:w('end')
end

-- A value block inside an expression, as an immediately called function.
function Compiler:iife(e)
  local E = self.E
  local vararg = self.fn.vararg
  E:w(vararg and '(function(...)' or '(function()')
  local saved = self.fn
  self.fn = { vararg = vararg, iife = true }
  self:push_scope()
  self:lower(e, { k = 'return' })
  self:pop_scope()
  self.fn = saved
  E:sp()
  E:w(vararg and 'end)(...)' or 'end)()')
end

-- Statements

function Compiler:stmt_ExprStmt(s)
  local e = s.exprs[1]
  if #s.exprs > 1 then
    self:error('a list of values can only be the last statement of a function, which returns it', s.exprs[2])
  end
  if value_blocks[e.k] then
    return self:lower(e, DISCARD)
  end
  if e.k == 'Safe' and calls[e.e.k] then
    return self:safe_stmt(e, s.line)
  end
  if not calls[e.k] then
    self:error('this expression does nothing; only calls can be statements', e)
  end
  self.E:stmt(s.line)
  self:expr(e)
end

-- Rejects values beyond the targets, which Lua drops.
function Compiler:check_extra_values(n_targets, values)
  local extra = values[n_targets + 1]
  if not extra then return end
  local before = values[n_targets]
  if before and before.table_call then
    self:error("a table after a name passes only the table, so this value would be dropped; to pass both, write f({...}, x)", extra)
  end
  self:error(format('%d %s assigned to %d %s, so this one would be dropped', #values,
    #values == 1 and 'value is' or 'values are', n_targets, n_targets == 1 and 'target' or 'targets'), extra)
end

function Compiler:stmt_Assign(s)
  local E = self.E
  self:check_extra_values(#s.targets, s.values)
  for _, t in ipairs(s.targets) do
    if t.k == 'Pattern' then return self:destructure(s) end
  end

  local fresh, seen = {}, {}
  local all_fresh = true
  for _, t in ipairs(s.targets) do
    if t.k == 'Name' then
      self:check_name(t.v, t)
      if self.scope:is_fresh(t.v) and not seen[t.v] then
        fresh[#fresh + 1] = t.v
        seen[t.v] = true
      else
        all_fresh = false
      end
    else
      all_fresh = false
    end
  end

  local values = s.values
  E:stmt(s.line)

  -- As in MoonScript, the new names are visible in their own value when it's a
  -- with block or a comprehension, and in the functions among the values, which
  -- can then call themselves. Otherwise they're visible after the statement, so
  -- `x = x + 1` reads the global x.
  local block = #values == 1 and value_blocks[values[1].k]
  local func = false
  for _, v in ipairs(values) do
    if v.k == 'Func' then func = true end
  end

  if block or func then
    -- Only the functions see the new names: other values that use one are
    -- evaluated into temporaries before the names are declared, so they read the
    -- outer ones, as in `tostring, f = tostring, -> 1`. Creating a function has no
    -- side effects, so evaluating them first keeps the order.
    if func and #fresh > 0 then
      values = self:hoist_values(values, fresh)
    end
    local decls = {}
    if #fresh > 0 then
      E:w('local ' .. concat(fresh, ', ') .. (block and '' or '; '))
      for i, name in ipairs(fresh) do
        -- parameters and loop variables in the value may still use the name
        decls[i] = self:declare(name, self:target_node(s.targets, name) or s)
        decls[i].assigning = true
      end
    end
    if block then
      self:lower(values[1], { k = 'assign', targets = s.targets })
    else
      self:targets(s.targets)
      E:w(' = ')
      self:expr_list(values)
    end
    for _, decl in ipairs(decls) do decl.assigning = nil end
    return
  end

  if all_fresh then
    E:w('local ')
  elseif #fresh > 0 then
    E:w('local ' .. concat(fresh, ', ') .. '; ')
  end
  self:targets(s.targets)
  E:w(' = ')
  self:expr_list(values)
  -- names are visible after the statement, not in its own right-hand side
  self:declare_all(fresh, s.targets, s)
end

function Compiler:targets(list)
  for i, t in ipairs(list) do
    if i > 1 then self.E:w(', ') end
    self:target(t)
  end
end

-- An assignment target, which unlike a name read doesn't count as using a local.
function Compiler:target(t)
  if t.k == 'Name' then
    self:check_name(t.v, t)
    self.E:at(t.line)
    self.E:w(t.v)
  else
    self:expr(t)
  end
end

-- Collects what a pattern assigns as { target, value } pairs, with values reading
-- from `base`.
function Compiler:collect_leaves(pattern, base, out)
  local pos = 0
  for _, entry in ipairs(pattern.entries) do
    local access
    if entry.k == 'pos' then
      pos = pos + 1
      access = { k = 'Index', obj = base, key = { k = 'Number', v = tostring(pos) } }
    elseif entry.k == 'named' then
      access = { k = 'Field', obj = base, name = entry.key }
    else
      access = { k = 'Index', obj = base, key = entry.key }
    end
    if entry.target.k == 'Pattern' then
      self:collect_leaves(entry.target, access, out)
    else
      out[#out + 1] = { target = entry.target, value = access }
    end
  end
  return out
end

-- Declares the names in a pattern as new locals, for parameters and loop
-- variables, and assigns them from `base`.
function Compiler:bind_pattern(pattern, base, what)
  local E = self.E
  local leaves = self:collect_leaves(pattern, base, {})
  local names = {}
  for i, leaf in ipairs(leaves) do
    if leaf.target.k ~= 'Name' then
      self:error('only names can be bound by a ' .. what, leaf.target)
    end
    names[i] = leaf.target.v
  end
  E:stmt()
  E:w('local ' .. concat(names, ', ') .. ' = ')
  for i, leaf in ipairs(leaves) do
    if i > 1 then E:w(', ') end
    self:expr(leaf.value)
  end
  for i, leaf in ipairs(leaves) do
    self:bind(names[i], leaf.target, what)
  end
end

function Compiler:destructure(s)
  local E = self.E
  local targets, values = s.targets, s.values
  local fresh, seen = {}, {}
  local all_fresh = true

  local function note(t)
    if t.k == 'Name' then
      self:check_name(t.v, t)
      if self.scope:is_fresh(t.v) and not seen[t.v] then
        fresh[#fresh + 1] = t.v
        seen[t.v] = true
        return
      end
    end
    all_fresh = false
  end

  E:stmt(s.line)

  -- a single pattern taking apart a plain lookup reads from it directly
  if #targets == 1 and #values == 1 and is_path(values[1]) then
    local leaves = self:collect_leaves(targets[1], values[1], {})
    for _, leaf in ipairs(leaves) do note(leaf.target) end
    if all_fresh then
      E:w('local ')
    elseif #fresh > 0 then
      E:w('local ' .. concat(fresh, ', ') .. '; ')
    end
    for i, leaf in ipairs(leaves) do
      if i > 1 then E:w(', ') end
      self:target(leaf.target)
    end
    E:w(' = ')
    for i, leaf in ipairs(leaves) do
      if i > 1 then E:w(', ') end
      self:expr(leaf.value)
    end
    self:declare_all(fresh, targets, s)
    return
  end

  -- otherwise the values are evaluated into temporaries first
  local lua_targets, leaves, tmps = {}, {}, {}
  for i, t in ipairs(targets) do
    if t.k == 'Pattern' then
      local tmp = self:tmp('obj')
      tmps[#tmps + 1] = tmp
      lua_targets[i] = raw(tmp)
      self:collect_leaves(t, raw(tmp), leaves)
    else
      lua_targets[i] = t
      note(t)
    end
  end
  for _, leaf in ipairs(leaves) do note(leaf.target) end

  if #fresh > 0 then
    E:w('local ' .. concat(fresh, ', ') .. '; ')
  end
  if #targets == 1 then
    E:w('do local ' .. tmps[1] .. ' = ')
  else
    E:w('do local ' .. concat(tmps, ', ') .. '; ')
    self:targets(lua_targets)
    E:w(' = ')
  end
  self:expr_list(values)
  E:w('; ')
  for i, leaf in ipairs(leaves) do
    if i > 1 then E:w(', ') end
    self:target(leaf.target)
  end
  E:w(' = ')
  for i, leaf in ipairs(leaves) do
    if i > 1 then E:w(', ') end
    self:expr(leaf.value)
  end
  E:w(' end')
  self:declare_all(fresh, targets, s)
end

function Compiler:stmt_Update(s)
  local E = self.E
  local target = s.target
  E:stmt(s.line)

  -- receivers and keys with side effects are evaluated once
  local names, values = {}, {}
  local function once(e)
    if is_simple(e) then return e end
    local name = self:tmp('ref')
    names[#names + 1] = name
    values[#values + 1] = e
    return raw(name)
  end

  local t = target
  if target.k == 'Name' then
    self:check_name(target.v, target)
    -- MoonScript declares a local here, `local x = x + 1`, which reads the global
    -- and drops the result at the end of the block
    if self.scope:is_fresh(target.v) then
      self:error(format(
        "'%s' isn't a local, so there's nothing to update; assign it first, or update the global through _G, as in _G.%s += 1",
        target.v, target.v), target, #target.v)
    end
  elseif target.k == 'Field' and target.obj.k ~= 'Super' then
    t = { k = 'Field', obj = once(target.obj), name = target.name, line = target.line }
  elseif target.k == 'Index' then
    t = { k = 'Index', obj = once(target.obj), key = once(target.key), line = target.line }
  end

  if #names > 0 then
    E:w('do local ' .. concat(names, ', ') .. ' = ')
    self:expr_list(values)
    E:w('; ')
  end
  self:expr(t)
  E:w(' = ')
  self:expr({ k = 'Binop', op = s.op, l = t, r = s.value })
  if #names > 0 then E:w(' end') end
end

function Compiler:stmt_Return(s, wrap)
  local E = self.E
  if self.fn.iife then
    self:error("'return' can't be used here, as the expression it's in is compiled to a function; assign the expression to a variable first", s)
  end
  local values = s.values
  if #values == 1 and value_blocks[values[1].k] then
    return self:lower(values[1], { k = 'return' })
  end
  E:stmt(s.line)
  E:w(wrap and 'do return' or 'return')
  if #values > 0 then
    E:w(' ')
    self:expr_list(values)
  end
  if wrap then E:w(' end') end
end

function Compiler:loop_for(s, what)
  local loop = self.fn.loop
  if not loop then
    if self.fn.iife then
      self:error(format(
        "'%s' can't be used here, as the expression it's in is compiled to a function; assign the expression to a variable first",
        what), s)
    end
    self:error(format("'%s' outside of a loop", what), s)
  end
  return loop
end

function Compiler:stmt_Break(s, wrap)
  self:loop_for(s, 'break')
  self.E:stmt(s.line)
  self.E:w(wrap and 'do break end' or 'break')
end

function Compiler:stmt_Continue(s)
  local loop = self:loop_for(s, 'continue')
  self.E:stmt(s.line)
  self.E:w('goto ' .. loop.label)
end

function Compiler:stmt_Local(s)
  local E = self.E
  local names = {}
  for i, n in ipairs(s.names) do
    self:check_name(n.v, n)
    names[i] = n.v
  end
  E:stmt(s.line)
  E:w('local ' .. concat(names, ', '))
  if s.values then
    self:check_extra_values(#names, s.values)
    E:w(' = ')
    self:expr_list(s.values)
  end
  for _, n in ipairs(s.names) do
    self:declare(n.v, n)
  end
end

function Compiler:stmt_With(s) self:lower_with(s, DISCARD) end
function Compiler:stmt_For(s) self:loop(s) end
function Compiler:stmt_ForIn(s) self:loop(s) end
function Compiler:stmt_While(s) self:loop(s) end

-- `x = v for v in *t` declares x before the loop, where it can be used, as an if
-- modifier does.
function Compiler:declare_modifier_targets(s)
  if not s.modifier then return end
  local stmt = s.body[1]
  -- a filter wraps the statement in an if
  if stmt.k == 'If' and not stmt.decorator then stmt = stmt.bodies[1][1] end
  if stmt.k ~= 'Assign' then return end
  local fresh, seen = {}, {}
  for _, t in ipairs(stmt.targets) do
    if t.k == 'Name' and self.scope:is_fresh(t.v) and not seen[t.v] then
      self:check_name(t.v, t)
      fresh[#fresh + 1] = t.v
      seen[t.v] = true
    end
  end
  if #fresh > 0 then
    self.E:w('local ' .. concat(fresh, ', ') .. '; ')
    self:declare_all(fresh, stmt.targets, s)
  end
end

-- Assigned names in a class body are locals of the class body, declared up front
-- so that every method sees them. Returns the names, and the first target node of
-- each by name.
local function class_locals(body, scope)
  local names, seen = {}, {}
  local function add(t)
    if t.k == 'Name' and not seen[t.v] and scope:is_fresh(t.v) then
      names[#names + 1] = t.v
      seen[t.v] = t
    elseif t.k == 'Pattern' then
      for _, entry in ipairs(t.entries) do add(entry.target) end
    end
  end
  for _, item in ipairs(body) do
    if item.k == 'Assign' then
      for _, t in ipairs(item.targets) do add(t) end
    end
  end
  return names, seen
end

-- The name a member's key gives, when it's a name or a plain string.
local function key_name(key)
  if type(key) == 'string' then return key end
  if key.k == 'String' and #key.parts == 1 and type(key.parts[1]) == 'string' then
    return key.parts[1]
  end
end

local function is_fallback(name)
  return name == '__index' or name == '__newindex'
end

-- The name of an entry in a class's `meta`, when it's keyed by a name or a string.
local function meta_name(entry)
  if entry.k == 'named' then return entry.key end
  if entry.k == 'expr' then return key_name(entry.key) end
end

-- Checks a class's `meta`, returning whether it has fallbacks.
function Compiler:check_meta(item)
  local given, fallbacks = {}, false
  for _, entry in ipairs(item.entries) do
    local name = meta_name(entry)
    if not name then
      self:error("'meta' takes metamethods by name, as in 'meta {__tostring: => ...}'", entry)
    end
    if not (is_metamethod[name] or is_fallback(name)) then
      self:error(format("'%s' isn't one of Lua's metamethods", name), entry, #name)
    end
    if given[name] then
      self:error(format("'%s' is given twice in 'meta'", name), entry, #name)
    end
    given[name] = true
    fallbacks = fallbacks or is_fallback(name)
  end
  return fallbacks
end

-- Writes a member of the class being compiled, keyed by a name or an expression.
function Compiler:class_member(line, key, value)
  local E, cls = self.E, self.cls
  local c, b, p = cls.c, cls.b, cls.p
  E:stmt(line)
  local is_new = key == 'new'
  if is_new then
    E:w(c .. '.__init = ')
  elseif type(key) == 'string' then
    E:w(p and format('rawset(%s, %q, ', b, key) or (b .. field(key) .. ' = '))
  else
    E:w(p and ('rawset(' .. b .. ', ') or (b .. '['))
    self:expr(key)
    E:w(p and ', ' or '] = ')
  end
  cls.method = key
  if value.k == 'Func' then
    -- constructors return nothing
    self:func(value, is_new)
  else
    self:expr(value)
  end
  cls.method = nil
  if p and not is_new then E:w(')') end
end

-- Classes are laid out exactly as MoonScript lays them out, so that the two can
-- extend each other. Unlike MoonScript, the body runs top to bottom, which keeps
-- the lines aligned; since the base may then already have a parent with a
-- __newindex, members are added with rawset.
--
-- Classes with a parent, properties, fallbacks or metamethods use the runtime
-- support in CLASS_SUPPORT, which extends that layout.
function Compiler:stmt_Class(s)
  local E = self.E
  local name = s.name
  self:check_name(name, s.name_tok)
  local c, b = self:tmp('class'), self:tmp('base')
  local p = s.parent and self:tmp('parent')

  -- own: whether the class has properties or fallbacks of its own, which make it
  -- dispatch even without a parent that does
  local own, has_properties, support = false, false, p ~= nil
  local meta_line
  for _, item in ipairs(s.body) do
    if item.k == 'accessor' then
      own, has_properties = true, true
    elseif item.k == 'meta' then
      if meta_line then
        self:error(format("'meta' is already given on line %d of this class", meta_line), item, 4)
      end
      meta_line = item.line
      own = self:check_meta(item) or own
      support = support or #item.entries > 0
    elseif item.k == 'prop' then
      local kn = key_name(item.key)
      if is_metamethod[kn] or is_fallback(kn) then
        self:error(format("'%s' is a metamethod; write 'meta {%s: ...}'", kn, kn), item, #kn)
      end
    end
  end
  support = support or own
  local props = has_properties and self:tmp('props')

  E:stmt(s.line)
  if self.scope:is_fresh(name) then
    E:w('local ' .. name .. '; ')
    self.scope:declare(name, s.line)
  end
  -- the class code calls these, which may be locals
  self:uses('setmetatable')
  self:uses('rawget')
  self:uses('rawset')
  E:w(format('do local %s; local %s = {}; %s.__index = %s', c, b, b, b))
  if p then
    E:w('; local ' .. p .. ' = ')
    self:expr(s.parent)
  end

  self:push_scope()
  local locals, local_nodes = class_locals(s.body, self.scope)
  if #locals > 0 then
    E:w('; local ' .. concat(locals, ', '))
    for _, name in ipairs(locals) do self:declare(name, local_nodes[name]) end
  end

  local init = p and format('function(self, ...) return %s.__parent.__init(self, ...) end', c)
    or 'function() end'
  local index = p and format(
    'function(cls, name) local val = rawget(%s, name); if val == nil then local parent = rawget(cls, "__parent"); if parent then return parent[name] end else return val end end',
    b) or b
  E:w(format(
    '; %s = setmetatable({__init = %s, __base = %s, __name = %q%s}, {__index = %s, __call = function(cls, ...) local self = setmetatable({}, %s); cls.__init(self, ...); return self end}); %s.__class = %s',
    c, init, b, name, p and (', __parent = ' .. p) or '', index, b, b, c))
  if p then
    E:w(format('; setmetatable(%s, %s.__base)', b, p))
  end
  if support then
    self.needs_class_support = true
    E:w('; ' .. (props and ('local ' .. props .. ' = ') or '') ..
      format('__hs_setup(%s%s)', c, own and ', true' or ''))
  end
  E:w('; local self = ' .. c)
  self.scope:declare('self', s.line)

  local saved_cls = self.cls
  self.cls = { c = c, b = b, p = p }

  -- the lines of the properties, of their accessors (by 'get name' and 'set name'),
  -- of the members and of the class variables, by name
  local properties, accessors, members, classvars = {}, {}, {}, {}

  for _, item in ipairs(s.body) do
    if item.k == 'prop' then
      local kn = key_name(item.key)
      if kn then
        if properties[kn] then
          self:error(format("'%s' is already defined as a property on line %d of this class",
            kn, properties[kn]), item, #kn)
        end
        if members[kn] then
          self:error(format("'%s' is already defined on line %d of this class",
            kn, members[kn]), item, #kn)
        end
        members[kn] = item.line
      end
      self:class_member(item.line, item.key, item.value)
    elseif item.k == 'meta' then
      for _, entry in ipairs(item.entries) do
        local name = meta_name(entry)
        -- the fallbacks get other names, as the base's own __index and __newindex
        -- dispatch
        if is_fallback(name) then name = '__hs_' .. string.sub(name, 3) end
        self:class_member(entry.line, name, entry.v)
      end
    elseif item.k == 'accessor' then
      local pname, kind, value = item.name, item.kind, item.value
      if members[pname] then
        self:error(format("'%s' is already defined on line %d of this class", pname,
          members[pname]), item.name_tok, #pname)
      end
      local given = kind .. ' ' .. pname
      if accessors[given] then
        self:error(format("'%s' is already given on line %d of this class", given,
          accessors[given]), item.name_tok, #pname)
      end
      accessors[given] = item.line
      local entry, first = props .. field(pname), not properties[pname]
      properties[pname] = properties[pname] or item.line
      E:stmt(item.line)
      if first then
        -- a new entry, which keeps the other accessor of an inherited property
        local other = kind == 'get' and 'set' or 'get'
        E:w(format('%s = {%s = %s and %s.%s, %s = ', entry, other, entry, entry, other, kind))
      else
        E:w(entry .. '.' .. kind .. ' = ')
      end
      self.cls.method, self.cls.accessor = pname, kind
      if value.k == 'Func' then
        -- like constructors, setters return nothing
        self:func(value, kind == 'set')
      else
        self:expr(value)
      end
      self.cls.method, self.cls.accessor = nil, nil
      if first then E:w('}') end
    elseif item.k == 'classvar' then
      if classvars[item.key] then
        self:error(format("'@%s' is already defined on line %d of this class",
          item.key, classvars[item.key]), item, #item.key + 1)
      end
      classvars[item.key] = item.line
      E:stmt(item.line)
      E:w(c .. field(item.key) .. ' = ')
      self.cls.method, self.cls.static = item.key, true
      self:expr(item.value)
      self.cls.method, self.cls.static = nil, nil
    else
      self:stmt(item)
    end
  end

  self.cls = saved_cls
  self:pop_scope()
  if p then
    E:w(format(' if %s.__inherited then %s.__inherited(%s, %s) end', p, p, p, c))
  end
  if support then
    E:w(format(' __hs_hook(%s)', c))
  end
  E:sp()
  E:w(name .. ' = ' .. c .. ' end')
end

-- Expressions

function Compiler:expr(e, min)
  self.E:at(e.line)
  local handler = expr_handlers[e.k]
  if handler then
    return handler(self, e, min or 0)
  end
  if value_blocks[e.k] then
    return self:iife(e)
  end
  self:error('unexpected ' .. e.k, e)
end

function Compiler:expr_list(list)
  for i, e in ipairs(list) do
    if i > 1 then self.E:w(', ') end
    self:expr(e)
  end
end

-- An expression used as the receiver of a call, index or field access.
function Compiler:prefix(e)
  if prefix_kinds[e.k] then
    return self:expr(e)
  end
  self.E:at(e.line)
  self.E:w('(')
  self:expr(e)
  self.E:w(')')
end

function Compiler:e_Nil() self.E:w('nil') end
function Compiler:e_True() self.E:w('true') end
function Compiler:e_False() self.E:w('false') end
function Compiler:e_Number(e) self.E:w(e.v) end
function Compiler:e_Raw(e) self.E:w(e.code) end

function Compiler:e_Vararg(e)
  if not self.fn.vararg then
    self:error("'...' can only be used in a function taking '...'", e)
  end
  self.E:w('...')
end

function Compiler:e_Name(e)
  self:check_name(e.v, e)
  local decl = self.scope:lookup(e.v)
  if decl then decl.used = true end
  self.E:w(e.v)
end

function Compiler:e_Self(e)
  self:need_self(e)
  self.E:w('self')
end

function Compiler:e_SelfField(e)
  self:need_self(e)
  self.E:w('self' .. field(e.name))
end

function Compiler:e_ClassRef(e)
  self:need_self(e)
  self.E:w('self.__class')
end

function Compiler:e_ClassField(e)
  self:need_self(e)
  self.E:w('self.__class' .. field(e.name))
end

function Compiler:e_WithField(e)
  self.E:w(self:with_var(e) .. field(e.name))
end

function Compiler:e_WithCall(e)
  self:invoke(raw(self:with_var(e)), e.name, e.args)
end

function Compiler:e_Super(e)
  self.E:w(self:super_cls(e).c .. '.__parent')
end

function Compiler:e_Field(e)
  self:prefix(e.obj)
  self.E:w(field(e.name))
end

function Compiler:e_Index(e)
  self:prefix(e.obj)
  self.E:w('[')
  self:expr(e.key)
  self.E:w(']')
end

-- Whether a receiver guarded by '?' can be read again rather than kept in a
-- temporary: a name, or fields and simple indexes of one.
local function is_guard_path(e)
  local k = e.k
  if k == 'Name' or k == 'Self' or k == 'SelfField' or k == 'ClassField'
    or k == 'WithField' or k == 'Raw' then
    return true
  end
  if k == 'Field' then return is_guard_path(e.obj) end
  if k == 'Index' then return is_simple(e.key) and is_guard_path(e.obj) end
  return false
end

-- The node of a '?' chain that's built directly on `guard`.
local function built_on(e, guard)
  local n = e
  while n do
    if n.obj == guard or n.fn == guard then return n end
    n = n.obj or n.fn
  end
end

-- Compiles the parts of a '?' chain with temporaries: each guard into a local
-- that's checked, and the chain built on the last of them. `last` writes the
-- chain, given the node to compile. Returns the temporaries, each of which opens an
-- 'if' that the caller closes.
function Compiler:safe_steps(e, last)
  local E = self.E
  local tmps = {}
  local prev, prev_tmp
  for i, guard in ipairs(e.guards) do
    local tmp = self:tmp('safe')
    tmps[i] = tmp
    E:w((i == 1 and 'local ' or ' local ') .. tmp .. ' = ')
    self:with_receiver(guard, prev, prev_tmp)
    E:w('; if ' .. tmp .. ' then ')
    prev, prev_tmp = guard, tmp
  end
  self:with_receiver(e.e, prev, prev_tmp, last)
  return tmps
end

-- Compiles `n` with the node built on `guard`, if any, reading `tmp` instead.
function Compiler:with_receiver(n, guard, tmp, write)
  write = write or function(node) self:expr(node) end
  local on = guard and built_on(n, guard)
  if not on then return write(n) end
  local field = on.obj == guard and 'obj' or 'fn'
  on[field] = raw(tmp)
  write(n)
  on[field] = guard
end

-- `a?.b` gives a when a is nil or false, and a.b otherwise, as `a and a.b` does.
function Compiler:e_Safe(e, min)
  local E = self.E
  local paths = true
  for _, guard in ipairs(e.guards) do
    if not is_guard_path(guard) then paths = false end
  end

  if paths then
    local paren = precedence['and'] < min
    if paren then E:w('(') end
    for _, guard in ipairs(e.guards) do
      self:expr(guard, precedence['and'] + 1)
      E:w(' and ')
    end
    self:expr(e.e, precedence['and'] + 1)
    if paren then E:w(')') end
    return
  end

  -- otherwise the receivers are evaluated once, in a function called in place
  local vararg = self.fn.vararg
  E:w(vararg and '(function(...) ' or '(function() ')
  local tmps = self:safe_steps(e, function(node)
    E:w('return ')
    self:expr(node)
  end)
  -- a guard that doesn't hold is what the chain gives
  for i = #tmps, 1, -1 do
    E:w(' else return ' .. tmps[i] .. ' end')
  end
  E:w(vararg and ' end)(...)' or ' end)()')
end

-- A '?' chain ending in a call, as a statement: the call is made only when the
-- guards hold.
function Compiler:safe_stmt(e, line)
  local E = self.E
  E:stmt(line)
  E:w('do ')
  local tmps = self:safe_steps(e)
  E:w(string.rep(' end', #tmps) .. ' end')
end

function Compiler:e_Slice(e)
  self:error("slices can only be used in loops, as in 'for x in *t[2,]'", e)
end

function Compiler:e_Paren(e)
  self.E:w('(')
  self:expr(e.e)
  self.E:w(')')
end

function Compiler:args(args, first)
  local E = self.E
  E:w('(')
  if first then
    E:w(first)
    if #args > 0 then E:w(', ') end
  end
  self:expr_list(args)
  E:w(')')
end

-- obj:name(args), also when name is a Lua keyword.
function Compiler:invoke(obj, name, args)
  local E = self.E
  if valid_name(name) then
    self:prefix(obj)
    E:w(':' .. name)
    self:args(args)
  elseif obj.k == 'Name' or obj.k == 'Self' or (obj.k == 'Raw' and match(obj.code, '^[%a_][%w_]*$')) then
    self:expr(obj)
    E:w(field(name))
    E:w('(')
    self:expr(obj)
    if #args > 0 then E:w(', ') end
    self:expr_list(args)
    E:w(')')
  else
    -- the receiver can't be evaluated twice
    self.needs_invoke = true
    E:w('__hs_invoke(')
    self:expr(obj)
    E:w(', ' .. format('%q', name))
    if #args > 0 then E:w(', ') end
    self:expr_list(args)
    E:w(')')
  end
end

function Compiler:e_Call(e)
  local fn = e.fn
  local E = self.E
  if fn.k == 'SelfField' then
    -- @m(...) is a method call on self
    self:need_self(fn)
    self:invoke(raw('self'), fn.name, e.args)
  elseif fn.k == 'ClassField' then
    self:need_self(fn)
    self:invoke(raw('self.__class'), fn.name, e.args)
  elseif fn.k == 'Super' then
    -- the parent's version of the current method: a method of its base, or with
    -- `@name:` a function of the parent class itself
    local cls = self:super_cls(fn, true)
    local method = cls.method
    self:need_self(fn)
    if cls.accessor then
      -- in an accessor, the parent's accessor of the same kind
      E:w(cls.c .. '.__parent.__base.__properties' .. field(method) .. '.' .. cls.accessor)
    elseif method == 'new' and not cls.static then
      E:w(cls.c .. '.__parent.__init')
    else
      E:w(cls.c .. (cls.static and '.__parent' or '.__parent.__base'))
      if type(method) == 'string' then
        E:w(field(method))
      else
        -- a key given as an expression is evaluated again, as MoonScript does
        E:w('[')
        self:expr(method)
        E:w(']')
      end
    end
    self:args(e.args, 'self')
  else
    self:prefix(fn)
    self:args(e.args)
  end
end

function Compiler:e_MethodCall(e)
  if e.obj.k == 'Super' then
    local cls = self:super_cls(e.obj)
    self:need_self(e.obj)
    self.E:w(cls.c .. '.__parent' .. field(e.name))
    return self:args(e.args, 'self')
  end
  self:invoke(e.obj, e.name, e.args)
end

function Compiler:e_Unop(e, min)
  local E = self.E
  local paren = UNARY < min
  if paren then E:w('(') end
  if e.op == 'not' then
    E:w('not ')
  elseif e.op == '-' and e.e.k == 'Unop' and e.e.op == '-' then
    E:w('- ') -- '--' would start a comment
  else
    E:w(e.op)
  end
  self:expr(e.e, UNARY)
  if paren then E:w(')') end
end

function Compiler:e_Binop(e, min)
  local E = self.E
  local op = e.op == '!=' and '~=' or e.op
  local p = precedence[op]
  local paren = p < min
  if paren then E:w('(') end
  local lmin, rmin = p, p + 1
  if op == '..' or op == '^' then
    lmin, rmin = p + 1, p
  end
  self:expr(e.l, lmin)
  E:w(' ' .. op .. ' ')
  self:expr(e.r, rmin)
  if paren then E:w(')') end
end

function Compiler:e_String(e, min)
  local E = self.E
  local parts, q = e.parts, e.q
  if q == '[' then return E:w(parts[1]) end
  if #parts == 0 then return E:w(q .. q) end
  if #parts == 1 and type(parts[1]) == 'string' then
    return E:w(q .. parts[1] .. q)
  end

  local paren = #parts > 1 and precedence['..'] < min
  if paren then E:w('(') end
  for i, part in ipairs(parts) do
    if i > 1 then E:w(' .. ') end
    if type(part) == 'string' then
      E:w(q .. part .. q)
    else
      self:uses('tostring')
      E:w('tostring(')
      self:expr(part)
      E:w(')')
    end
  end
  if paren then E:w(')') end
end

function Compiler:e_Table(e)
  local E = self.E
  E:w('{')
  for i, entry in ipairs(e.entries) do
    if i > 1 then E:w(', ') end
    E:at(entry.line)
    if entry.k == 'pos' then
      self:expr(entry.v)
    elseif entry.k == 'named' then
      E:w(key(entry.key) .. ' = ')
      self:expr(entry.v)
    else
      E:w('[')
      self:expr(entry.key)
      E:w('] = ')
      self:expr(entry.v)
    end
  end
  E:w('}')
end

function Compiler:e_Func(e)
  self:func(e)
end

-- The names a pattern declares, added to the set `out`.
local function pattern_names(pattern, out)
  for _, entry in ipairs(pattern.entries) do
    local t = entry.target
    if t.k == 'Name' then
      out[t.v] = true
    elseif t.k == 'Pattern' then
      pattern_names(t, out)
    end
  end
  return out
end

-- Rejects a default that uses a later parameter, which isn't set yet when it runs.
-- A function in the default runs later, when it is.
function Compiler:check_defaults(params)
  for i, p in ipairs(params) do
    if p.default then
      local later = {}
      for j = i + 1, #params do
        local q = params[j]
        if q.name then later[q.name] = true end
        if q.pattern then pattern_names(q.pattern, later) end
      end
      if references(p.default, later, true) then
        self:error("this default uses a later parameter, which isn't set yet when it runs; parameters are handled in the order they're written", p.default)
      end
    end
  end
end

-- Emits a function. Parameters are handled in the order they're written: defaults,
-- then destructuring.
function Compiler:func(e, no_return)
  local E = self.E
  local names = {}
  local vararg = false
  if e.fat then names[1] = 'self' end
  for _, p in ipairs(e.params) do
    if p.vararg then
      vararg = true
      names[#names + 1] = '...'
    elseif p.pattern then
      p.lua_name = self:tmp('arg')
      names[#names + 1] = p.lua_name
    else
      names[#names + 1] = p.name
    end
  end

  E:w('function(' .. concat(names, ', ') .. ')')
  local saved_fn = self.fn
  self.fn = { vararg = vararg }
  self:push_scope()
  if e.fat then self.scope:declare('self', e.line) end
  for _, p in ipairs(e.params) do
    if p.name then self:bind(p.name, p.tok, 'parameter') end
  end

  self:check_defaults(e.params)
  for _, p in ipairs(e.params) do
    local name = p.name or p.lua_name
    if p.default then
      E:stmt()
      E:w('if ' .. name .. ' == nil then ' .. name .. ' = ')
      self:expr(p.default)
      E:w(' end')
    end
    if p.pattern then
      self:bind_pattern(p.pattern, raw(p.lua_name), 'parameter')
    end
  end

  self:block(e.body, not no_return and IMPLICIT_RETURN or nil)
  self:pop_scope()
  self.fn = saved_fn
  E:sp()
  E:w('end')
end

for name, method in pairs(Compiler) do
  local kind = match(name, '^stmt_(%u%w*)$')
  if kind then stmt_handlers[kind] = method end
  kind = match(name, '^e_(%u%w*)$')
  if kind then expr_handlers[kind] = method end
end

-- Compiles the statements of a file to Lua. Returns the Lua, and the warnings, a
-- list of { line, col, len, message } sorted by position.
local function compile(stmts, source)
  local c = new(source)
  c.fn = { vararg = true }
  c.scope = Scope.new(nil)
  c:block(stmts, FILE_RETURN)
  c:check_unused(c.scope)
  local lua = c.E:result()
  if c.needs_invoke then
    lua = 'local function __hs_invoke(o, k, ...) return o[k](o, ...) end ' .. lua
  end
  if c.needs_class_support then
    lua = CLASS_SUPPORT .. lua
  end
  table.sort(c.warnings, function(a, b)
    return a.line < b.line or (a.line == b.line and a.col < b.col)
  end)
  return lua, c.warnings
end

return {
  compile = compile,
}
