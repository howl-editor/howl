-- Copyright 2026 Nils Nordman
-- License: MIT (see LICENSE.md at the top-level directory of the distribution)

-- The linter: warnings about names, from what the compiler recorded as it resolved
-- them (see compiler.lua's e_Name and need_self, and Scope:declare). It reports a
-- local that nothing reads, and a name that no local declares and no known global
-- provides.
--
-- The compiler stops at the first error, so a file that doesn't compile gets no
-- warnings; the language server keeps the last good parse while editing (see the
-- roadmap in AGENTS.md).
--
-- Only names the file itself decides about are reported. Whether a name is a local
-- or a global is the compiler's business: assigning a name that isn't a visible
-- local declares a local, so a global is only ever read, never assigned, and
-- `_G.x = v` is a field.

if jit then jit.off(true, true) end -- see the note in compiler.lua

local lexer = require('howlscript.lexer')
local parser = require('howlscript.parser')
local compiler = require('howlscript.compiler')
local errors = require('howlscript.errors')
local targets = require('howlscript.targets')

local format = string.format

-- The globals of the Luas Howlscript supports, taken together: a name here is not
-- reported. Generous on purpose, since warning about a real global is noise, while
-- missing one costs nothing. `busted` adds the globals its specs run with.
--
-- A warning's column is in characters, as the compile errors' are shown, rather than
-- in the bytes the compiler counts them in.
local presets = {}

presets.lua = {
  '_G', '_VERSION', 'arg', 'assert', 'collectgarbage', 'coroutine', 'debug',
  'dofile', 'error', 'ffi', 'getfenv', 'getmetatable', 'io', 'ipairs', 'jit',
  'load', 'loadfile', 'loadstring', 'math', 'next', 'os', 'package', 'pcall',
  'pairs', 'print', 'rawequal', 'rawget', 'rawlen', 'rawset', 'require',
  'select', 'setfenv', 'setmetatable', 'string', 'table', 'tonumber', 'tostring',
  'type', 'unpack', 'utf8', 'warn', 'xpcall',
}

presets.busted = {
  'after_all', 'after_each', 'before_all', 'before_each', 'context', 'describe',
  'expose', 'finally', 'it', 'mock', 'need', 'pending', 'setup', 'specify',
  'spy', 'stub', 'teardown', 'verify',
}

-- What the compiler records while it compiles: the declarations as they happen, and
-- the reads that resolve to no local.
local Collector = {}
Collector.__index = Collector

local function new_collector()
  return setmetatable({ decls = {}, reads = {}, ended = {} }, Collector)
end

function Collector:declare(scope, decl)
  decl.scope = scope
  self.decls[#self.decls + 1] = decl
end

-- A read of `name`, which resolved to the local `decl`, or to none. `scope` is where
-- the read is, so that an unknown name can be told apart from one a local of the
-- same function declared and left. `n` is the node, for the position.
function Collector:read(name, decl, scope, n)
  if decl then
    decl.used = true
  else
    self.reads[#self.reads + 1] = { name = name, scope = scope, node = n }
  end
end

function Collector:end_scope(scope, line)
  scope.ended = line
  self.ended[#self.ended + 1] = scope
end

-- The functions a read in `fn` can see the locals of: its own, and the ones its
-- immediately called functions run in, as an IIFE's `fn` carries its `parent`.
local function functions_of(fn)
  local fns, queue = {}, { fn }
  while #queue > 0 do
    local f = table.remove(queue)
    if not fns[f] then
      fns[f] = true
      if f.parent then queue[#queue + 1] = f.parent end
    end
  end
  return fns
end

-- The line a local of `name` was declared on, when one of that name ended in the
-- function `read` is in before it: the case the linter is for, a name assigned in a
-- block and read after it, where the read is of a global. The scope it was declared
-- in has ended, so it is no longer among the read's own, and the scopes that ended
-- are kept to look in.
local function ended_local(usage, read, name)
  local fns = functions_of(read.scope.fn)
  local line, ended
  for _, scope in ipairs(usage.ended) do
    local decl = scope.names[name]
    if decl and fns[scope.fn] and scope.ended <= read.node.line
      and (not ended or scope.ended > ended) then
      line, ended = decl.line, scope.ended
    end
  end
  return line
end

-- The warnings for what `usage` recorded, in the order they come in the source.
-- `known` holds the names that are globals rather than mistakes, and `source` gives
-- the columns in characters rather than the bytes the compiler counts in.
local function warn(usage, known, source)
  local warnings = {}

  local function add(kind, name, line, byte_col, len, message)
    warnings[#warnings + 1] = {
      kind = kind, name = name, line = line, len = len, message = message,
      col = errors.chars_to(errors.source_line(source, line), byte_col),
    }
  end

  for _, decl in ipairs(usage.decls) do
    -- '_' stands for a value nothing uses, as it does for a name no one reads, and
    -- an implicit self (a class body's, or a '=>' method's) is read through '@' and
    -- cannot be named to mark it used, so neither is reported. Nor is a '->'
    -- method's self followed by other parameters, which it names only to take them
    if not decl.used and decl.name ~= '_' and not decl.implicit
      and not decl.leading_self then
      add('unused', decl.name, decl.line, decl.col, #decl.name,
        format("unused %s '%s'", decl.what or 'local', decl.name))
    end
  end

  for _, read in ipairs(usage.reads) do
    local name = read.name
    if not known[name] then
      local message = format("unknown global '%s'", name)
      local decl_line = ended_local(usage, read, name)
      if decl_line then
        message = format("%s; a local of that name was declared on line %d", message, decl_line)
      end
      add('global', name, read.node.line, read.node.col, #name, message)
    end
  end

  table.sort(warnings, function(a, b)
    if a.line ~= b.line then return a.line < b.line end
    return a.col < b.col
  end)
  return warnings
end

-- Lints Howlscript source, returning the warnings, or nil, the formatted compile
-- error and the error itself when the source doesn't compile, as to_lua does.
-- `opts.presets` names the sets of known globals to take, `lua` by default, and
-- `opts.globals` names more. `opts.target` and `opts.chunkname` are to_lua's.
local function lint(source, opts)
  opts = opts or {}
  local target = opts.target and targets[opts.target]
  if opts.target and not target then
    error(format("howlscript: unknown target '%s'", tostring(opts.target)), 2)
  end

  local usage = new_collector()
  local ok, result = xpcall(function()
    compiler.compile(parser.parse(lexer.lex(source, target)), source, target, usage)
    return true
  end, function(err)
    if errors.is_compile_error(err) then return err end
    return debug.traceback(err, 2)
  end)

  if not ok then
    if not errors.is_compile_error(result) then
      error('howlscript: internal compiler error: ' .. tostring(result), 0)
    end
    return nil, errors.format(result, source, opts.chunkname), result
  end

  local known = {}
  for _, name in ipairs(opts.presets or { 'lua' }) do
    local preset = presets[name]
    if not preset then
      error(format("howlscript: unknown globals preset '%s' (lua, busted)", tostring(name)), 2)
    end
    for _, g in ipairs(preset) do known[g] = true end
  end
  for _, name in ipairs(opts.globals or {}) do known[name] = true end

  return warn(usage, known, source)
end

return {
  lint = lint,
  presets = presets,
}
