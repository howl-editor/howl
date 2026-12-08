-- Copyright 2026 Nils Nordman
-- License: MIT (see LICENSE.md at the top-level directory of the distribution)

-- The howlscript command, which bin/howlscript runs. main() takes the streams to
-- use, so that the specs can run it.

local howlscript = require('howlscript')
local linter = require('howlscript.linter')
local targets = require('howlscript.targets')

local format, match, sub, gmatch = string.format, string.match, string.sub, string.gmatch
local unpack = table.unpack or unpack -- LuaJIT has only the global

local USAGE = [[
Usage: howlscript <command> [<arg>]...
       howlscript <file> [<arg>]...

Commands:
  compile  compile Howlscript to Lua
  lint     report the names worth a second look
  run      run Howlscript
  help     show the help for a command

A file instead of a command runs it, as 'howlscript run <file>' does, so a script
starting with '#!/usr/bin/env howlscript' can be run directly. 'howlscript help
<command>' shows a command's options, and 'howlscript --version' the version.
]]

local HELP = {
  compile = [[
Usage: howlscript compile [-p] [-o <file>] [-t <lua>] [-e <code>] [<file>|-]...

Compiles each Howlscript file to Lua, writing file.lua next to file.howl. Code given
with -e, and stdin ('-', or no inputs at all), are printed. Each statement of the
Lua starts on the line it starts on in the Howlscript. The Lua is for the Lua
running the compiler, unless -t names another. Exits with 1 if an input doesn't
compile.

  -p, --print          print the Lua instead of writing files
  -o, --output <file>  write the Lua to <file>, for a single input
  -t, --target <lua>   compile for <lua>: luajit (any LuaJIT 2.1), luajit-2026
                       (built since July 2026), 5.2, 5.3, 5.4, 5.5, or portable
                       for Lua that loads on all of them
  -e, --eval <code>    compile <code>
  -h, --help           show this help
]],

  lint = [[
Usage: howlscript lint [options] (<file>|-e <code>|-)...

Reports the names worth a second look in each input: a local that nothing reads,
and a name that no local declares and no known global provides, which is how a name
assigned in a block and read after it shows up. Each warning is one line,
'file:line:col: message'. Exits with 1 if an input doesn't compile or has warnings.

  -e, --eval <code>     lint <code>
  -g, --globals <list>  comma-separated names that are globals rather than mistakes
      --preset <list>   comma-separated sets of known globals to take, exactly:
                        'lua' (the Lua globals) if none given; 'busted' covers the
                        globals specs run with, so name both as lua,busted
  -h, --help            show this help
]],

  run = [[
Usage: howlscript run (<file>|-e <code>|-) [<arg>]...

Runs a Howlscript file, code given with -e, or stdin ('-'), which can require .howl
modules. The arguments are in arg, with the file in arg[0], as for the lua command,
and are passed as ... .

  -e, --eval <code>  run <code>
  -h, --help         show this help
]],
}

local function read_file(path)
  local fh, err = io.open(path, 'rb')
  if not fh then return nil, err end
  local text = fh:read('*a')
  fh:close()
  return text
end

local function write_file(path, text)
  local fh, err = io.open(path, 'wb')
  if not fh then return nil, err end
  fh:write(text)
  fh:close()
  return true
end

-- The path of the Lua for a Howlscript file: file.lua for file.howl
local function lua_path(path)
  return (match(path, '^(.*)%.howl$') or path) .. '.lua'
end

local function failed(io_, message)
  io_.err:write('howlscript: ', message, '\n')
  return 1
end

