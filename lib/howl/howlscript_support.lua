-- Copyright 2026 The Howl Developers
-- License: MIT (see LICENSE.md at the top-level directory of the distribution)

-- Loads Howlscript (.howl) files: hooks the global loadfile, so that Howl can load a
-- .howl given as a path (a user's init file, --run), and lets require find them along
-- package.howlpath, which howlscript.insert_loader derives from package.path. The
-- compiler is lib/ext/howlscript, the version Howl carries; bin/update-howlscript
-- updates it from https://github.com/nilnor/howlscript. Unlike MoonScript
-- (moonscript_support.lua) there are no tracebacks to rewrite, as the generated Lua
-- keeps every statement on its source line.

local howlscript = require('howlscript')
local chained_loadfile = loadfile

_G.loadfile = function(filename, mode, env)
  filename = tostring(filename)
  if filename:match('%.howl$') then
    return howlscript.loadfile(filename, env)
  end
  return chained_loadfile(filename, mode, env)
end

-- right after preload; lib/howl/init.lua puts the .bc searcher before it
howlscript.insert_loader()
