-- watch_selftest.lua (27 Nov 2026, verve-47's positive control for the 0.16.9 watch fix). Desk only, no AC needed.
-- Runs the REAL lib/watch.lua against stubs of ac.*, os.clock, lib.drivers, lib.racecraft, lib.recovery.
-- Usage (from the repo root that holds lib/watch.lua):   luajit watch_selftest.lua [path/to/watch.lua] [expect=fixed|bug]
--   expect=fixed (dev-0169): W1 flags; W2, W3, W4 do not; W5 starts fresh.
--   expect=bug   (5a27c33):  W1 flags AND W2 flags (the false positive at the flag) - the test has teeth.
-- EXPECTED OUTPUT (verified in LuaJIT by verve-47, 27 Nov 2026):
--   fixed watch.lua (dev-0169, blob md5 d81a753a), expect=fixed:  W1 got 1, W2 got 0, W3 got 0, W4 got 0, W5 got 1->0  -> WATCH SELFTEST PASS
--   released watch.lua (v0.16.8 5a27c33, md5 246fda98), expect=bug:  W1 got 1, W2 got 1  -> WATCH SELFTEST PASS (the bug reproduces)
--   released watch.lua, expect=fixed (negative control): FAIL 4 of 5 (W2, W3, W4 flag; W5 stays 1->1)
local path   = arg[1] or 'lib/watch.lua'
local expect = (arg[2] or 'expect=fixed'):gsub('^expect=', '')

local T = 0                                   -- the stubbed clock
os.clock = function() return T end
local cars, parked, last = {}, {}, {}
ac = {
  getSim = function() return { carsCount = #cars + 1 } end,   -- cars[0..n-1]
  getCar = function(i) return cars[i] end,
  log    = function() end,
}
package.preload['lib.drivers']   = function() return { appliedLevel = function() return nil end } end
package.preload['lib.racecraft'] = function() return { last = last } end
package.preload['lib.recovery']  = function() return { isParked = function(i) return parked[i] == true end } end

local function load_watch()
  package.loaded['lib.watch'] = nil
  local W = dofile(path); W.reset(); return W
end
local function car(o) local c = { isAIControlled = true, aiLevel = -1, aiAggression = 0.188 }; for k, v in pairs(o or {}) do c[k] = v end; return c end
local function run(W, seconds) for _ = 1, math.floor(seconds / 0.1) do T = T + 0.1; W.update(0.1) end end

local results, fails = {}, 0
local function check(name, got, want)
  local ok = (got == want); if not ok then fails = fails + 1 end
  results[#results + 1] = string.format('%-4s %-56s got %s want %s  %s', name, '', tostring(got), tostring(want), ok and 'PASS' or 'FAIL')
end
local function setup(c) T = 0; cars = {}; parked = {}; for k in pairs(last) do last[k] = nil end; cars[0] = c; last[0] = { aggr = 0.098 } end

-- W1: a running AI car, aiAggression 0.188 v want 0.098, > 30 samples -> FLAGGED
setup(car()); local W = load_watch(); run(W, 12)
check('W1', W.conflicts.aggr, 1)
-- W2: the same car past the flag
setup(car({ isRaceFinished = true })); W = load_watch(); run(W, 12)
check('W2', W.conflicts.aggr, expect == 'bug' and 1 or 0)
if expect ~= 'bug' then
  -- W3: in the pit lane
  setup(car({ isInPitlane = true })); W = load_watch(); run(W, 12)
  check('W3', W.conflicts.aggr, 0)
  -- W4: parked by Recovery
  setup(car()); parked[0] = true; W = load_watch(); run(W, 12)
  check('W4', W.conflicts.aggr, 0)
  -- W5: flagged while running, one frame in the pit lane, back running with a MATCHING value -> no stale verdict
  setup(car()); W = load_watch(); run(W, 12)
  local before = W.conflicts.aggr
  cars[0].isInPitlane = true; run(W, 0.1)
  cars[0].isInPitlane = false; cars[0].aiAggression = 0.098; run(W, 0.1)
  check('W5', tostring(before) .. '->' .. tostring(W.conflicts.aggr), '1->0')
end
print(string.format('watch_selftest  %s  expect=%s', path, expect))
for _, r in ipairs(results) do print('  ' .. r) end
print(fails == 0 and 'WATCH SELFTEST PASS' or ('WATCH SELFTEST FAIL (' .. fails .. ')'))
os.exit(fails == 0 and 0 or 1)
