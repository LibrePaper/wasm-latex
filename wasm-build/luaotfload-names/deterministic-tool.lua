-- Wrapper around luaotfload-tool.lua (tools/luaotfload-names.mjs): sorts lfs.dir results and
-- pins os.date to SOURCE_DATE_EPOCH so the generated database is byte-reproducible.
-- Run luaotfload-tool with sorted directory listings and a pinned clock.
local epoch = tonumber(os.getenv("SOURCE_DATE_EPOCH") or "0")
local lfs_dir = lfs.dir
lfs.dir = function(path)
  local entries = {}
  for e in lfs_dir(path) do entries[#entries + 1] = e end
  table.sort(entries)
  local i = 0
  return function() i = i + 1; return entries[i] end
end
local os_date = os.date
os.date = function(fmt, t) return os_date("!" .. (fmt or "%c"):gsub("^!", ""), t or epoch) end
local tool = table.remove(arg, 1)
arg[0] = tool
dofile(tool)