local function compile(args, io_)
  local inputs, print_lua, output, target = {}, false, nil, nil
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == '-h' or a == '--help' then
      io_.out:write(HELP.compile)
      return 0
    elseif a == '-p' or a == '--print' then
      print_lua = true
    elseif a == '-o' or a == '--output' or a == '-t' or a == '--target' or a == '-e' or a == '--eval' then
      i = i + 1
      if not args[i] then return failed(io_, a .. ' needs an argument') end
      if a == '-o' or a == '--output' then
        output = args[i]
      elseif a == '-t' or a == '--target' then
        target = args[i]
        if not targets[target] then
          return failed(io_, format("unknown target '%s' (luajit, luajit-2026, 5.2, 5.3, 5.4, 5.5 or portable)", target))
        end
      else
        inputs[#inputs + 1] = { name = '(eval)', code = args[i] }
      end
    elseif a == '-' then
      inputs[#inputs + 1] = { name = '(stdin)', stdin = true }
    elseif sub(a, 1, 1) == '-' then
      return failed(io_, format("unknown option '%s' for compile", a))
    else
      inputs[#inputs + 1] = { name = a, path = a }
    end
    i = i + 1
  end
  if #inputs == 0 then inputs[1] = { name = '(stdin)', stdin = true } end
  if output and #inputs > 1 then return failed(io_, '-o takes a single input') end

  local printed = 0
  for _, input in ipairs(inputs) do
    if not (input.path or output) then printed = printed + 1 end
  end
  if print_lua and not output then printed = #inputs end

  local status = 0
  for _, input in ipairs(inputs) do
    local code, err = input.code, nil
    if input.stdin then
      code = io_.stdin:read('*a')
    elseif input.path then
      code, err = read_file(input.path)
    end
    local lua
    if code then
      local chunkname = input.path and '@' .. input.path or '=' .. input.name
      lua, err = howlscript.to_lua(code, { chunkname = chunkname, target = target })
    else
      err = 'howlscript: ' .. err
    end
    if lua then
      if sub(lua, -1) ~= '\n' then lua = lua .. '\n' end
      if output or (input.path and not print_lua) then
        local ok, write_err = write_file(output or lua_path(input.path), lua)
        if not ok then status = failed(io_, write_err) end
      else
        -- with several printed, each is named in a comment line before it
        if printed > 1 then io_.out:write('-- ', input.name, '\n') end
        io_.out:write(lua)
      end
    else
      io_.err:write(err, '\n')
      status = 1
    end
  end
  return status
end

local function run(args, io_)
  local first = args[1]
  if first == '-h' or first == '--help' then
    io_.out:write(HELP.run)
    return 0
  end
  if not first then return failed(io_, 'run needs a file, -e <code> or -') end

  local code, chunkname, err
  local rest = 2
  if first == '-e' or first == '--eval' then
    code, chunkname, rest = args[2], '=(eval)', 3
    if not code then return failed(io_, first .. ' needs an argument') end
  elseif first == '-' then
    code, chunkname = io_.stdin:read('*a'), '=(stdin)'
  elseif sub(first, 1, 1) == '-' then
    return failed(io_, format("unknown option '%s' for run", first))
  else
    code, err = read_file(first)
    if not code then return failed(io_, err) end
    chunkname = '@' .. first
  end

  local f
  f, err = howlscript.loadstring(code, chunkname)
  if not f then
    io_.err:write(err, '\n')
    return 1
  end

  local script_args = { [0] = rest == 3 and '-e' or first }
  for j = rest, #args do script_args[#script_args + 1] = args[j] end
  _G.arg = script_args
  howlscript.insert_loader()
  local ok, run_err = xpcall(function()
    return f(unpack(script_args, 1, #script_args))
  end, debug.traceback)
  if not ok then return failed(io_, tostring(run_err)) end
  return 0
end

-- Splits a comma-separated list of names, dropping the spaces around them.
local function names_of(text, into)
  for name in gmatch(text, '[^,]+') do
    into[#into + 1] = match(name, '^%s*(.-)%s*$')
  end
  return into
end

local function lint(args, io_)
  -- presets stays nil until --preset is given, so that 'lua' is only the default
  -- when no preset is named, matching howlscript.lint's opts.presets
  local inputs, presets, globals = {}, nil, {}
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == '-h' or a == '--help' then
      io_.out:write(HELP.lint)
      return 0
    elseif a == '--preset' or a == '-g' or a == '--globals' then
      i = i + 1
      if not args[i] then return failed(io_, a .. ' needs an argument') end
      if a == '--preset' then
        if not presets then presets = {} end
        names_of(args[i], presets)
      else
        names_of(args[i], globals)
      end
    elseif a == '-e' or a == '--eval' then
      i = i + 1
      if not args[i] then return failed(io_, a .. ' needs an argument') end
      inputs[#inputs + 1] = { name = '(eval)', code = args[i] }
    elseif a == '-' then
      inputs[#inputs + 1] = { name = '(stdin)', stdin = true }
    elseif sub(a, 1, 1) == '-' then
      return failed(io_, format("unknown option '%s' for lint", a))
    else
      inputs[#inputs + 1] = { name = a, path = a }
    end
    i = i + 1
  end
  if #inputs == 0 then return failed(io_, 'lint needs a file, -e <code> or -') end
  presets = presets or { 'lua' }
  for _, name in ipairs(presets) do
    if not linter.presets[name] then
      return failed(io_, format("unknown globals preset '%s' (lua, busted)", name))
    end
  end

  local status = 0
  for _, input in ipairs(inputs) do
    local code, err = input.code, nil
    if input.stdin then
      code = io_.stdin:read('*a')
    elseif input.path then
      code, err = read_file(input.path)
    end
    if code then
      local chunkname = input.path and '@' .. input.path or '=' .. input.name
      local warnings, compile_err = howlscript.lint(code,
        { chunkname = chunkname, presets = presets, globals = globals })
      if not warnings then
        io_.err:write(compile_err, '\n')
        status = 1
      else
        for _, w in ipairs(warnings) do
          io_.out:write(format('%s:%d:%d: %s\n', input.name, w.line, w.col, w.message))
          status = 1
        end
      end
    else
      io_.err:write('howlscript: ', err, '\n')
      status = 1
    end
  end
  return status
end

local commands = { compile = compile, lint = lint, run = run }

-- Runs the command given by args (as in Lua's arg, from index 1), reading and
-- writing the given streams, which default to io's. Returns the exit status.
local function main(args, stdin, stdout, stderr)
  local io_ = { stdin = stdin or io.stdin, out = stdout or io.stdout, err = stderr or io.stderr }
  local name = args[1]
  local rest = {}
  for i = 2, #args do rest[#rest + 1] = args[i] end

  if name == nil then
    io_.err:write(USAGE)
    return 1
  elseif name == '-h' or name == '--help' or (name == 'help' and not rest[1]) then
    io_.out:write(USAGE)
    return 0
  elseif name == '-v' or name == '--version' then
    io_.out:write('howlscript ', howlscript.version, '\n')
    return 0
  elseif name == 'help' then
    if not HELP[rest[1]] then return failed(io_, format("no command '%s'", rest[1])) end
    io_.out:write(HELP[rest[1]])
    return 0
  end

  local command = commands[name]
  if command then return command(rest, io_) end
  -- an existing file runs, as `lua file.lua` does, so that a script can start with
  -- #!/usr/bin/env howlscript; commands win over files of the same name
  local fh = sub(name, 1, 1) ~= '-' and io.open(name, 'rb')
  if fh then
    fh:close()
    return run(args, io_)
  end
  io_.err:write(format("howlscript: no command '%s'\n\n", name), USAGE)
  return 1
end

return {
  main = main,
}
