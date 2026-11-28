local Classes = require('lib.classes')
local Troublespots = require('lib.troublespots')
-- Verve / recovery.lua
-- Un-sticks AI cars that stopped but aren't wrecked: gentle throttle + self-correcting steer
-- toward a point ahead on the racing line. Backwards cars turn around. If a car is recovering
-- but not actually travelling (pinned on a wall, or two cars locked together), it shifts to
-- REVERSE for a randomized burst while turning, then retries forward -- locked pairs desync
-- via per-car randomized backup duration/side/trigger-jitter. Raw input via ac.overrideCarControls.

local R = {}
R.ENABLED = true
R.MODE = 'reposition'     -- (0.16.8) user setting recoveryMode: 'reposition' | 'off' (off = R.NO_REPOSITION, set by Verve.lua); 'drive' only with R.DRIVE_DEV
R.DRIVE_DEV = false       -- (0.16.8) DEV switch, not a user setting: Drive back is hidden (tows 1-3, 25 Nov: AC's AI won't drive out of a pile-up);
                          -- a harness row can still test it with --recovery {"DRIVE_DEV":true} --settings {"recoveryMode":"drive"}
R.GHOST_REJOIN = true     -- (0.16.8) user setting ghostRejoin: a rejoining AI car has collisions off until clear (T1 25 Nov: lap COUNT unaffected, the lap is marked invalid)
R.GHOST_S = 5.0; R.GHOST_CLEAR_M = 15.0   -- ghost at most GHOST_S s, ended early once no car is within GHOST_CLEAR_M m (after 1 s)
R.DRIVE_CAP_KMH = 50; R.DRIVE_THROTTLE = 0.6; R.DRIVE_NOPROG_S = 12; R.DRIVE_MAX_S = 30; R.DRIVE_HOLD_MAX_S = 8; R.DRIVE_EDGE_M = 8.0   -- Drive back (see R.driveBack)
R.SPREAD_DROPS = true     -- (0.16.8, owner yes 25 Nov) DEV off switch, not a user setting: a drop within DROP_NEAR (18 m) of another
                          -- car's drop in the last 3 s steps back (18-63 m per car, up to 3 steps; car 0: one step, only under 4.5 m)
R.spreadRecent = {}; R.spreadN = 0; R.spreadLog = {}   -- (SPREAD_DROPS; NOT R.recentDrops, which is the diagnostics accessor below) the last 3 s of drops {i, t, prog}; spreads done; their rows
R.orderHeldCar = {}       -- (rc2) a held drop counts once in R.orderHeldN
R.ORDER_RULE_M = 300      -- (0.16.8) a reposition never lands ahead of a car that was ahead in the running order and is within this far ahead of the stop spot
R.NO_REPOSITION = false   -- (community 0.16.1) user setting rescueCrashed, inverted (off by default = today). true = no car is ever moved or repaired by Verve and
                          -- nothing holds it against AC's own retirement (Verve.lua also clears CRASH_REPAIR): stock AC's fate
R.CRASH_REPAIR = false    -- experimental: repair a stuck car ON TRACK (no pit) and set it back on the racing line
-- DRIVE = take the controls of a stuck AI car ourselves (gas/steer/reverse bursts via ac.overrideCarControls).
-- OFF by default now. The 1 Hz rejoin traces showed every car we had ever driven ending up in NEUTRAL at
-- the rev limiter, throttle pinned, wheel at full lock, for 20-30 s after we handed it back -- the override
-- struct is persistent and AC's own AI never got its gearbox back. 0 of 260 repositioned cars on an F1
-- grid rejoined. Without our driving, the only things touching a stuck car are the reposition (an AI-aware
-- teleport + a push) and AC's AI -- and the reposition judges itself (see DROP_*). The reverse-burst
-- un-jamming this loses was never shown to work in the logs; if a car is wedged, the reposition moves it.
R.DRIVE = false   -- 0.15: the manual-driving code it gated is deleted (dead since it went off; freed 26 of R.update's upvalues). No-op.

local MOVE_SPEED  = 30.0
local STOP_SPEED  = 5.0
local STUCK_TIME  = 2.0       -- engage a touch sooner, so AC can't retire a car in the gap
local STUCK_ONLINE = 8.0      -- a LONE car stopped ON the racing line gets this long to sort itself out before we drive it
local CLEAR_AROUND = 8.0      -- metres: another STOPPED car this close = a knot (see KNOT_T)
local KNOT_T       = 6.0      -- a knotted car gets this long, then it's staggered off the line (not driven -- see below)
local RAMP_TOPSPEED = 1e9     -- (no top-speed cap during the rejoin ramp: with one, cars crawled at 0-30 km/h and wandered off)
-- REPOSITIONING JUDGES ITSELF. The whole point of putting a car back on the line is that it REJOINS; if
-- it just gets hit again there, the reposition was harm, not help. Every drop is scored (did the car
-- reach DROP_OK_SPEED on the road within DROP_JUDGE_T?) and after a trial batch with a poor rate the
-- session stops repositioning and falls back to AC's own retirement -- a clear track beats a wreck on
-- the line. Data that forced this: 12:13-13:45 (a GT grid) 22 of 40 drops rejoined; 15:52-21:07 (an
-- 18-car mixed-F1 grid) 1 of 253 did, and every failed drop was a car parked on the racing line to be
-- collected by the next arrival. Per grid, per track, per day -- so it's measured, not assumed.
local DROP_JUDGE_T  = 30.0    -- seconds a drop has to prove itself
local DROP_OK_SPEED = 60.0    -- km/h on the road within that time = rejoined
local DROP_TRIAL    = 4       -- judge at least this many drops before deciding
local DROP_MIN_RATE = 0.30    -- below this success rate, stop repositioning for the session
local STOP_RELEASE = 4.0      -- seconds of post-incident "brake and wait" we allow before releasing AC's stop counter
local REPAIR_NEW_SPOT = 0.15  -- a repair counts as a NEW incident if the car has travelled this much of a lap since the last...
local REPAIR_NEW_T    = 60.0  -- ...OR this many seconds have passed. (Distance alone let a car loop in ONE corner for
                              -- five minutes -- 5 repairs, never a "new" incident, never retired. That's not a
                              -- repair-light/retire-heavy policy, that's a demolition derby.)
local GIVEUP_TIME = 45.0      -- absolute backstop: only after this long total do we ever hand a car back to AC
local POST_REPAIR_HOLD = 15.0 -- once we've REPAIRED a car, if it STILL won't move in this long it's wedged -> let it go
local PARK_TIME   = 75.0      -- total seconds we'll work one stuck episode (across every retry) before the car is
                              -- declared hopeless and parked in the pits. Recovery's median is ~24 s; this is the tail.
local TEMP_HOLD   = 1.5       -- seconds to keep re-applying the saved tyre temperatures after a teleport
local HOPELESS_T  = 20.0      -- a car we've given up on that's still stationary after this long is parked (instant clear).
                              -- Leaving it "for AC to retire" froze cars in the gravel for 20 MINUTES (08:15 race):
                              -- the stopped-car protection kept re-shielding it, and AC's own timer is minutes anyway.
local MAX_RESCUES = 3         -- pileup rescues (teleport back onto the line) per stuck episode (was one per RACE)
local RESCUE_FORCE_T = 20.0   -- wait up to this long for a traffic gap before FORCING a rescue drop (was 6: at a busy
                              -- corner there's a car every few seconds, the wait expired, and the drop landed
                              -- a car on the line in front of a six-car train)
local REJOIN_RAMP = 3.0       -- seconds of throttle ramp after a teleport (a car floored on cool tyres spun within 8 s)
local REJOIN_THROTTLE_CUT = 0.40 -- throttle starts at (1 - this) of full and ramps up over REJOIN_RAMP. Eased from a
                              -- 6 s / 35 % ramp under which cars never got going at all (0 of 30 rejoined)
local PIT_STUCK_T = 15.0      -- stopped in the pit LANE (not the box) this long -> it's done, let AC retire it
local BOX_LIMBO_T = 150.0     -- stationary in the BOX this long mid-race (AC damage-pit, never retired) -> rescue, then retire.
                              -- 75 s retired two healthy cars mid wet-tyre stop in a 19-car queue (2026-09-22)
local boxT = {}
local boxFuel = {}         -- fuel last seen in the box: rising fuel = a live pit stop, not limbo (an AI Escalade retired mid-stop, 2026-09-18)
local DANGER_MAX  = 5.0       -- longest a recovering car waits for traffic before it goes anyway (on a busy straight
                              -- "someone's coming" is ALWAYS true -- one car waited 80 s on the line and got parked for it)
local WHEEL_BITS  = { [0] = 4, [1] = 8, [2] = 16, [3] = 32 }   -- ac.Wheel bit masks: FL, FR, RL, RR (Front = 12 = 4|8)
local NEAR_MAX    = 150.0     -- engage a STOPPED car this far off the line. Raised a lot: cars that fly
                             -- deep into a runoff/barrier (30-100 m off) used to be beyond this and were
                             -- skipped entirely -- never repositioned, never retired, frozen off-track all
                             -- race. They're stopped, so we grab them and force them back (or retire if chronic).
local ABORT_DIST  = 250.0    -- only give up on a truly absurd reading (a projection glitch), not a real crash
local GAS         = 0.28
local STEER_GAIN  = 2.0
local TARGET_AHEAD= 0.002     -- (spline fraction; re-derived from TARGET_AHEAD_M per track -- see scaleToTrack)
local FLIP_INTERVAL = 0.8
local FLIP_WORSE  = 0.12
local REJOIN_DIST = 9.0       -- hand back sooner (the AI returns to the line + accelerates faster than a crawl)
local REJOIN_FACE = 0.7
local REJOIN_SPEED= 12.0
local REJOIN_HANDBACK = 40.0  -- km/h: at this speed a car is racing, not recovering -- always hand it back
local ACCEL_GAS   = 0.7       -- once pointed forward and clear, accelerate back up to speed
local DIRT_GAS    = 0.9       -- off-track (gravel/dirt): power through instead of bogging to a stop
local OFFLINE_POWER = 4.0     -- metres off the line past which we use the dirt/gravel power-out throttle
local DANGER_GAP  = 0.006     -- fast car within this spline gap behind -> hold, don't rejoin into it
local DANGER_SPEED= 45.0      -- km/h: a car above this counts as "traffic" to watch for
local STALL_MOVE    = 1.0
local STALL_TRIGGER = 1.2
local BACK_GAS      = 0.35
local BACK_STEER    = 0.7
local BACKUP_MIN    = 0.9
local BACKUP_RANGE  = 1.0
-- TRACK-LENGTH SCALING: the spline-fraction distances below were tuned on ~4.5 km circuits; a fraction is a
-- different length on every track, so they're re-derived from METRES each session (see scaleToTrack).
local REF_LEN       = 4500
local trackLen      = REF_LEN
local scaled        = false
local DROP_NEAR, DROP_BEHIND = 0.004, 0.02    -- dropSafe: a car ON the spot / a fast car closing from this far behind
local TANGENT_STEP  = 0.003                   -- putBackOnLine: half-span of the centred tangent sample
local STAGGER_BASE, STAGGER_RANGE = 0.004, 0.010   -- pileup rescue: strung-out drop points
local function scaleToTrack(len)
    trackLen = (type(len) == 'number' and len > 200) and len or REF_LEN
    local function m(x) return x / trackLen end
    TARGET_AHEAD = m(9); DANGER_GAP = m(27); DROP_NEAR = m(18); DROP_BEHIND = m(90)
    TANGENT_STEP = m(13.5); STAGGER_BASE = m(18); STAGGER_RANGE = m(45)
end

R.count = 0    -- how many cars are being actively recovered right now (for UI)
-- (R.errN) RECOVERY ERRORS MADE LOUD, the same defect racecraft had in 49e9003: R.update wrapped the whole
-- per-car carBody in a pcall and discarded the result, so a fault left that car with no recovery action for the
-- frame and nothing recorded it - on the subsystem that LESSONS calls the project's central claim. Behaviour is
-- unchanged: no rethrow, nothing shown to players. onError is set by Verve.lua to its own noteErr, so there is
-- ONE counting-and-logging mechanism; the `where` it is given must stay FIXED ('recovery.carBody') and must never
-- include the car index, because noteErr keys on `where .. ': ' .. err` and a per-car key would burn its cap of
-- 25 on a single bug. The index goes in errFirst, which is ours and uncapped.
R.onError = nil   -- injected reporter; nil = run silently (standalone use, tests)
R.errN = 0        -- recovery's OWN fault count; lua_errors is an aggregate over every module
R.errFirst = nil  -- first message this session, car index included, for the diag row

-- crash repair: repair a stuck car IN PLACE (recovery then drives it out). No teleport, no pit.
local REPAIR_SLOW       = 15.0 -- km/h: below this counts as stuck/crippled
-- "Off track" is judged in the TRACK FRAME (lateral 0 = centre, 1 = edge), not in metres from the racing
-- line: 9 m from the line is the far side of the tarmac on a 20 m-wide oval or Paul Ricard's runoff, and
-- three car-widths into the grass on a kart track. The metre test is kept only as a backstop for a car
-- thrown so far that the track-frame projection is no longer trustworthy.
local OFF_LAT           = 1.02 -- beyond the edge by this much (track frame) = off the road
local REPOSITION_FAR    = 25.0 -- metres from the line where it's certainly off, whatever the projection says
-- limping repair: a BODY-DAMAGED car still crawling ON-track (not stuck) drags the whole field. Only
-- BODY damage -- re-bodying clears body damage but NOT suspension, so triggering on suspension just
-- re-fires forever (a kerb-riding car never stops qualifying). Suspension limpers are left to the
-- blockage go-around (traffic routes around them) rather than pointlessly re-bodied.
local LIMP_SPEED    = 100.0    -- km/h: below this while damaged = limping
local LIMP_IMPACT   = 30.0     -- km/h body impact that counts as performance-hurting damage. Lowered so a
                              -- damaged car gets a fresh body IN PLACE sooner -- before AC decides to send it
                              -- to the pits (where it strands). The once-per-episode guard stops it spamming.
local LIMP_GRACE    = 6.0      -- seconds limping before we give it a fresh body
-- "genuinely wrecked" is judged by actual DAMAGE, not just closing speed: a very hard body impact OR
-- broken suspension. A light touch (even at 150+ km/h) does neither, so it keeps racing.
local TERMINAL_IMPACT   = 160.0-- km/h of collision severity that counts as a race-ending body hit
local TERMINAL_SUSP     = 0.5  -- suspension damage (0..1) that counts as genuinely broken
-- repair "penalty" time scales with how bad the crash was (bigger hit = longer)
local REPAIR_BASE       = 2.0  -- base repair seconds (on top of the ~2.5s recovery already waited)
local REPAIR_PER_IMPACT = 0.05 -- extra seconds per km/h of impact (bigger shunt = longer penalty)
local REPAIR_MIN        = 2.0  -- clamp low = catch cars sooner, before AC's own retirement fires
local REPAIR_MAX        = 9.0
local REPAIR_GIVEUP     = 6    -- after THIS many crash-repairs, a car is a hopeless repeat offender ->
                              -- let it retire (clears the track; brings retirements to a realistic handful)

local hasMoved, stuckT, recT = {}, {}, {}
local lastFwd = {}         -- each car's forward direction while it was last up to racing speed (ground-truth "forwards")
local fwdVotes, trackFwdSign = 0, 0   -- field-wide vote: does +spline run WITH the racing direction (+1) or against it (-1)?
local FWD_VOTES_MIN, FWD_VOTES_LOCK = 20, 200
local steerSign, lastErr, checkT = {}, {}, {}
local stallRef, stallT, backupT, backupSign, backupN = {}, {}, {}, {}, {}
local repaired, repairRecT = {}, {}
local limpT = {}           -- how long a DAMAGED car has been crawling on-track (blocking traffic)
local limpDone = {}        -- cars already re-bodied for their CURRENT damage (don't re-body until it clears)
local repairN = {}         -- how many times we've crash-repaired each car (for the repeat-offender rule)
local rescued = {}         -- cars we've already spent their one pileup-rescue on (spread + retry)
local handedBack = {}      -- cars we've given up on -> AC owns them; don't re-arm recovery until they move
local retiredMark = {}     -- cars we've already counted as a retirement (count once)
local reported = {}        -- have we logged this incident to trouble-spots yet? (once per episode)
R.repairedCount = 0    -- CRASH repairs: stuck/beached cars fixed + put back on track this session (for UI)
R.limpCount = 0        -- LIMP repairs: damaged movers given a fresh body so they stop blocking (for UI)
R.retiredCount = 0     -- cars we handed to AC as genuinely wrecked (terminal) this session (for UI)
R.parkWhy, R.parkDmg, R.parkSusp, R.parkLap = {}, {}, {}, {}   -- the park ledger (see parkInPits): why, body km/h, susp, lap

local function clamp(x, a, b) if x < a then return a elseif x > b then return b end return x end
local function hash01(n)
    local x = (n * 2654435761) % 2147483647
    x = (x * 1103515245 + 12345) % 2147483647
    return x / 2147483647
end
local knot = {}            -- cars stopped in a heap with another stopped car -> straight to a staggered reposition
local lastRepairT = {}     -- os.clock() of each car's last repair (see REPAIR_NEW_T)
local overriding = {}      -- cars whose controls we've written this episode (need a release when we're done)
local hopeless = {}        -- os.clock() when we gave up on a car for good this episode (no protection, no re-arming)
local pendingDrop = {}     -- drops to verify: { pos, dir, t, tries } -- was the car actually set down facing forward?
R.dropFlips = 0            -- diagnostics: drops that needed a second attempt to face forward

-- HAND THE CONTROLS BACK. ac.overrideCarControls() is a persistent per-car struct that physics keeps
-- reading; nothing resets it when we stop writing. So the LAST values we wrote stayed applied to every
-- car we ever drove: steering forced to our final angle (often full lock), first gear (or reverse)
-- forced, and -- the killer -- clutch = 0, which in this API means the pedal PRESSED, combined as
-- min(AC's, ours): the car had NO DRIVE. The 1 Hz drop traces showed exactly that: full throttle,
-- full lock, 0 km/h for 12-20 s, then a lurch off the road. That is why 253 of 254 repositioned cars
-- on the F1 grid never rejoined, and it means our own recovery driving never had drive either.
-- Per the API docs: steer = math.huge leaves AC's steering, gear 0 keeps AC's gear, clutch 1 (pedal up)
-- leaves AC's clutch, and gas/brake/handbrake 0 contribute nothing to the max-combine. kers Skip (-1) and
-- mguhMode -1 leave AC's own; the struct's defaults for those two are undocumented, so they are set explicitly.
-- headlights / horn false: no light toggle or horn left latched.
local function releaseControls(i)
    if not overriding[i] then return end
    overriding[i] = nil
    pcall(function()
        local c = ac.overrideCarControls(i)
        if c then
            c.steer = math.huge; c.requestedGearIndex = 0; c.clutch = 1
            c.gas = 0; c.brake = 0; c.handbrake = 0
            c.kers = -1; c.mguhMode = -1; c.headlights = false; c.horn = false
        end
    end)
end
local drops = {}           -- recent repositions being judged: { i, t, ok, spl }
local dropCount, dropSpots, escapeLogged = {}, {}, {}   -- per car: repositions this race, and the spline of each (same-spot escape)
R.WET_TYRES = false        -- OFF until the harness rain A/B says otherwise. On: hint the AI onto rain tyres
                           -- (physics.setAIRainTyres) whenever the road is wet, for a race that BEGINS wet.
                           -- (2026-09-22: the field pitting for wets at the end of lap 1 in the owner's race was
                           -- correct - the rain arrived after the lights, so they started on slicks rightly.)
R.WET_ON = 0.25            -- road wetness above this -> rain tyres hinted on
R.WET_OFF = 0.10           -- ...and below this -> hinted off again (a drying track)
R.wetHint = {}             -- per car: what we last hinted (nil = never)
R.STALL_RESTART = false    -- a stalled AI engine (rpm < STALL_RPM for STALL_T s) is restarted in place instead of waiting for a drop
                           -- (26 % of all repositions on 2026-09-20/21 were engine-off cars, mostly F3 and the Huracan). Harness A/B.
R.STALL_RPM = 150; R.STALL_T = 1.0; R.STALL_IDLE = 1500
R.stallEngT, R.stallRestarts = {}, {}   -- per car: seconds with the engine off; restarts this race (R fields: no new upvalues)
R.stallRestartN = 0
R.DROP_MAX_PER_CAR = 6     -- repositions per car per race; past it the car is AC's (Imola F3 2026-09-21: 92 drops in 4 laps)
R.DROP_SAME_M = 200        -- two drops within this many metres = the same CORNER (the gate scatters requests 50-150 m; 60 missed most repeats, Imola 2026-09-21)...
R.DROP_SKIP_M = 150        -- ...the next one goes this much further along the track (past the corner it cannot take)
local dropFailed = {}      -- cars whose last reposition did NOT rejoin: no second drop -- they retire (R.DROP_FAIL_CLEAR lifts it)
-- (DROP_RETRY and OW_CLEAR lived here until 2026-09-24. Retrying a failed reposition made the rate WORSE
-- (75.0% -> 66.7% over three pairs at Baku) and extra clearance for open-wheel cars did nothing (76.4% vs
-- 75.0%, cars lost unchanged) - and the second test PC then showed the class effect was the tracks: F1 repositioned 15/16
-- at Monza against GT3 7/7. Both removed rather than left switched off: dead switches cost upvalue headroom
-- on a module three candidates from LuaJIT's limit, and this one carried two real bugs of its own.)
R.dropN, R.dropOK = 0, 0   -- session tally (for the UI / diagnostics)
R.dropVoid = 0             -- attempts superseded by a later drop of the same car before they were judged (review 2026-10-04)
R.DROP_RATE_V2 = true      -- DEFAULT 0.14.4; switch-off rate over JUDGED drops of cars undamaged at the drop (false = dropOK/dropN, which counts
R.DROP_RATE_SUSP = 0.20    -- pending drops and bent-suspension crawlers as failures: 4 false switch-offs in 535 races, 2026-09-25)
R.DROP_ROLL = 0            -- >0: a repositioned car that has covered THIS fraction of a lap and is still moving counts as
                           -- rejoined even if it never passed DROP_OK_SPEED. A car under way on bent suspension HAS rejoined;
                           -- SUSP_FIX / SUSP_LIMP then decide whether it pits or retires, which is what real racing does. Today
                           -- the flat 60 km/h test calls it a failure, which also bars it from any further reposition that race.
R.DROP_ROLL_SPEED = 10     -- ...and is still moving at least this fast, so a car that rolled to a stop is not excused.
R.rateOK, R.rateN = 0, 0   -- the V2 tally (judged, undamaged at the drop)
R.TEMP_WHEELS = { 0, 1, 2, 3 }   -- DEFAULT 0.14.4; tyre restore: a 4-list {FL,FR,RL,RR} of the wheel argument to use (false = WHEEL_BITS, which restores
                           -- 2 of 4 wheels - front-left always 12 C after a drop, 2026-09-25). Candidates {0,1,2,3}, {1,2,4,8}.
R.DROP_KEEP_FUEL = true    -- DEFAULT 0.14.6. true: a reposition keeps the car's own fuel. Moving a car (physics.setCarPosition, the default R.DROP_API, or
                           -- setAICarPosition) makes AC reload its tank to the race load: the whole race again when lapped, 1.2 laps when
                           -- timed (23 L -> 4 L at a timed-race drop, PC #1 2026-09-26). A car with an EMPTY tank keeps AC's reload.
R.SETTLE_S = 4.0           -- s after a reset (session change, restart) when recovery does nothing: a new session's first frames
                           -- still show the OLD session's cars (a weekend race opened at lap 4, 230 km/h), which read the parked grid as
                           -- stuck (21 grid 'crash repairs' per weekend session) and pinned lapsOf at the old lap (2026-09-26). 0 = off.
R.settleUntil = 0
R.DROP_SAFE_T = 4.0        -- DEFAULT 0.14.4; s: no drop while a car behind would reach the spot within this at its speed (0 = DROP_BEHIND only)
R.DROP_SAFE_HOLD = 8.0     -- s: how long a FORCED drop also waits for that gap before it goes regardless
R.safeHold = {}            -- per car: when a forced drop started waiting for the gap
-- (item 11 R1, 2026-10-22) ON clears R.safeHold when an EPISODE ends, not only when a drop goes ahead or the
-- session resets. OFF is today's behaviour, and today's behaviour is a silent bug: safeHold[i] is set when a
-- forced drop starts waiting (:672) and cleared only at :675 (the drop proceeded) and at session reset. endRec
-- and the moving-again reset both leave it, so a car that waited once and then ended its episode another way
-- carries a stale timestamp. On a LATER episode `os.clock() - safeHold[i]` is already past DROP_SAFE_HOLD, so
-- the traffic wait is skipped on the first frame and the car is dropped without ever looking for a gap.
-- DEFAULT OFF per decision 0027: this changes on-track outcomes, so it needs the Monza and Spa gating cells
-- before the default moves, and races are held. I recommend flipping it once those run - the thing being
-- "preserved" at OFF is a defeated safety wait, not a tuning choice.
R.SAFEHOLD_PER_EPISODE = false
R.DROP_API = 'car'         -- 'car' = physics.setCarPosition, 'ai' = physics.setAICarPosition (A/B 2026-09-14: same lap counting; 'car' rejoined cleaner)
R.gateMoves = 0            -- drops moved back before the last timing split so AC counts the lap (see gateSafe)
R.GATE_MODE = 'back'       -- 'back' = drop on a straight just before the last split; 'twostep' = touch down before the split for a
                           -- few physics frames, then drop at the crash spot as usual (harness A/B: does the jump count as
                           -- crossing the split?); 'off' = no gating (the lap is lost past the last split)
R.GATE_FIRST_M = 10000     -- (owner decision 25 Nov, 'Send back, keep the lap': back to 10000 after the 0.16.8 draft's 1000; AC credits a lap only if the car passes split 1 after its last teleport - 26 Sep: sector-1 landings 1039/1052 credited, sector 2 19/1865, last sector 0/80 - so a landing left past split 1 costs a whole lap, more than a set-back's 0.36-0.51 lap) DEFAULT 0.14.7 (0.14.6: 1000, 0.14.5: 500): every landing past split 1 goes back to it; 0 = off. >0 (m): with 2+ intermediate splits, gate to just before SPLIT 1 when that is at most this far
                           -- back, else don't gate. AC credits the lap only if the car passes split 1 after its last teleport:
                           -- sector-1 landings 1039/1052 counted, sector 2 (the 'back' gate) 19/1865, last sector 0/80 (2026-09-26).
R.GATE_FIRST_CAP = false   -- false = 0.14.5. true: a landing in the LAST sector (at or past the last intermediate split) is never gated back
R.JAM_AHEAD_M = 0          -- >0 (m): a landing is NOT safe while R.JAM_N+ cars crawl (< R.JAM_KMH) on the road within this far AHEAD of it.
                           -- Singapore 2026-10-10: a lap-0 crash jammed Stamford Road; the gate dropped each jammed car ~420 m upstream
                           -- and dropSafe (blind to a slow car AHEAD) let it go, so they re-entered the jam at ~150 km/h - 82 contacts with
                           -- Verve on v 24 off. Blocked here, the car HOLDS (the existing traffic wait, capped by RESCUE_FORCE_T) instead.
R.JAM_N = 2                -- with JAM_AHEAD_M: this many crawling cars ahead make a jam
R.JAM_KMH = 40             -- with JAM_AHEAD_M: below this a car on the road ahead counts as jammed
                           -- to split 1, however big GATE_FIRST_M. A trade, not a fix: gated, it becomes a sector-1 landing (1039/1052 credited)
                           -- for up to GATE_FIRST_M + walk + stagger of road; left there it keeps the road and likely loses the lap (last
                           -- sector 0/80); unmeasured either way. Fires only where last split - split 1 < GATE_FIRST_M: at 500 m none of the
                           -- 12 raced layouts (shortest Portland l1, ~650 m); at 1000-1500 m Portland, Mosport DDT, Brands GP (2026-09-26)
R.GATE_STAG_ALL = 0        -- TEST SWITCH, a MODE. 0 = today. 1 = stagger the WALK'S START (tested 8 Oct: it does not
                           -- work - landings still converged to 303-305 of 1000, ~10 m, because the walk then finds the
                           -- SAME straight spot whatever point it starts from). 2 = offset AFTER the walk has chosen the
                           -- spot, which is what the pre-V2 code did and what actually separates cars. Original note: The per-car 0-45 m stagger is applied only on the GATE-FIRST
                           -- path (`first`), which needs GATE_FIRST_M > 0, a grid before the timing line AND a landing near split 1.
                           -- On the ORDINARY gate path stag stays 0 and the straight-walk below is deterministic, so EVERY gated car
                           -- lands on the SAME spline: PC #2 put 3 cars on spline 0.305 at lat +0.20 in one instant (8 Oct) and every
                           -- imola reposition landed at 0.299-0.311 wherever the car had stopped. The walk's own comment already names
                           -- the hazard ("one spot for a knot stacks them"); it was just never wired into the non-first path.
                           -- true = stagger every gated drop. A/B first; default only if it wins.
R.GATE_WALK_V2 = true      -- DEFAULT 0.14.6; false = 0.14.5. true: a gate-first drop starts its walk back for a straight at (margin + this car's 0-45 m
                           -- stagger), so the straightness test and the stop-at-the-line guard judge the real landing spot; 0.14.5 walks
                           -- from the margin and subtracts the stagger afterwards, unchecked: it can land in a corner exit (review 2026-09-26).
                           -- Cost: cars whose staggered start is in a bend all stop at the first straight sample behind it, so their 45 m
                           -- spread shrinks to under one 0.004 step (18 m at 4.5 km, inside DROP_NEAR): A/B it on stacked gate drops too
R.GATE_FAIL_RETRY = true   -- DEFAULT 0.14.8. (owner's 30-lap Baku race 2026-09-28) true: a GATED drop that fails to rejoin does not ban the car's
                           -- drops; its next drop goes back where it originally stopped, ungated - it loses the lap, not the race.
                           -- Baku's split 1 is the castle entry: 27 of 35 drops landed there, one failed drop set dropFailed and
                           -- the car's next stop parked it 'hopeless' (7 cars). One retry per car; a second failure is final.
R.dropPend = {}            -- [i] = os.clock() of this car's reposition while the judge has not ruled on it (nil once it has).
                           -- Read by racecraft through stateOf().dropPending: a car whose reposition has not proven itself yet
                           -- is still getting back up to speed, even though recT (and so .rec) is already 0 after the teleport.
R.gateRetry = {}           -- [i] = where the car stopped before its failed gated drop (number); false once the retry is spent
R.gateRetryT = {}          -- [i] = when that retry was granted: it is for the car's NEXT stop, not one laps later
R.GATE_RETRY_S = 90        -- seconds a granted retry stays valid (review 2026-09-28: an unused one sent a later stop back to an old spot)
function R.retryLive(i)    -- a granted, unspent, fresh retry: it may use one rescue past MAX_RESCUES (its castle re-drops used them up)
    return R.GATE_FAIL_RETRY and type(R.gateRetry[i]) == 'number' and os.clock() - (R.gateRetryT[i] or 0) <= R.GATE_RETRY_S
end
local GATE_MARGIN = 0.006  -- how far before the split to drop (~25 m on a 4 km track): the car must CROSS it
local GATE_BACK_MAX = 0.03 -- ...looking up to this far before it for a STRAIGHT bit of road (a fixed mid-corner drop
                           -- point wrecked the 2026-09-14 19:59 race: 41 drops, 38 incidents, all landing on one spot)
local GATE_TURN = 0.004    -- (1 - dot) between racing-line tangents that still counts as "straight"
local gateStage = {}       -- twostep: cars parked before the split, waiting for their real drop { progress, center, force, t }

-- LAP-COUNT SAFE DROP. AC's lap counter needs the car to pass at least one timing split after a teleport; a car
-- dropped past the last split of the lap never does, and the next line crossing starts a lap instead of
-- completing one -- the car reads a lap down for the rest of the race (Zandvoort A/B 2026-09-14: 0 of 15 such
-- drops counted, every drop before a split did, whichever teleport API was used). So: past the last split ->
-- drop just before it. A few seconds of road instead of a lost lap. Splits come from sim.lapSplits (CSP).
local function gateSafe(sim, progress, i)
    -- (sim.lapSplits is a C array: 0-based, `#` gives the count; it is NOT a Lua table -- a type() check skipped it
    -- and the 2026-09-14 19:26 verification race gated nothing)
    local lastGate, firstGate, line0 = 0, 1, false
    pcall(function()
        local splits = sim.lapSplits
        local n = #splits
        if n > 0 then local s0 = splits[0]; line0 = type(s0) == 'number' and (s0 <= 0.02 or s0 >= 0.98) end
        for k = 0, n - 1 do
            local s = splits[k]
            if type(s) == 'number' and s > 0.02 and s < 0.98 then
                if s > lastGate then lastGate = s end
                if s < firstGate then firstGate = s end
            end
        end
    end)
    local first = false
    local gfm = tonumber(R.GATE_FIRST_M) or 0
    if gfm > 0 and line0 and firstGate < lastGate then   -- (see R.GATE_FIRST_M) the target is split 1, and only when it is near
        if progress < firstGate - GATE_MARGIN * 0.5 or (progress - firstGate) * trackLen > gfm then return progress, false end
        if R.GATE_FIRST_CAP and progress >= lastGate then return progress, false end   -- (R.GATE_FIRST_CAP) a last-sector landing stays put
        lastGate = firstGate; first = true
    end
    if lastGate <= 0 or progress < lastGate - GATE_MARGIN * 0.5 then return progress, false end   -- a split still ahead: fine
    -- the nearest straight-ish spot before the split (so the dropped car isn't set down mid-corner in the path of
    -- the next arrival): walk back from the margin in small steps, take the first that's straight and clear
    local stag = 0     -- (R.GATE_WALK_V2) this car's gate-first stagger, walked from instead of subtracted after the walk
    local stagM = tonumber(R.GATE_STAG_ALL) or (R.GATE_STAG_ALL == true and 1 or 0)
    if i and R.GATE_WALK_V2 and (first or stagM == 1) then   -- (R.GATE_STAG_ALL 1) ...or on every gated drop, not just gate-first
        stag = hash01(i * 17) * STAGGER_RANGE
        if lastGate - GATE_MARGIN - stag < 0 then stag = 0 end   -- split 1 nearer the line than margin + stagger: no stagger, never behind the line
    end
    local best = lastGate - GATE_MARGIN - stag
    for d = GATE_MARGIN, GATE_BACK_MAX, 0.004 do
        local pr = lastGate - d - stag
        if pr < 0 then break end
        local straight = false
        pcall(function()
            local p0 = ac.trackProgressToWorldCoordinate((pr - 0.004) % 1, false)
            local p1 = ac.trackProgressToWorldCoordinate(pr % 1, false)
            local p2 = ac.trackProgressToWorldCoordinate((pr + 0.004) % 1, false)
            if not (p0 and p1 and p2) then return end
            local v1 = (p1 - p0):normalize()
            local v2 = (p2 - p1):normalize()
            straight = (1 - v1:dot(v2)) < GATE_TURN
        end)
        if straight then best = pr; break end
    end
    if i and (stagM == 2 or (not R.GATE_WALK_V2 and first)) then best = (best - hash01(i * 17) * STAGGER_RANGE) % 1 end   -- (mode 2) after the walk   -- per-car 0-45 m further back: one spot for a knot stacks them (wrapped: never before 0)
    return best, true
end

-- Verve's own lap count: AC drops the lap after a teleport about half the time (2026-09-14: 13 of 24 repositions),
-- leaving the car "a lap down" in AC's eyes for the rest of the race. Count start-line crossings ourselves while
-- the car is moving forward, and let racecraft trust this instead of car.lapCount.
local ownLaps, ownSpline = {}, {}   -- ownSpline[i] = { sp = last spline, d = forward distance travelled (lap fractions, teleport jumps excluded) }
local function trackLaps(i, car)
    local sp = car.splinePosition
    if type(sp) ~= 'number' then return end
    local o = ownSpline[i]
    if o == nil then o = { sp = sp, d = 0 }; ownSpline[i] = o end
    local last = o.sp
    local step = sp - last; if step < -0.5 then step = step + 1 end
    if step > 0 and step < 0.05 then o.d = o.d + step end     -- (a reposition's jump is not distance driven)
    -- a crossing counts only after at least half a lap of real travel: a grid that STRADDLES the timing line puts the
    -- back rows at 0.99, and their crossing 20 m after the lights read as "lap 1" -- which switched off the row caution,
    -- the convoy and most of the opening-lap easing for exactly the cars that should brake earliest (Spa, 2026-09-16)
    if last > 0.9 and sp < 0.1 and (car.speedKmh or 0) > 20 and o.d > 0.5 then ownLaps[i] = (ownLaps[i] or 0) + 1; o.d = 0 end
    o.sp = sp
    -- never fall below AC's own count (it can only be higher than ours if we missed a crossing)
    local acLaps = car.lapCount or 0
    if (ownLaps[i] or 0) < acLaps then ownLaps[i] = acLaps end
end
function R.lapsOf(i)
    local car = ac.getCar(i)
    if not car then return 0 end
    return math.max(ownLaps[i] or 0, car.lapCount or 0)
end
R.dropsOff = false         -- repositioning switched off for this session (rate too poor)
-- (0.15, code review R10) >0: DROP_REARM_S seconds after the switch-off, repositioning comes back with a fresh tally (it must fail
-- DROP_TRIAL judged drops again to go off again), so one bad corner early doesn't end repositioning for a whole race. V2 tally only.
R.DROP_REARM_S = 0
R.wildCar = {}             -- [i] = true (Verve.lua, Racecraft.WILD_NOLEARN): a chaos driver's drops don't count toward that switch-off rate

-- may this car be repositioned automatically right now?
local function dropsAllowed(i)
    if R.NO_REPOSITION then return false end   -- (rescueCrashed off) no reposition of any kind
    if dropFailed[i] then return false end
    if (dropCount[i] or 0) >= R.DROP_MAX_PER_CAR then return false end
    if R.dropsOff then return false end
    return true
end

-- (A/B, owner yes 5 Oct) R.DROP_FAIL_CLEAR. A failed reposition bars the car from any further one for the whole race, so a car that is
-- repaired, pits, or simply gets going again and races on is still barred at its next off: 'hopeless', AC's AI must drive it out or it is
-- parked. Archive since 28 Sep: 85 barred cars in 781 races, 40 raced again (above 60 km/h), 14 of those later lost. true: a barred car
-- seen above DROP_OK_SPEED again has rejoined after all - the bar lifts and its next stop is a new episode like any other car's.
R.DROP_FAIL_CLEAR = false
R.dropFailN, R.dropFailClear = 0, 0   -- diag: cars barred / bars lifted this session (session line dfN, dfC)
function R.clearFailedDrops()
    for i in pairs(dropFailed) do
        local c = ac.getCar(i)
        if c and (c.speedKmh or 0) > DROP_OK_SPEED and not c.isRetired then dropFailed[i] = nil; R.dropFailClear = R.dropFailClear + 1 end
    end
end

-- score the pending drops; switch repositioning off for the session if the rate is poor
local function judgeDrops(now)
    local keep = {}
    for _, d in ipairs(drops) do
        if d.ok == nil and not d.void then
            local c = ac.getCar(d.i)
            local rolled = false
            local roll = tonumber(R.DROP_ROLL) or 0                      -- harness JSON may hand us a string or a boolean; a raw
            if roll > 0 and c and d.spl and (c.speedKmh or 0) > (tonumber(R.DROP_ROLL_SPEED) or 10) then   -- compare would raise inside
                local gained = (c.splinePosition or 0) - d.spl          -- the pcall and silence the judge for the session (review 2026-10-04)
                if gained < -0.5 then gained = gained + 1 elseif gained > 0.5 then gained = gained - 1 end   -- wrapped: a drop before the line, judged after it
                rolled = gained >= roll
            end
            if c and ((c.speedKmh or 0) > DROP_OK_SPEED or rolled) then
                d.ok = true; R.dropOK = R.dropOK + 1; R.dropPend[d.i] = nil
                if (d.sus or 0) < R.DROP_RATE_SUSP and not R.wildCar[d.i] then R.rateN = R.rateN + 1; R.rateOK = R.rateOK + 1 end
            elseif now - d.t > DROP_JUDGE_T or (c and c.isRetired) then
                d.ok = false; R.dropPend[d.i] = nil
                local retry = R.GATE_FAIL_RETRY and d.gs and R.gateRetry[d.i] == nil and not (c and c.isRetired)   -- (a parked car: parkInPits set false)
                if retry then R.gateRetry[d.i] = d.gs; R.gateRetryT[d.i] = now   -- one ungated retry where it stopped
                elseif not (R.gateRetryT[d.i] and d.t < R.gateRetryT[d.i]) then R.dropFailN = R.dropFailN + (dropFailed[d.i] and 0 or 1); dropFailed[d.i] = true end   -- (a drop made BEFORE the
                -- retry was granted, judged after it, must not void it: the retry's own record decides. Review 2026-09-28)
                -- a failure that earns a retry is not scored: the retry is judged on its own. (Counting it dragged
                -- the session rate down on Baku, where castle-entry landings fail: 4 misses in 5 turn repositioning off.)
                if not retry and (d.sus or 0) < R.DROP_RATE_SUSP and not R.wildCar[d.i] then R.rateN = R.rateN + 1 end
            end
        end
        if (d.ok == nil and not d.void) or now - d.t < DROP_JUDGE_T + 30 then keep[#keep + 1] = d end   -- (kept a bit longer for the diag trace; a void record leaves at the normal time)
    end
    drops = keep
    local judged, live = 0, 0
    for _, d in ipairs(drops) do if d.ok ~= nil then judged = judged + 1 end; if not d.void then live = live + 1 end end
    local attempts = R.dropN - R.dropVoid                   -- superseded attempts never get a verdict: not in the V1 rate
    judged = math.max(judged, attempts - live)              -- (older non-void ones dropped from the list were judged too)
    local poor = attempts >= DROP_TRIAL and judged >= DROP_TRIAL and (R.dropOK / math.max(1, attempts)) < DROP_MIN_RATE
    if R.DROP_RATE_V2 then poor = R.rateN >= DROP_TRIAL and (R.rateOK / R.rateN) < DROP_MIN_RATE end
    if R.dropsOff and R.DROP_RATE_V2 and R.DROP_REARM_S > 0 and os.clock() - (R.dropsOffT or 0) > R.DROP_REARM_S then
        R.dropsOff = false; R.rateOK, R.rateN = 0, 0   -- (R.DROP_REARM_S) a fresh trial
        pcall(function() ac.log('Verve: repositioning back on (re-armed after ' .. R.DROP_REARM_S .. ' s)') end)
        return
    end
    if not R.dropsOff and poor then
        R.dropsOff = true; R.dropsOffT = os.clock()
        pcall(function() ac.log(string.format('Verve: repositioning off for this session (%d of %d rejoined)', R.DROP_RATE_V2 and R.rateOK or R.dropOK, R.DROP_RATE_V2 and R.rateN or R.dropN)) end)
    end
end
function R.recentDrops() return drops end   -- (diagnostics)
function R.fwdSign() return trackFwdSign, fwdVotes end   -- (diagnostics)

local function endRec(i)
    releaseControls(i)
    if R.driveClear then R.driveClear(i, 'endRec') end   -- (0.16.8) a Drive back episode's caps never outlive the recovery
    recT[i] = nil; checkT[i] = nil; lastErr[i] = nil; knot[i] = nil
    stallRef[i] = nil; stallT[i] = nil; backupT[i] = nil
    if R.SAFEHOLD_PER_EPISODE then R.safeHold[i] = nil end   -- (R1) the gap wait is per EPISODE, not per session
    -- NOTE: `reported` is intentionally NOT cleared here. Clearing it every time a recovery attempt
    -- ends let one wreck be re-reported as a fresh incident each cycle (dozens of "incidents" from a
    -- single crash, poisoning the trouble-spot map). It's cleared only when the car genuinely moves
    -- again (a real new episode), below.
end
-- Give up on a car for good: hand it back to AC and DON'T re-arm recovery on it until it actually moves
-- again (or the session resets). Without this, a stuck car re-qualifies the very next frame -- restarting
-- recovery and its retirement-prevention in a loop.
local parked = {}          -- cars we've RETIRED ourselves (parked in the pits for good) -- never touched again
local dmgBase = {}         -- car.damage reading at each car's last repair (see effImpact)
R.boxCmp, R.boxWear = {}, {}   -- per car, in its box: tyre compound and wear (a stop that changes either is live)
local episodeT = {}        -- seconds spent working a car's CURRENT stuck episode, across every retry
local lastRepairSpl = {}   -- where each car was last repaired (repairs in the same spot are ONE incident)
local rescueN, rescueWaitT = {}, {}   -- rescues used this episode / seconds waited for a safe drop
local rejoinUntil = {}     -- throttle-ramp deadline after a teleport
local pitStuckT = {}       -- seconds stopped in the pit lane (outside the box)
local dangerT = {}         -- seconds a recovering car has been holding for traffic (capped by DANGER_MAX)
local overridesCleared = false   -- one-time (re)load self-heal: drop any throttle/top-speed limits we left on cars
R.raceSession = true             -- false in practice / qualifying: no parking, no box limbo, no pit-lane repositions (a car
                                 -- parked in a long qualifying kept throttle 0 into the race: 'the AI no longer start', 2026-09-19)

-- throttle allowed right now for a car that was just set back on the track (1 = no limit)
local function rampLimit(i)
    local ru = rejoinUntil[i]
    if not ru then return 1 end
    local rem = ru - os.clock()
    if rem <= 0 then rejoinUntil[i] = nil; return 1 end
    return clamp(1 - REJOIN_THROTTLE_CUT * rem / REJOIN_RAMP, 0.3, 1)
end
local pendingTemps = {}    -- tyre temperatures to keep re-applying for a moment after a teleport
local tyreErrLogged = false
local apiLogged = false     -- one-time log of which reposition API this CSP build gave us

-- Re-apply saved tyre temperatures. A single call right after setCarPosition didn't stick (the logs
-- still showed 12 °C on every repositioned car): the teleport's own reset lands on a later physics
-- step. So we schedule the temperatures and push them every frame for TEMP_HOLD seconds.
-- (0.16.9) the body is a named function, so a repositioned car's TEMP_HOLD re-apply no longer builds a new closure every frame.
-- Behaviour-identical: same calls, same order, same pcall protection.
local function setTemps(i, temps)
    for k = 0, 3 do
        if temps[k] then physics.setTyresTemperature(i, (type(R.TEMP_WHEELS) == 'table' and R.TEMP_WHEELS[k + 1]) or WHEEL_BITS[k], temps[k], 15) end   -- 15 = every layer + core
    end
end
local function applyTemps(i, temps)
    local ok, err = pcall(setTemps, i, temps)
    if not ok and not tyreErrLogged then
        tyreErrLogged = true
        pcall(function() ac.log('Verve: setTyresTemperature failed: ' .. tostring(err)) end)
    end
end
local function giveUp(i)
    if R.driveClear then R.driveClear(i, 'giveup') end   -- (0.16.8) failsafe
    handedBack[i] = true
    endRec(i)
end
-- worst impact recorded across the car's damage zones (km/h). Index range read defensively.
local function maxImpact(car)
    local m = 0
    pcall(function()
        local d = car.damage
        if d then
            for k = 0, 4 do local v = d[k]; if type(v) == 'number' and v > m then m = v end end
            for k = 1, 5 do local v = d[k]; if type(v) == 'number' and v > m then m = v end end
        end
    end)
    return m
end

-- worst suspension damage (0..1) across the car's wheels
local function maxSusp(car)
    local susp = 0
    pcall(function()
        if car.wheels then
            for k = 0, 3 do
                local w = car.wheels[k]
                if w and type(w.suspensionDamage) == 'number' and w.suspensionDamage > susp then susp = w.suspensionDamage end
            end
        end
    end)
    return susp
end

-- Retire a car OURSELVES: teleport it to its pit box and hold it there (brakes on, no throttle). The old
-- way -- stop protecting it and wait for AC to retire it -- left wrecks sitting on the track for 100-200 s
-- (AC only retires a car after a long stop, and never one that's upright and "fine"), and every second
-- a hulk sits at a corner it collects the next car through. A real wreck is craned off; this is that.
-- Implementation: hold the car still and STOP protecting it -- AC retires a stationary, unprotected AI in
-- ~20 s through its own retirement (its own bookkeeping, its own pit box). HISTORY: an early version teleported
-- hopeless cars to the pits; AC didn't know those boxes were occupied and a car it sent in for repairs spent eight
-- minutes crashing into two "retired" cars at pit exit, so it went native. The teleport below came BACK later
-- (to the car's OWN box, then held): AC's own retirement left wrecks in view for 160-540 s. Open risk (code review
-- 2026-09-29): a grid larger than the track's pit boxes shares boxes - test that case before trusting it there.
local function parkInPits(i, why)
    if R.ghostEnd then R.ghostEnd(i, 'park') end; if R.driveClear then R.driveClear(i, 'park') end   -- (0.16.8) failsafes
    if parked[i] or not R.raceSession or i == 0 then return end   -- never the player's car: a human may take the wheel back
    -- (rescueCrashed off) no pit teleport and no hold: hand the car to AC for good (hopeless = no protection, no re-arming),
    -- so AC's own retirement decides its fate, as in stock AC
    if R.NO_REPOSITION then hopeless[i] = hopeless[i] or os.clock(); giveUp(i); return end
    parked[i] = true
    if type(R.gateRetry[i]) == 'number' and not R.wildCar[i] then R.rateN = R.rateN + 1 end   -- (GATE_FAIL_RETRY) a parked car can't use a retry: a granted one
    R.gateRetry[i] = false                                               -- counts as the miss it was, and none is granted after this
    -- THE LEDGER: why, and the damage as it was. The teleport below zeroes car.damage, which is how 40 parked Baku
    -- cars read "dmg 0" and were called repeat offenders (2026-09-24). Read first, kept on R for stateOf and the diag.
    R.parkWhy[i] = why or 'unknown'
    pcall(function()
        local c = ac.getCar(i)
        if c then R.parkDmg[i] = maxImpact(c); R.parkSusp[i] = maxSusp(c); R.parkLap[i] = c.lapCount or 0 end
        ac.log(string.format('Verve: car %d parked (%s): body %.0f km/h, suspension %.2f, lap %d', i, R.parkWhy[i],
            R.parkDmg[i] or 0, R.parkSusp[i] or 0, R.parkLap[i] or 0))
    end)
    -- Move it to its pit box NOW. AC's own retirement of a stationary car took 160-540 s in the 07:05 race
    -- (a wreck sat in view for six laps; a "frozen" car at the pit exit for seven minutes). Its box is where
    -- AC's own retirement puts it anyway; AC's bookkeeping catches up when its timer fires.
    pcall(function() physics.teleportCarTo(i, ac.SpawnSet.Pits) end)
    rejoinUntil[i] = nil   -- (0.15) a car parked right after a drop: the rejoin ramp re-opened its throttle every frame and it drove out
    pcall(function() physics.setAIStopCounter(i, 36000) end)      -- stay put (AC's own "brake and wait")
    pcall(function() physics.setAIThrottleLimit(i, 0) end)        -- and no throttle, so it can't creep off
    if not retiredMark[i] then retiredMark[i] = true; R.retiredCount = (R.retiredCount or 0) + 1 end
    endRec(i)
end

-- Is the car GENUINELY wrecked (race-ending in real life)? By actual damage, not just closing speed:
-- a very hard body impact OR broken suspension. A light touch does neither.
local function terminalDamage(car)
    -- the KIND, so the park ledger can say which clause ended the car: at Baku it is the suspension (2026-09-24)
    if maxSusp(car) >= TERMINAL_SUSP then return 'susp' end
    if maxImpact(car) >= TERMINAL_IMPACT then return 'body' end
    return false
end

-- `car.damage` is a RECORD of the worst collision per zone -- it never goes back down, not even when we
-- give the car a fresh body (verified over 294 repairs in the logs: it dropped on-track exactly once).
-- So every rule that read it saw a repaired car as "still wrecked" forever: the damaged-car yield kept
-- it off the racing line for the rest of the race, the limp logic thought it never healed, and the
-- repair penalty kept growing. Track the reading at the last repair and use damage SINCE then.
local function effImpact(car, i) return math.max(0, maxImpact(car) - (dmgBase[i] or 0)) end
R.REPAIR_BODY = true       -- user option repairOnTrack: on = the body is healed in place (today); off = the damage stays, the car goes
                           -- back on the line and AC's AI pits for it as stock does (community ask 2026-09-21)
local function repairBody(i, car)
    if R.REPAIR_BODY then pcall(function() physics.setCarBodyDamage(i, vec4(0, 0, 0, 0)) end) end
    dmgBase[i] = maxImpact(car)
end

local function latOf(p)
    local x = 0
    pcall(function() local tc = ac.worldCoordinateToTrack(p); if tc then x = tc.x end end)
    return x
end

-- Is it SAFE to drop a car back onto the line at track progress `prog`? Only blocked by a car that's
-- basically on the spot, or a FAST car closing on it from just behind (would collect it). A car ahead,
-- or a slow/distant one, doesn't block -- so this succeeds far more often than a blanket "spot clear",
-- which is why beached cars used to never actually get repositioned.
local function dropSafe(sim, i, prog)
    local jamN = 0
    for j = 0, sim.carsCount - 1 do
        if j ~= i then
            local oc = ac.getCar(j)
            if oc and oc.splinePosition then
                local g = oc.splinePosition - prog
                if g > 0.5 then g = g - 1 elseif g < -0.5 then g = g + 1 end   -- signed: >0 ahead, <0 behind
                local ag = math.abs(g)
                if ag < DROP_NEAR then return false end                         -- someone right on the spot
                if g < 0 and ag < DROP_BEHIND and (oc.speedKmh or 0) > DANGER_SPEED then return false end  -- fast car closing from behind
                if R.DROP_SAFE_T > 0 and g < 0 and (oc.speedKmh or 0) > DANGER_SPEED and not oc.isInPitlane
                   and ag * trackLen < (oc.speedKmh / 3.6) * R.DROP_SAFE_T then return false end   -- ...or within DROP_SAFE_T s at its speed
                if R.JAM_AHEAD_M > 0 and g > 0 and g * trackLen < R.JAM_AHEAD_M and (oc.speedKmh or 0) < R.JAM_KMH
                   and not oc.isInPitlane then jamN = jamN + 1 end                                 -- (R.JAM_AHEAD_M) crawling on the road ahead
            end
        end
    end
    return not (R.JAM_AHEAD_M > 0 and jamN >= R.JAM_N)                                            -- a jam ahead: hold, don't launch into it
end

-- Put an OFF-TRACK (beached) car back on the racing line at its own progress, facing forward, just
-- off to the roomier side. A beached car can't drive itself across the gravel, so this is what actually
-- gets it to REJOIN. Gated by dropSafe unless `force` (a last-resort so a car is never abandoned).
local function putBackOnLine(sim, i, progress, center, force, skipGate, stopProgress)
    -- (rescueCrashed off) backstop for every AI caller (gate stage, box rescue's forceRecover, rescues). Car 0 is exempt:
    -- the player's 'Reset my car' button (Verve.lua) stays; every automatic path to car 0 is already shut by dropsAllowed
    if R.NO_REPOSITION and i ~= 0 then return false end
    if not center then return false end
    local reqProgress = stopProgress or progress   -- where the car got stuck (the gate moves the landing spot; the escape must see the corner).
                                                   -- (0.16.9 draft) a caller that staggers the landing passes the TRUE stop, so the order rule
                                                   -- measures from it (the pile-up rescue's 18-63 m forward hop bypassed it: 169 of 303 audit gains)
    local callerSkip = skipGate      -- the gate's second stage passes true (the same-spot escape sets skipGate itself below)
    local retrying = false
    if R.GATE_FAIL_RETRY and type(R.gateRetry[i]) == 'number' then   -- (R.GATE_FAIL_RETRY) its gated landing failed: back where it stopped
        if os.clock() - (R.gateRetryT[i] or 0) > R.GATE_RETRY_S then R.gateRetry[i] = false   -- stale: this is a new stop, drop it as usual
        else
            progress = R.gateRetry[i]; reqProgress = progress; retrying = true; skipGate = true   -- (spent below, once the car has moved:
            center = ac.trackProgressToWorldCoordinate(progress, false) or center              -- a frame held for traffic keeps it)
        end
    end
    -- same-spot escape: dropped here before (twice within DROP_SAME_M)? go DROP_SKIP_M further on, past whatever it cannot take
    local spots = dropSpots[i]
    if spots and #spots >= 2 then
        local near = 0
        for _, sp in ipairs(spots) do if math.abs((sp - progress + 0.5) % 1 - 0.5) * trackLen < R.DROP_SAME_M then near = near + 1 end end
        if near >= 2 then
            progress = (progress + R.DROP_SKIP_M / trackLen) % 1
            skipGate = true      -- the gate would pull it straight back to the split - the chicane itself at Imola; one lap of AC's credit is the price
            center = ac.trackProgressToWorldCoordinate(progress, false)
            if not center then return false end
            if not escapeLogged[i] then escapeLogged[i] = true; pcall(function() ac.log(string.format('Verve: car %d dropped past its trouble spot (%.3f)', i, progress)) end) end   -- once per car
        end
    end
    -- (xlfix, 26 Nov) WRAP GUARD: a caller's forward stagger (the pile-up / lone-car rescue adds +0.004..+0.014 BEFORE the gate) that
    -- carried the landing past the timing line relative to the TRUE stop is gated from the true stop instead. The wrapped landing read
    -- as a sector-1 spot and skipped the gate: xl_imo_4 stopped at 0.9981, landed at 0.00367, and lost the lap (lapCount unchanged at
    -- the teleport). From the true stop, gate-first sends it back to split 1 (about 70% of a lap of road, the lap kept). Only an
    -- unwrapped move < -0.5 lap counts (a teleport never changes AC's lap count; see the order rule). The same-spot escape's
    -- skipGate is left alone: passing its corner is its point, and it pays the lap by design.
    local wrapGated = false   -- counted once, when the drop goes ahead (a held drop re-runs this every frame)
    if not skipGate and stopProgress and progress < stopProgress - 0.5 then
        progress = stopProgress
        center = ac.trackProgressToWorldCoordinate(progress, false)
        if not center then return false end
        wrapGated = true
    end
    local gated = false
    if R.GATE_MODE ~= 'off' and not skipGate then
        local gp
        gp, gated = gateSafe(sim, progress, i)
        if gated then
            if R.GATE_MODE == 'twostep' then
                -- touch down just before the split for a few physics frames, then the real drop follows (R.update)
                gateStage[i] = { progress = progress, center = center, force = force, t = os.clock() }
            end
            progress = gp
            center = ac.trackProgressToWorldCoordinate(progress, false)
            if not center then gateStage[i] = nil; return false end
        end
    end
    -- (0.16.8) RUNNING-ORDER RULE: never land ahead of a car that was ahead of this one in the race and is on the road within
    -- R.ORDER_RULE_M ahead of where it stopped; land just behind the rearmost such car instead (teleport audit 25 Nov: 303 of
    -- 4929 drops gained 1-8 places, mostly past cars still stuck in the same lap-0 pile-up).
    local orderMoved = false
    -- (25 Nov fix) never on a GATED landing: a set-back passes nobody, and with GATE_FIRST_M 10000 a set-back of more than half a
    -- lap read as a forward move under the old unsigned wrap (ghost run ghi_imo_1: car 6 sent from 0.851 to 0.886, past the last
    -- split, lap lost). fwd is the UNWRAPPED race-distance move now: a teleport never changes AC's lap count, so the landing is on
    -- the car's current lap and (landing - stop) is its true move in race order (> 0 = ahead). Any wrap reads a > 0.5-lap set-back
    -- as a forward move (tools/order_rule_test.py S3).
    if (R.ORDER_RULE_M or 0) > 0 and trackLen and trackLen > 0 and not gated then
        pcall(function()
            local me = ac.getCar(i); if not me then return end
            local fwd = (progress - reqProgress) * trackLen
            if fwd <= 0 then return end                                      -- not a forward landing: nothing to pass
            local rear = nil
            for j = 0, sim.carsCount - 1 do
                local o = j ~= i and ac.getCar(j)
                if o and not o.isInPitlane and (o.racePosition or 99) < (me.racePosition or 99) then
                    local d = ((o.splinePosition - reqProgress) % 1) * trackLen
                    if d > 0 and d <= R.ORDER_RULE_M and d < fwd and (not rear or d < rear) then rear = d end
                end
            end
            if rear then
                -- 30 m behind it (verve-47 review: the drop's 8 m/s push would reach a car stopped 10 m ahead); the moved landing
                -- then goes through the same dropSafe hold / force timings below as any drop
                local back = math.max(0, rear - 30)
                progress = (reqProgress + back / trackLen) % 1
                center = ac.trackProgressToWorldCoordinate(progress, false) or center
                orderMoved = true
            end
        end)
    end
    -- (0.16.9 draft, R.SPREAD_DROPS) SPREAD BEFORE DROP: forced drops skip dropSafe, so a pile-up's cars landed on one spot (ghi_imo_2:
    -- 3 cars within 4 m, 0.17 m centre gap; 2.8% of 2569 archived drops within a car length). If another car's drop in the last 3 s
    -- is within DROP_NEAR of this landing, step BACK (never ahead: the order rule still holds) by this car's STAGGER_BASE +
    -- hash01(i*17) * STAGGER_RANGE, up to 3 steps. Never back across the timing line (same lap count = a lap gained), and a gated
    -- landing never more than GATE_BACK_MAX behind its gate spot (it stays before the split). Car 0 (Reset my car): one step, only
    -- for another drop under 4.5 m.
    local spreadPend = nil   -- (rc2) the spread is logged and counted ONCE, when the drop goes ahead (a held drop re-runs this every frame)
    if R.SPREAD_DROPS and trackLen and trackLen > 0 then
        local rd, now = R.spreadRecent, os.clock()
        for k = #rd, 1, -1 do if now - rd[k].t > 3 then table.remove(rd, k) end end
        local p0, steps, why = progress, 0, nil
        local nearM, maxSteps = (i == 0) and 4.5 or DROP_NEAR * trackLen, (i == 0) and 1 or 3
        while steps < maxSteps do
            local hitCar = nil
            for _, d in ipairs(rd) do
                if d.i ~= i and math.abs((d.prog - progress + 0.5) % 1 - 0.5) * trackLen < nearM then hitCar = d.i; break end
            end
            if not hitCar then break end
            local np = progress - (STAGGER_BASE + hash01(i * 17) * STAGGER_RANGE)
            if np < 0 then why = 'line'; break end                                -- never back across the timing line
            if gated and p0 - np > GATE_BACK_MAX then why = 'gatecap'; break end  -- a gated landing stays before its split
            progress = np; steps = steps + 1; why = 'car ' .. hitCar
        end
        if steps > 0 then
            center = ac.trackProgressToWorldCoordinate(progress, false) or center
            spreadPend = { i = i, from = p0, to = progress, steps = steps, why = why }
        end
    end
    if not force and not dropSafe(sim, i, progress) then gateStage[i] = nil; if orderMoved and not R.orderHeldCar[i] then R.orderHeldCar[i] = true; R.orderHeldN = (R.orderHeldN or 0) + 1 end; return false end   -- (rc2) once per held drop, not per frame
    if force and R.DROP_SAFE_T > 0 and not callerSkip and not dropSafe(sim, i, progress) then   -- (not the gate's second stage)
        R.safeHold[i] = R.safeHold[i] or os.clock()          -- a forced drop still waits for the gap, but only so long
        if os.clock() - R.safeHold[i] < R.DROP_SAFE_HOLD then gateStage[i] = nil; return false end
    end
    R.safeHold[i] = nil
    if gated then R.gateMoves = R.gateMoves + 1 end     -- (counted once the drop actually goes ahead)
    -- forward direction from a CENTRED sample (a point behind -> a point ahead), which is far steadier
    -- than a tiny forward-only step and always points along the racing direction.
    local pB = ac.trackProgressToWorldCoordinate((progress - TANGENT_STEP) % 1, false)
    local p1 = ac.trackProgressToWorldCoordinate((progress + TANGENT_STEP) % 1, false)
    if not (pB and p1) then return false end
    local fx, fy, fz = p1.x - pB.x, p1.y - pB.y, p1.z - pB.z
    local flen = math.sqrt(fx * fx + fy * fy + fz * fz)
    if flen < 1e-4 then return false end
    fx, fy, fz = fx / flen, fy / flen, fz / flen
    -- The spline tangent gives the LINE the car should sit on, but its sign (which way is "forwards")
    -- can't be trusted -- on some tracks the track spline runs opposite to the racing direction, which
    -- is what dropped cars in facing BACKWARD. So flip it to match the direction this car was actually
    -- racing (recorded while it was up to speed). That's the ground truth for "forwards" here.
    -- Prefer the TRACK's voted direction (every car running forwards on the road agrees on it within
    -- seconds of the start); fall back to this car's own last forward heading only before the vote locks.
    if trackFwdSign ~= 0 then
        if trackFwdSign < 0 then fx, fy, fz = -fx, -fy, -fz end
    elseif lastFwd[i] and (fx * lastFwd[i].x + fy * lastFwd[i].y + fz * lastFwd[i].z) < 0 then
        fx, fy, fz = -fx, -fy, -fz
    end
    local dir = vec3(fx, fy, fz)
    -- Drop point: 2 m off the line toward the centre of the road. (An "edge of the road" drop was tried
    -- for one race -- 0 of 30 rejoined -- but the morning's 50-70 % rejoin rate was with this one.)
    local sx, sz = -fz, fx                                   -- level perpendicular to forward
    local a = vec3(center.x + sx * 2.0, center.y + 0.3, center.z + sz * 2.0)
    local b = vec3(center.x - sx * 2.0, center.y + 0.3, center.z - sz * 2.0)
    local pos = (math.abs(latOf(a)) <= math.abs(latOf(b))) and a or b   -- the roomier side (nearer track centre)
    -- Report honestly: if the physics call throws, this returns FALSE so callers don't count a repair or
    -- a "rejoin" that never happened. (setCarPosition sets orientation but NOT velocity, so a car sliding
    -- backward from its crash keeps that momentum -- we give it a small forward velocity so it sets off
    -- the right way and recovery just keeps it rolling.)
    -- Teleporting a car resets its tyres to AMBIENT temperature. The logs were unambiguous: on a 12 °C
    -- day, 56 of the last 56 repositioned cars re-crashed within 40 s -- they were set down on ice-cold
    -- rubber and spun at the very next corner, which is where the endless stuck -> reposition -> stuck
    -- loop came from. Tyres don't go cold in an instant, so snapshot each wheel's core temperature and
    -- put it back after the move: the car rejoins on the rubber it actually had.
    local temps, fuel0 = {}, nil
    pcall(function()
        local car = ac.getCar(i)
        if car and R.DROP_KEEP_FUEL and type(car.fuel) == 'number' and car.fuel > 0 then fuel0 = car.fuel end
        if car and car.wheels then
            for k = 0, 3 do
                local w = car.wheels[k]
                local t = w and (w.tyreCoreTemperature or w.tyreTemperature)
                if type(t) == 'number' and t > 0 then temps[k] = t end
            end
        end
    end)
    -- Move it with the AI-aware call. physics.setAICarPosition exists specifically for AI cars: it moves
    -- the AI DRIVER's state along with the body. The generic setCarPosition moved the car but left the
    -- AI driver behind: the 1 Hz traces after every drop showed the AI at full throttle in NEUTRAL at
    -- the rev limiter, hunting 1st <-> N, steering at full lock, for 20-30 s -- a driver that no longer
    -- knew where it was. Falls back to the generic call only if the AI one isn't available.
    -- THE API'S `dir` IS THE OPPOSITE OF THE CAR'S NOSE. Verified, not assumed: with the heading check
    -- below, 21 of 21 drops in one race read "backwards" (dot -1.00) when passed the forward direction,
    -- twice in a row, and every one faced forward once the direction was reversed. So the physics call gets
    -- the reversed vector; the push (velocity) stays along the true forward direction. The check below is
    -- kept as a safety net (and will log if a CSP build ever changes the convention).
    local apiDir = vec3(-fx, -fy, -fz)
    local okp = pcall(function()
        local moved
        if R.DROP_API == 'car' then moved = pcall(physics.setCarPosition, i, pos, apiDir)
        else moved = pcall(physics.setAICarPosition, i, pos, apiDir) end
        if not moved then physics.setCarPosition(i, pos, apiDir) end
        if not apiLogged then
            apiLogged = true
            pcall(function() ac.log('Verve: reposition uses ' .. (moved and 'physics.setAICarPosition' or 'physics.setCarPosition (AI variant unavailable)')) end)
        end
        physics.setCarVelocity(i, dir * 8.0)
        physics.setAIStopCounter(i, 0)               -- a teleport can re-trigger the AI's post-incident "brake and wait"
        pcall(physics.setAINoInput, i, false, false) -- and make sure the AI's input isn't in its "parked" state after the move
    end)
    local pt0 = pendingTemps[i]   -- dropped again inside the hold: the wheels now read the first teleport's 12 C reset
    if pt0 and os.clock() < pt0.untilT then temps = pt0.temps; fuel0 = pt0.fuel or fuel0 end   -- (and the tank from before the first move)
    if okp and (next(temps) ~= nil or fuel0) then
        applyTemps(i, temps)
        if fuel0 then pcall(physics.setCarFuel, i, fuel0) end   -- R.DROP_KEEP_FUEL: undo AC's reload of the tank
        pendingTemps[i] = { temps = temps, untilT = os.clock() + TEMP_HOLD, fuel = fuel0 }
    end
    if okp then
        if retrying then R.gateRetry[i] = false; hopeless[i] = nil end   -- (a hopeless mark from before the grant: the retry is judged instead)
        rejoinUntil[i] = os.clock() + REJOIN_RAMP            -- rejoin gently (see REJOIN_RAMP)
        for _, od in ipairs(drops) do if od.i == i and od.ok == nil and not od.void then od.void = true; R.dropVoid = R.dropVoid + 1 end end   -- (0.16) a new drop supersedes an unjudged
        -- older one for the same car: from here on that record's "progress" would be this teleport, not driving (review 2026-10-04)
        drops[#drops + 1] = { i = i, t = os.clock(), ok = nil, spl = progress, sus = maxSusp(ac.getCar(i)), tt = temps,
                              gs = gated and reqProgress or nil }   -- judged over the next DROP_JUDGE_T; gs = the stop spot of a gated drop
        R.dropPend[i] = os.clock()                     -- pending until judgeDrops rules (a later drop of this car re-stamps it)
        pendingDrop[i] = { pos = pos, dir = dir, apiDir = apiDir, t = os.clock(), tries = 0 }   -- verify its heading next frame
        R.dropN = R.dropN + 1
        if wrapGated then R.wrapGateN = (R.wrapGateN or 0) + 1 end   -- (xlfix) once per drop
        if orderMoved then R.orderMovedN = (R.orderMovedN or 0) + 1 end; R.orderHeldCar[i] = nil   -- (rc2) counted once, when the drop goes ahead
        R.spreadRecent[#R.spreadRecent + 1] = { i = i, t = os.clock(), prog = progress }   -- (SPREAD_DROPS) the landing actually used
        if spreadPend then   -- (rc2) once per drop: row 6 of the rc comparison logged one held drop's spread 154 times
            R.spreadN = R.spreadN + 1; R.spreadLog[#R.spreadLog + 1] = spreadPend
            pcall(function() ac.log(string.format('Verve: spread car %d from %.4f to %.4f (%d step(s), %s)', i, spreadPend.from, spreadPend.to, spreadPend.steps, tostring(spreadPend.why))) end)
        end
        if R.GHOST_REJOIN and i ~= 0 and R.ghostStart then R.ghostStart(i, 'drop') end   -- (0.16.8) ghosted rejoin
        if R.driveClear then R.driveClear(i, 'drop') end   -- (25 Nov fix) a drop ends any open Drive back episode (its caps never outlive it)
        dropCount[i] = (dropCount[i] or 0) + 1
        local sp = dropSpots[i] or {}; sp[#sp + 1] = reqProgress; if #sp > 6 then table.remove(sp, 1) end; dropSpots[i] = sp   -- the requested spot, not the gated one (2026-09-21)
    end
    return okp
end

-- (lean016) The per-car body is ONE closure for the whole session: it was a pcall(function() ... end) built per car per frame
-- (recovery allocated ~16 KB per frame in the owner-video repro, 3 Oct). Its inputs (the car, the sim, dt) and the active-car
-- count live in this do-block (nothing else in the file sees them); R.update is the only caller, once per frame. Body unchanged.
do
local i, sim, dt, active = 0, nil, 0, 0
local carBody = function()
            local car = ac.getCar(i)
            if not car then return end
            trackLaps(i, car)
            local gs = gateStage[i]
            if gs and os.clock() - gs.t > 0.25 then            -- a few physics frames after the touch-down before the split
                gateStage[i] = nil
                if not car.isRaceFinished then putBackOnLine(sim, i, gs.progress, gs.center, true, true) end   -- (0.16.1) never past the flag
            end
            -- Record which way EVERY car is racing (incl. a manually-driven player) while it's up to speed,
            -- so a reset -- the unstick button especially -- can face it the right way. Done before the
            -- AI-control gate, because the player's own car isn't AI-controlled while you drive it.
            -- ...but only while it's actually travelling FORWARDS on the road. A car sliding backwards out of
            -- a crash does 40 km/h too, and recording its heading then poisoned every later reset: the
            -- 07:38 race's player car was set down backwards three times in a row, and car 11 sat at one
            -- corner for 14 minutes being set down backwards, because each backwards roll re-poisoned it.
            -- Every valid sample also votes on the TRACK's spline direction (see trackFwdSign), which is
            -- what resets actually use: the convention is per track, not per car.
            if (car.speedKmh or 0) > MOVE_SPEED and car.look then
                local fwdOK = true
                pcall(function()
                    local v = car.velocity
                    if v then fwdOK = (v.x * car.look.x + v.y * car.look.y + v.z * car.look.z) > 0 end
                end)
                if fwdOK and math.abs(latOf(car.position)) < 1.0 then
                    lastFwd[i] = vec3(car.look.x, car.look.y, car.look.z)
                    if math.abs(fwdVotes) < FWD_VOTES_LOCK then
                        pcall(function()
                            local sp = car.splinePosition
                            if type(sp) ~= 'number' then return end
                            local pB = ac.trackProgressToWorldCoordinate((sp - TANGENT_STEP) % 1, false)
                            local p1 = ac.trackProgressToWorldCoordinate((sp + TANGENT_STEP) % 1, false)
                            if not (pB and p1) then return end
                            local d = (p1.x - pB.x) * car.look.x + (p1.y - pB.y) * car.look.y + (p1.z - pB.z) * car.look.z
                            if d > 0 then fwdVotes = fwdVotes + 1 elseif d < 0 then fwdVotes = fwdVotes - 1 end
                            if fwdVotes >= FWD_VOTES_MIN then trackFwdSign = 1 elseif fwdVotes <= -FWD_VOTES_MIN then trackFwdSign = -1 end
                        end)
                    end
                end
            end
            if not car.isAIControlled then return end
            if R.WET_TYRES and physics.setAIRainTyres and not car.isRaceFinished then   -- (0.16.1) nothing written past the flag
                local wet = 0
                pcall(function() wet = sim.rainWetness or sim.roadWetness or 0 end)
                local want = R.wetHint[i]
                if wet >= R.WET_ON then want = true elseif wet <= R.WET_OFF then want = false end
                if want ~= nil and want ~= R.wetHint[i] then
                    R.wetHint[i] = want
                    pcall(physics.setAIRainTyres, i, want)
                end
            end
            if R.STALL_RESTART and R.raceSession and not car.isInPitlane and not car.isRetired and not car.isRaceFinished then
                -- engine off on the road (a spin, AC's own stall): restart it where it stands, the drop is not needed
                if (car.rpm or 1000) < R.STALL_RPM then R.stallEngT[i] = (R.stallEngT[i] or 0) + dt else R.stallEngT[i] = 0 end
                if (R.stallEngT[i] or 0) > R.STALL_T then
                    R.stallEngT[i] = 0
                    if pcall(physics.setEngineRPM, i, R.STALL_IDLE) then
                        R.stallRestarts[i] = (R.stallRestarts[i] or 0) + 1; R.stallRestartN = R.stallRestartN + 1
                        if R.stallRestarts[i] <= 2 then pcall(function() ac.log(string.format('Verve: car %d engine restarted (%d)', i, R.stallRestarts[i])) end) end
                    end
                end
            end
            if car.isRaceFinished then                         -- past the flag: AC is taking it to the pits, whatever that looks like (Baku 2026-09-20)
                -- (0.16.1) a car mid rejoin ramp keeps its last throttle cap otherwise: hand it back once, then stop
                if rejoinUntil[i] then rejoinUntil[i] = nil; pcall(physics.setAIThrottleLimit, i, 1) end
                endRec(i); return
            end
            if parked[i] then return end                -- retired by us: sitting in its pit box, leave it be
            local pt = pendingTemps[i]
            if pt then
                if os.clock() < pt.untilT then
                    applyTemps(i, pt.temps)
                    if pt.fuel and math.abs((car.fuel or 0) - pt.fuel) > 0.5 then pcall(physics.setCarFuel, i, pt.fuel) end   -- a late reload, up or down
                else pendingTemps[i] = nil end
            end
            if rejoinUntil[i] and not parked[i] then   -- (0.15) never over a parked car's hold
                local lim = rampLimit(i)                      -- (returns 1 and clears itself when the ramp ends)
                pcall(function() physics.setAIThrottleLimit(i, lim); physics.setAIStopCounter(i, 0) end)   -- (and keep it un-parked while it rejoins)
            end
            -- VERIFY THE DROP'S HEADING. Cars kept being set down BACKWARDS at some corners even with a
            -- track-wide direction vote, so trust nothing: a beat after the move, read the car's actual nose
            -- against the direction we asked for. Backwards -> apply the move again; still backwards -> apply
            -- it with the direction REVERSED (whatever the API's convention, one of the two is right), and
            -- log which worked so the convention is known, not assumed.
            local pd = pendingDrop[i]
            if pd then
                local age = os.clock() - pd.t
                if age > 0.25 and pd.tries < 2 and car.look then
                    local d = car.look.x * pd.dir.x + car.look.y * pd.dir.y + car.look.z * pd.dir.z
                    if d < 0 then
                        pd.tries = pd.tries + 1
                        -- attempt 2: the API vector again (a transient); attempt 3: the opposite convention
                        local useDir = (pd.tries == 1) and pd.apiDir or pd.dir
                        pcall(function()
                            if R.DROP_API == 'car' or not pcall(physics.setAICarPosition, i, pd.pos, useDir) then physics.setCarPosition(i, pd.pos, useDir) end
                            physics.setCarVelocity(i, useDir * 8.0)
                            physics.setAIStopCounter(i, 0)
                        end)
                        R.dropFlips = R.dropFlips + 1
                        pcall(function() ac.log(string.format('Verve: car %d set down BACKWARDS (dot %.2f); attempt %d with dir %s', i, d, pd.tries + 1, pd.tries == 1 and 'as asked' or 'REVERSED')) end)
                        pd.t = os.clock()
                    else
                        if pd.tries > 0 then pcall(function() ac.log(string.format('Verve: car %d faces forward after attempt %d', i, pd.tries + 1)) end) end
                        pendingDrop[i] = nil
                    end
                elseif age > 2.0 then
                    pendingDrop[i] = nil
                end
            end
            -- GIVEN UP ON and still sitting there: park it (instant clear) rather than leave a frozen car
            if hopeless[i] and (car.speedKmh or 0) < STOP_SPEED and (os.clock() - hopeless[i]) > HOPELESS_T then parkInPits(i, 'hopeless'); return end   -- (read `spd` before its local: a nil global, error swallowed by the pcall - frozen cars, fixed 2026-09-20)
            local retired = false
            pcall(function() retired = (car.isRetired == true) end)
            if retired then
                -- count the ACTUAL retirement (any cause: our give-up, terminal, or AC itself), once per car.
                -- This is ground truth -- far more honest than counting our own "give up" decisions, which
                -- don't always end in a retirement.
                if not retiredMark[i] then retiredMark[i] = true; R.retiredCount = (R.retiredCount or 0) + 1 end
                endRec(i); return
            end
            local spd = car.speedKmh or 0
            if spd > MOVE_SPEED then
                hasMoved[i] = true; repaired[i] = nil; repairRecT[i] = nil   -- back racing: reset
                handedBack[i] = nil; reported[i] = nil                       -- genuinely moving again -> a future stop is a NEW episode
                episodeT[i] = nil
                rescueN[i] = nil; rescueWaitT[i] = nil; rescued[i] = nil   -- rescues are per EPISODE (a lap-8 crash gets them again)
                if R.SAFEHOLD_PER_EPISODE then R.safeHold[i] = nil end     -- (R1) so is the forced-drop gap wait
                hopeless[i] = nil
                -- A car doing racing speed is NOT in recovery, whatever the rejoin checks below say. Without
                -- this, a car that got going with traffic close behind ("danger") never handed back: recovery
                -- kept dragging the brake on a car at 180 km/h, its clock kept running, and after 45 s it was
                -- "rescued" -- teleported -- or parked mid-race. Up to speed = AC's AI owns it again.
                if spd > REJOIN_HANDBACK and (recT[i] or 0) > 0 then endRec(i) end
                if spd > 60 and R.gateRetry[i] then R.gateRetry[i] = false end   -- (GATE_FAIL_RETRY) racing again at the judge's rejoin speed: the
                -- retry was for THAT stop (40 km/h is a failing castle landing's own run; review 2026-09-28)
            end
            -- NOTE: we deliberately DO let a given-up car re-enter recovery. An earlier build stopped
            -- re-arming ("handed back to AC") and the data was unambiguous: far-off recoveries fell from
            -- 11/11 to 3/8 and retirements jumped 3 -> 7, because AC won't retire an upright car and
            -- so the abandoned ones just sat. The re-try loop is what actually gets cars back; the
            -- incident double-counting it used to cause is fixed separately (`reported` isn't cleared
            -- per attempt any more). `handedBack` is kept purely as a diagnostic flag.
            if car.isInPitlane then
                stuckT[i] = 0; endRec(i)
                -- STRANDED IN THE PIT LANE (crashed at the pit exit, wedged on the pit wall): give it a moment
                -- to sort itself out, protected; if it's still stuck after PIT_STUCK_T it's done -- let AC
                -- retire it. (Sending it back to its box to try again looped it into the parked cars next
                -- door for eight minutes.) In the BOX it's doing a stop: leave it alone.
                local inBox = false; pcall(function() inBox = (car.isInPit == true) end)
                -- LIMBO IN THE BOX: AC sent a damaged AI car to its box (its own damage-pit teleport) and then never
                -- retired it -- our protection blocks AC's retirement -- so it sat there "running" for 40 laps
                -- (Zandvoort + Silverstone GPs, 2026-09-14). A real stop is under a minute; longer than that in
                -- a race with laps on the board is a retirement: mark it so bookkeeping, feed and reports agree.
                if inBox and spd < STOP_SPEED and (car.lapCount or 0) >= 1 and car.isAIControlled and R.raceSession then
                    -- a stop is LIVE if anything is being done to the car: fuel going in, a compound change, or
                    -- fresh rubber (wear dropping). Fuel alone missed every tyre-only stop - a wet race is nothing
                    -- but tyre-only stops, and two healthy cars were retired mid-change (2026-09-22).
                    local fuel = car.fuel or 0
                    local cmp, wear = -1, 0
                    pcall(function()
                        cmp = car.compoundIndex or -1
                        if car.wheels then for k = 0, 3 do local w = car.wheels[k]; local tw = w and w.tyreWear; if type(tw) == 'number' and tw > wear then wear = tw end end end
                    end)
                    local working = (boxFuel[i] and fuel > boxFuel[i] + 0.01)
                        or (R.boxCmp[i] ~= nil and cmp ~= R.boxCmp[i])
                        or (R.boxWear[i] ~= nil and wear < R.boxWear[i] - 0.01)
                    if working then boxT[i] = 0 else
                        if (boxT[i] or 0) == 0 then R.boxSeenN = R.boxSeenN + 1 end
                        boxT[i] = (boxT[i] or 0) + dt
                    end
                    R.boxCmp[i] = cmp; R.boxWear[i] = wear   -- refuelling: the stop is live
                    boxFuel[i] = fuel
                    if boxT[i] > BOX_LIMBO_T and not R.NO_REPOSITION then   -- (rescueCrashed off) a car AC left in its box stays there, as stock
                        -- AC parked it here and forgot it (stock AC does this too: Baku 2026-09-24, Verve off,
                        -- 2 and 5 cars stranded). forceRecover repairs and puts it back on the racing line --
                        -- and unlike AC's resetCarState it does move a car out of the pit lane. Give it two
                        -- goes before accepting the car is done; a car that keeps ending up back in the box
                        -- is genuinely broken and parking it is then the honest outcome.
                        local tries = R.boxRescued[i] or 0
                        R.boxTryN = R.boxTryN + 1
                        -- (R2) `auto` is passed so forceRecover does not clear dropFailed on this AUTOMATIC
                        -- path; dropsAllowed is checked only when the switch is on, so OFF is byte-identical
                        -- to today. Both halves matter: the check stops the bypass, `auto` stops the erasure.
                        local okDrops = (not R.BOX_RESCUE_RESPECTS_DROPS) or dropsAllowed(i)
                        if R.BOX_RESCUE and tries < R.BOX_RESCUE_MAX and okDrops
                                and R.forceRecover(i, R.BOX_RESCUE_RESPECTS_DROPS) then
                            R.boxOkN = R.boxOkN + 1
                            R.boxRescued[i] = tries + 1
                            R.boxRescueN = (R.boxRescueN or 0) + 1
                        else
                            parkInPits(i, 'box_limbo')
                        end
                        boxT[i] = 0
                    end
                else
                    boxT[i] = 0; R.boxCmp[i] = nil; R.boxWear[i] = nil
                end
                -- (hasMoved: the grid slots by the pit wall count as "in the pit lane" -- a car waiting for the lights
                -- is not stuck. Zandvoort 2026-09-16: two healthy cars parked at the pit entry at the end of lap 0
                -- because this timer had filled up on the grid.)
                if not inBox and spd < STOP_SPEED and not terminalDamage(car) and hasMoved[i] and R.raceSession then
                    pitStuckT[i] = (pitStuckT[i] or 0) + dt
                    if not R.NO_REPOSITION then pcall(function() physics.preventAIFromRetiring(i) end) end
                    if pitStuckT[i] > PIT_STUCK_T then
                        -- Wedged at the pit exit (AC's own damage-pit teleport sent it out and it hit the exit
                        -- wall -- 07:05 race, car 16, 18 km/h of damage). It's a stuck car like any other: set it
                        -- on the track at its own progress, traffic-aware. Only if that's not available/failed
                        -- for long enough does it retire. (Parking it here left a "frozen" car in view for 7 min.)
                        if dropsAllowed(i) and (rescueN[i] or 0) < MAX_RESCUES then
                            local progress = car.splinePosition
                            local center = (type(progress) == 'number' and progress >= 0 and progress <= 1)
                                           and ac.trackProgressToWorldCoordinate(progress, false) or nil
                            if center and putBackOnLine(sim, i, progress, center, pitStuckT[i] > PIT_STUCK_T + RESCUE_FORCE_T) then
                                rescueN[i] = (rescueN[i] or 0) + 1; rescued[i] = true
                                repairBody(i, car)
                                pitStuckT[i] = 0
                            end
                        elseif pitStuckT[i] > PIT_STUCK_T + 40 then
                            parkInPits(i, 'pit_stuck')
                        end
                    end
                else
                    pitStuckT[i] = 0
                end
                return
            end
            pitStuckT[i] = 0                           -- not in the pit lane: the stuck-in-the-lane clock starts over
            if not hasMoved[i] then return end

            -- STOPPED ANYWHERE (a jam, a post-incident wait): AC retires an AI car that hasn't moved for
            -- ~20 s wherever it is -- one pileup took four HEALTHY cars that were simply queued behind the
            -- mess. Keep every stopped, non-wrecked car alive, and after a short (human) post-incident
            -- pause release AC's "brake and wait" so the queue can actually get going again.
            if R.CRASH_REPAIR and spd < STOP_SPEED and not terminalDamage(car) and not hopeless[i] then
                pcall(function() physics.preventAIFromRetiring(i) end)
                -- (AC's own post-incident "brake and wait" is left alone: releasing it early sent queued cars
                -- into each other. A car that's genuinely stuck reaches recovery below, which releases it then.)
            end

            -- LIMPING: a DAMAGED car that's still moving but crawling on-track drags the whole field down
            -- behind it. It never trips the stuck/recovery logic (it IS moving), so handle it here: after a
            -- short grace, give it a fresh body IN PLACE so it rejoins racing pace. Requires real damage
            -- (a big body impact), so it never fires on a healthy car just going slow through a corner; and
            -- not for a genuinely-wrecked (terminal) car, which should retire rather than be patched.
            -- clear the guard only once the body damage is actually GONE (below the trigger). If a re-body
            -- cleared it, the car no longer qualifies anyway; if the re-body didn't take, the damage stays
            -- high and the guard stays set -- so we re-body a given car at most ONCE per damage episode,
            -- never in a loop. (This is what turns the old runaway 180-360 count into a handful.)
            if effImpact(car, i) < LIMP_IMPACT then limpDone[i] = nil end
            -- (No upper speed gate: a damaged F1 car is "limping" at 180 km/h too. With the old < 100 km/h
            -- window fast classes never qualified, so their damage was never patched.)
            if R.CRASH_REPAIR and spd > STOP_SPEED
               and effImpact(car, i) >= LIMP_IMPACT and not limpDone[i] and not terminalDamage(car) then
                limpT[i] = (limpT[i] or 0) + dt
                if limpT[i] > LIMP_GRACE then
                    repairBody(i, car)
                    limpT[i] = 0
                    limpDone[i] = true
                    R.limpCount = (R.limpCount or 0) + 1
                end
            else
                limpT[i] = 0
            end

            R.suspLimp(i, car, spd, dt)

            local isActive = (recT[i] or 0) > 0
            if not isActive then
                if spd > STOP_SPEED then stuckT[i] = 0; return end
                stuckT[i] = (stuckT[i] or 0) + dt
                if stuckT[i] < STUCK_TIME then return end
            end

            -- Use car.splinePosition for the car's track progress -- AC tracks it reliably even when the
            -- car is flung far off into a runoff. Projecting the world position onto the spline (the old
            -- way) returns garbage for a deep-off car, which is exactly why those wrecks were judged
            -- "impossibly far" and skipped -- frozen off-track all race. Fall back to the projection only
            -- if splinePosition is somehow unavailable.
            local progress = car.splinePosition
            if type(progress) ~= 'number' or progress < 0 or progress > 1 then
                local tc = ac.worldCoordinateToTrack(car.position)
                progress = tc and tc.z
            end
            if type(progress) ~= 'number' or progress < 0 or progress > 1 then return end
            local center = ac.trackProgressToWorldCoordinate(progress, false)
            if not center then return end
            local nearDist = car.position:distance(center)
            if not isActive and nearDist > NEAR_MAX then return end
            -- ON the line and stopped: give AC's AI (and the queue around it) a while to sort itself out
            -- before we take over -- but DO take over eventually: a car parked on the line is never
            -- handled by AC (it just sits, then gets retired), and the backup bursts un-jam a locked knot.
            if not isActive and nearDist < 3.0 then
                -- Another STOPPED car right next to it = a knot (two cars that tapped and both braked, a
                -- heap). Neither AC's AI (won't drive into the other) nor our recovery driving (nudges them
                -- into each other) untangles a knot -- the 19:59 race was 100 s of that -- and leaving it
                -- to AC parked two cars side by side on the racing line for 32 s until the player arrived
                -- at 267 km/h (20:51). The ONE thing that has worked all day is the staggered reposition,
                -- so a knot goes straight to it after a short pause. A lone stopped car gets STUCK_ONLINE.
                local knotted = false
                for j = 0, sim.carsCount - 1 do
                    if j ~= i then
                        local oc = ac.getCar(j)
                        if oc and (oc.speedKmh or 0) < STOP_SPEED and oc.position:distance(car.position) < CLEAR_AROUND then
                            knotted = true; break
                        end
                    end
                end
                if knotted then
                    if (stuckT[i] or 0) < KNOT_T then return end
                    knot[i] = true
                elseif (stuckT[i] or 0) < STUCK_ONLINE then
                    return
                end
            end
            if nearDist > ABORT_DIST then giveUp(i); return end

            recT[i] = (recT[i] or 0) + dt
            episodeT[i] = (episodeT[i] or 0) + dt
            if not reported[i] then          -- log this incident's location for trouble-spot learning (once)
                reported[i] = true
                pcall(function() Troublespots.incident(car.splinePosition, Classes.keyOf(i), i) end)   -- (i: a chaos driver's own crash is muted)
            end
            -- Only hand a car back to AC's retirement once we've genuinely exhausted our options:
            -- either we already REPAIRED it and it STILL won't move after a good while (so it's wedged
            -- in geometry, not just damaged), or an absolute time backstop. Until then we keep blocking
            -- AC's retirement and working the car (backups, repair, driving it out).
            local exhausted = repaired[i] and repairRecT[i] and (recT[i] - repairRecT[i]) > POST_REPAIR_HOLD
            if knot[i] and (rescueN[i] or 0) >= MAX_RESCUES and not (R.retryLive(i) and dropsAllowed(i)) then knot[i] = nil end   -- no rescues left: drive it like any other
            if exhausted or recT[i] > GIVEUP_TIME or knot[i] then
                -- ONE rescue attempt before we EVER let a car retire (this is what breaks a pileup): if it
                -- isn't terminally wrecked, give it a fresh body and force it back onto the racing line at a
                -- STAGGERED point -- a per-car offset so a knot of wedged cars lands strung out over ~15-60 m
                -- instead of restacking on the same spot -- then restart recovery and KEEP protecting it from
                -- AC's retirement while it drives away. Cars in a heap get separated and rejoin, rather than
                -- all timing out together and mass-retiring.
                if R.CRASH_REPAIR and dropsAllowed(i) and ((rescueN[i] or 0) < MAX_RESCUES or R.retryLive(i)) and not terminalDamage(car) then
                    -- Traffic-aware: wait (protected) for a gap before dropping it on the line, and only
                    -- FORCE the drop after RESCUE_FORCE_T. A forced drop straight in front of a car arriving
                    -- at 150 km/h wrecked both of them.
                    rescueWaitT[i] = (rescueWaitT[i] or 0) + dt
                    local stagger = (progress + STAGGER_BASE + hash01(i * 17) * STAGGER_RANGE) % 1
                    local sc = ac.trackProgressToWorldCoordinate(stagger, false)
                    if putBackOnLine(sim, i, stagger, sc or center, rescueWaitT[i] > RESCUE_FORCE_T, nil, progress) then   -- (0.16.9) true stop for the order rule
                        rescueN[i] = (rescueN[i] or 0) + 1; rescued[i] = true; rescueWaitT[i] = nil; knot[i] = nil
                        repairBody(i, car)
                        releaseControls(i)                            -- the drop hands the car to AC's AI: give it the controls
                        recT[i] = 0; repaired[i] = nil; repairRecT[i] = nil
                        stallRef[i] = nil; stallT[i] = nil; backupT[i] = nil
                    else
                        pcall(function() physics.preventAIFromRetiring(i); physics.setAIStopCounter(i, 0) end)
                    end
                    return
                end
                -- rescue already spent: is it genuinely hopeless? Only once we've been working this car
                -- for PARK_TIME straight (across every retry) or it's wrecked do we park it in the pits.
                -- Otherwise hand it back and let recovery re-arm -- most cars DO get away on a retry.
                -- (A build that parked here on the first exhaustion retired 12 of 18 cars in three laps.)
                -- Wrecked or worked-on-for-ages: retire it. Otherwise hand it back to AC's AI unprotected --
                -- if it can drive off, it will; if it can't, AC retires it in ~20 s. (Retiring every car whose
                -- reposition failed cost six lightly-damaged cars in one race.)
                if terminalDamage(car) then parkInPits(i, 'terminal_' .. terminalDamage(car))
                elseif (episodeT[i] or 0) > PARK_TIME then parkInPits(i, 'park_time')
                else hopeless[i] = hopeless[i] or os.clock(); giveUp(i) end
                return
            end
            active = active + 1

            -- TERMINAL DAMAGE: a genuinely massive shunt ends the car, just like real life. Don't fight
            -- to save it -- stop here so we quit blocking AC and it retires, and we don't waste a wing on
            -- it. (Body damage clears when we repair, so this only ever catches the ORIGINAL big hit,
            -- never a car we've already fixed and sent back out.)
            if R.CRASH_REPAIR and terminalDamage(car) then parkInPits(i, 'terminal_' .. terminalDamage(car)); return end

            -- REPEAT OFFENDER: a car we've already patched up many times that keeps wrecking itself is,
            -- realistically, a broken car -- in real racing it would retire. Stop saving it and let it go,
            -- so it clears the track instead of crash-looping all race (finishing 10+ laps down and piling
            -- up traffic). This is what brings retirements up from zero to a realistic handful, and it
            -- self-scales: a clean track rarely triggers it, a crash-heavy one retires its worst few.
            if R.CRASH_REPAIR and (repairN[i] or 0) >= REPAIR_GIVEUP then parkInPits(i, 'repeat'); return end

            -- HIJACK AC's retirement: while we're working this car, stop AC retiring it and release
            -- its post-incident "brake and wait" so it (and our recovery) can move. We keep calling
            -- these every frame it's in recovery; the moment recovery gives up (GIVEUP_TIME) we stop,
            -- and only THEN does AC retire it -- so retirements become the few genuinely hopeless cars.
            if R.CRASH_REPAIR and not hopeless[i] then
                pcall(function() physics.preventAIFromRetiring(i); physics.setAIStopCounter(i, 0) end)
            end

            -- CRASH REPAIR (opt-in): after a severity-scaled penalty, give the car a fresh wing/body
            -- IN PLACE (setCarBodyDamage 0 -- no teleport, no pit, no fuel reset), so recovery's
            -- driving below can get it going. A car whose SUSPENSION is broken (genuinely too damaged)
            -- isn't fixed by this, stays crippled, and retires -- exactly "repair light, retire heavy".
            if R.CRASH_REPAIR and not repaired[i] and spd < REPAIR_SLOW then
                local penalty = clamp(REPAIR_BASE + effImpact(car, i) * REPAIR_PER_IMPACT, REPAIR_MIN, REPAIR_MAX)
                if recT[i] > penalty then
                    -- If it's OFF-track, it must actually be put back on the line to count as repaired --
                    -- a beached car can't drive out on gravel. If traffic blocks the drop this frame, we
                    -- DON'T mark it repaired (no false "rejoined"): we keep retrying next frames until the
                    -- spot is safe, and the give-up backstop forces it if a gap never comes.
                    -- A beached car can't drive out of the gravel, so it MUST be repositioned. Respect
                    -- traffic for the first few seconds (don't drop into a passing car), but after that
                    -- FORCE it back on the line -- otherwise, on a busy track, the traffic check never
                    -- clears and the car sits off-track the whole race (the "ran off, never rejoined" bug).
                    -- Each reposition counts as a repair, so a car that keeps going off hits the
                    -- repeat-offender limit and retires cleanly -- no car is ever left in limbo.
                    local offTrack = nearDist > REPOSITION_FAR or (nearDist > 3.0 and math.abs(latOf(car.position)) > OFF_LAT)
                    local forceIt = recT[i] > penalty + 6
                    -- an off-track car that may not be repositioned goes back to AC's AI unprotected: it
                    -- drives out if it can (shallow run-off), else AC retires it
                    if offTrack and not dropsAllowed(i) then hopeless[i] = hopeless[i] or os.clock(); giveUp(i); return end
                    -- (0.16.8) DRIVE BACK: an off-track car drives itself back (assisted) instead of being teleported; after a
                    -- give-up it falls through to ONE reposition below (R.driveFailed), then AC as before.
                    -- (25 Nov fix) an OPEN episode keeps running on the road too (it used to stop being called once the car was on the
                    -- road, so it was never closed: tow_imo_1 left 6 cars 'drive-capped' for the rest of the race)
                    if (offTrack or (R.driveOpen and R.driveOpen(i))) and R.MODE == 'drive' and i ~= 0 and not R.driveFailed[i] then   -- AI only: car 0 is never in Drive back
                        local res = R.driveBack(sim, i, car, progress, nearDist, dt)
                        if res == 'driving' then return end
                        if res == 'done' then offTrack = false end   -- back on the road under its own power: repaired in place below
                    end
                    local placed = (not offTrack) or putBackOnLine(sim, i, progress, center, forceIt)
                    if placed then
                        repairBody(i, car)   -- fresh wing/body, in place
                        repaired[i] = true
                        repairRecT[i] = recT[i]                              -- mark when we repaired, for the give-up logic
                        R.repairedCount = (R.repairedCount or 0) + 1
                        -- per-car tally for the repeat-offender retirement -- counting INCIDENTS, not retries: a
                        -- car patched three times while it's still in the same pileup had ONE crash. (Counting
                        -- retries hit the limit inside 90 s and parked four cars from a single lap-1 heap.)
                        local lastSpl = lastRepairSpl[i]
                        local trav = lastSpl and math.abs(progress - lastSpl) or 1
                        if trav > 0.5 then trav = 1 - trav end
                        local nowc = os.clock()
                        if not lastSpl or trav > REPAIR_NEW_SPOT or (nowc - (lastRepairT[i] or 0)) > REPAIR_NEW_T then
                            repairN[i] = (repairN[i] or 0) + 1
                        end
                        lastRepairSpl[i] = progress; lastRepairT[i] = nowc
                        stallRef[i] = nil; stallT[i] = nil; backupT[i] = nil  -- fresh start for recovery driving
                    end
                end
            end
        end
function R.update(dt_)
    dt = dt_
    if not R.ENABLED then R.count = 0; return end
    local ok, sim_ = pcall(ac.getSim)
    if not ok or not sim_ then return end
    sim = sim_
    if os.clock() < R.settleUntil then R.count = 0; return end   -- a new session's first frames are the old one's (R.SETTLE_S)
    active = 0
    if not scaled then scaled = true; pcall(function() scaleToTrack(sim.trackLengthM) end) end   -- per-track distances (self-heals after a hot-reload)
    if #drops > 0 or (R.dropsOff and R.DROP_REARM_S > 0 and R.DROP_RATE_V2) then pcall(judgeDrops, os.clock()) end   -- (R.DROP_REARM_S) the re-arm needs a tick with no drops left
    if R.DROP_FAIL_CLEAR then pcall(R.clearFailedDrops) end
    pcall(function() R.raceSession = (sim.raceSessionType == ac.SessionType.Race) end)
    if R.pointToPoint == nil then      -- once per session: a hill climb / touge has no lap to rejoin and its finish is a stop
        R.pointToPoint = false
        pcall(function()
            local a = ac.trackProgressToWorldCoordinate(0.0, false); local b = ac.trackProgressToWorldCoordinate(0.995, false)
            if a and b and a:distance(b) > 300 then R.pointToPoint = true; ac.log('Verve: point-to-point track - recovery stands down') end
        end)
    end
    if not overridesCleared then
        -- After a (re)load our per-car tables are empty but the limits we set on the PHYSICS side persist: a
        -- car mid throttle-ramp would stay at 40% throttle for the rest of the race. Clear them all once.
        overridesCleared = true
        for i = 0, sim.carsCount - 1 do
            pcall(function()
                local c = ac.getCar(i)
                if c and c.isAIControlled and not c.isRetired and not c.isRaceFinished then physics.setAIThrottleLimit(i, 1); physics.setAITopSpeed(i, 1e9); physics.setAIStopCounter(i, 0) end   -- (0.16.1) never a cooldown-lap car
            end)
            overriding[i] = true; releaseControls(i)      -- and any stale control override from before the (re)load
        end
    end
    if R.pointToPoint then R.count = 0; return end
    for i_ = 0, sim.carsCount - 1 do          -- includes the player's car WHEN it's under AI control (Ctrl+C)
        i = i_
        local ok, err = pcall(carBody)
        if not ok then                                  -- (R.errN) was discarded: a car could skip recovery silently
            R.errN = R.errN + 1
            if not R.errFirst then R.errFirst = 'car ' .. tostring(i_) .. ': ' .. tostring(err) end
            if R.onError then R.onError('recovery.carBody', err) end
        end
    end
    R.count = active
end
end   -- (lean016) the recovery update do-block

-- SUSPENSION LIMPER (harness A/B: R.SUSP_LIMP > 0 = the suspension damage, 0..1, that counts). Re-bodying never fixes
-- suspension, so a car with a broken corner crawls at 30 km/h on the racing line for the rest of the race (Barcelona
-- F1, 3 of 12 sprints on 2026-09-17, one for 344 s). A real driver limps to the pits for repairs or parks it: after
-- SUSP_LIMP_T seconds below SUSP_LIMP_SPD with that damage, ask AC for a pit stop (AC repairs it there and it rejoins);
-- still crawling on track SUSP_PIT_T later, retire it as a suspension DNF. Everything lives on R (R.update is at the
-- upvalue limit).
R.SUSP_LIMP = 0; R.SUSP_LIMP_T = 20.0; R.SUSP_LIMP_SPD = 60.0; R.SUSP_PIT_T = 90.0
R.BOX_RESCUE = true        -- a car AC abandoned in its box is repaired and put back on track...
R.BOX_RESCUE_MAX = 2       -- ...at most this many times, then it is parked for real
-- (item 11 R2, 2026-10-22) ON makes the AUTOMATIC box rescue respect the drop bars. OFF is today's behaviour.
-- The bug is subtler than "a missing check": R.forceRecover is the MANUAL unstick, and it clears dropFailed[i]
-- on purpose - "a manual unstick is the driver's call: always allowed". The box rescue is automatic and reuses
-- that function, so it inherits a bypass meant for a human: R.dropsOff is ignored, DROP_MAX_PER_CAR is ignored,
-- and dropFailed is not merely skipped but CLEARED, which silently re-arms automatic drops for a car that had
-- already failed one. Compare :987, :1114 and :1188, which all gate on dropsAllowed(i).
-- DEFAULT OFF per decision 0027: it changes on-track outcomes and races are held, so the gating cells decide.
-- Note the direction of risk if it is turned ON: fewer rescues means more cars parked in their box, so this is
-- NOT obviously an improvement - it trades a bypassed user setting for retirements, which is exactly the kind
-- of trade the Monza and Spa cells exist to price.
R.BOX_RESCUE_RESPECTS_DROPS = false
R.boxRescued = {}          -- per-car rescue count
R.boxSeenN = 0             -- cars seen stationary in their own box (the condition that starts the timer)
R.boxTryN = 0              -- rescues attempted
R.boxOkN = 0               -- rescues that returned success
R.boxRescueN = 0           -- session tally (diagnostics)
R.suspT = {}; R.suspPit = {}; R.suspPitCount = 0
R.SUSP_FIX = 0.10          -- DEFAULT 0.15.2 (0.14.4: 0.25 - RSS 2026 cars at Bahrain crawled 6-20 min on 0.17, 1 Oct; 0.10 cut it to 3 min,
                           -- crawl DNFs 2 -> 0, both PCs' suites not worse). >0: a car crawling on suspension damage >= this for SUSP_FIX_T s is REPAIRED where it is (all
R.SUSP_FIX_T = 15.0        -- damage; its own fuel and tyre temperatures kept) and asked to pit. Owner's idea, 2026-09-25: Baku
R.suspFixN = 0             -- cars at 0.30-0.49 ran at a median 30 km/h for the rest of the race. 0 = off.
R.SUSP_FIX_MAX = 2         -- repairs per car per race; the next crawl retires it (a corner that keeps breaking is done)
R.SUSP_FIX_PIT = false     -- also ask a repaired car to pit once (off: at Baku the pit lane lost lap counts and parked a car)
R.suspFixCar = {}; R.suspOwe = {}   -- per-car repair count; the owed pit stop { crossed = bool } until the car passes the line
function R.suspLimp(i, car, spd, dt)
    if (R.SUSP_LIMP <= 0 and R.SUSP_FIX <= 0) or parked[i] or R.NO_REPOSITION then return end   -- (rescueCrashed off) no fix, no park
    local owe = R.suspOwe[i]
    if owe then                                              -- one stop, not one per lap: cancel once the line is behind it
        local sp = car.splinePosition or 0.5
        if sp > 0.8 then owe.near = true elseif owe.near and sp < 0.2 then owe.crossed = true end
        if owe.crossed and sp > 0.15 and sp < 0.5 and not car.isInPitlane then
            pcall(physics.setAIPitStopRequest, i, false); R.suspOwe[i] = nil
        end
    end
    if car.isInPitlane then R.suspT[i] = 0; return end
    local thr = (R.SUSP_FIX > 0) and R.SUSP_FIX or R.SUSP_LIMP
    if maxSusp(car) >= thr and spd > STOP_SPEED and spd < R.SUSP_LIMP_SPD then
        R.suspT[i] = (R.suspT[i] or 0) + dt
    elseif spd >= R.SUSP_LIMP_SPD + 20 then
        R.suspT[i] = 0
    end
    local t = R.suspT[i] or 0
    if R.SUSP_FIX > 0 and R.REPAIR_BODY ~= false then       -- repair on track (no teleport), then one pit stop
        if t > R.SUSP_FIX_T then
            R.suspT[i] = 0
            local fuel, temps, sus = nil, {}, maxSusp(car)
            local n = (R.suspFixCar[i] or 0) + 1; R.suspFixCar[i] = n
            if n > R.SUSP_FIX_MAX then
                pcall(function() ac.log(string.format('Verve: car %d suspension %.2f broke again after %d repairs: retired', i, sus, n - 1)) end)
                parkInPits(i, 'susp_fix'); return
            end
            pcall(function()
                fuel = car.fuel
                for k = 0, 3 do local w = car.wheels and car.wheels[k]; local tc = w and (w.tyreCoreTemperature or w.tyreTemperature); if type(tc) == 'number' and tc > 0 then temps[k] = tc end end
            end)
            local pt0 = pendingTemps[i]                          -- repaired inside a drop's hold: the wheels read the 12 C reset
            if pt0 and os.clock() < pt0.untilT then temps = pt0.temps; fuel = pt0.fuel or fuel end   -- (DROP_KEEP_FUEL: the drop's tank)
            if pcall(physics.resetCarState, i, 1.0) then
                if type(fuel) == 'number' and fuel > 0 then pcall(physics.setCarFuel, i, fuel) end   -- resetCarState refuels: keep its own
                if next(temps) ~= nil then applyTemps(i, temps); pendingTemps[i] = { temps = temps, untilT = os.clock() + TEMP_HOLD, fuel = R.DROP_KEEP_FUEL and fuel or nil } end
                pcall(function() physics.setAIStopCounter(i, 0) end)
                dmgBase[i] = 0                                  -- resetCarState clears car.damage: the baseline is zero
                if R.SUSP_FIX_PIT then                          -- one stop (cancelled past the line); off by default
                    pcall(physics.setAIPitStopRequest, i, true)
                    R.suspOwe[i] = { near = (car.splinePosition or 0) > 0.8 }
                end
                R.suspFixN = R.suspFixN + 1
                pcall(function() ac.log(string.format('Verve: car %d suspension %.2f, crawling %.0f s: repaired on track%s', i, sus, t, R.SUSP_FIX_PIT and ', asked to pit' or '')) end)
            end
        end
        return
    end
    if not R.suspPit[i] and t > R.SUSP_LIMP_T then
        R.suspPit[i] = os.clock(); R.suspPitCount = (R.suspPitCount or 0) + 1
        pcall(physics.setAIPitStopRequest, i, true)
        pcall(function() ac.log(string.format('Verve: car %d suspension %.2f, crawling %.0f s: to the pits for repairs', i, maxSusp(car), t)) end)
    elseif R.suspPit[i] and t > R.SUSP_LIMP_T and os.clock() - R.suspPit[i] > R.SUSP_PIT_T then
        pcall(function() ac.log(string.format('Verve: car %d never made the pits on broken suspension: retired', i)) end)
        parkInPits(i, 'susp_limp')
    end
end

function R.reset()
    R.spreadRecent = {}; R.spreadN = 0; R.spreadLog = {}; R.orderHeldCar = {}   -- (SPREAD_DROPS; rc2 order counters) per session
    R.wrapGateN = 0   -- (xlfix) wrap-guard drops this session
    if R.ghostEndAll then R.ghostEndAll('reset') end   -- (0.16.8) failsafe: no ghost survives a session reset
    if R.driveClearAll then R.driveClearAll('reset') end   -- (0.16.8) failsafe: no Drive back cap survives a reset
    R.holdT = {}
    R.settleUntil = os.clock() + R.SETTLE_S     -- see R.SETTLE_S: the next frames are still the old session's
    R.boxRescued = {}; R.boxRescueN = 0; R.boxSeenN = 0; R.boxTryN = 0; R.boxOkN = 0; R.safeHold = {}
    R.suspT = {}; R.suspPit = {}; R.suspPitCount = 0; R.suspFixN = 0; R.suspFixCar = {}; R.suspOwe = {}
    R.errN = 0; R.errFirst = nil   -- (R.errN) per SESSION, matching how Verve.lua zeroes luaErrors
    R.pointToPoint = nil
    boxT = {}; boxFuel = {}
    ownLaps, ownSpline = {}, {}
    hasMoved, stuckT, recT = {}, {}, {}
    lastFwd = {}
    fwdVotes, trackFwdSign = 0, 0
    steerSign, lastErr, checkT = {}, {}, {}
    stallRef, stallT, backupT, backupSign, backupN = {}, {}, {}, {}, {}
    repaired, repairRecT = {}, {}
    limpT = {}
    limpDone = {}
    repairN = {}
    rescued = {}
    handedBack = {}
    retiredMark = {}
    reported = {}
    parked = {}
    R.parkWhy, R.parkDmg, R.parkSusp, R.parkLap = {}, {}, {}, {}
    dmgBase = {}
    episodeT = {}; R.boxCmp = {}; R.boxWear = {}
    pendingTemps = {}
    lastRepairSpl = {}
    rescueN, rescueWaitT = {}, {}
    rejoinUntil = {}
    pitStuckT = {}
    dangerT = {}
    knot = {}
    lastRepairT = {}
    for i in pairs(overriding) do releaseControls(i) end   -- hand every car's controls back at a session change
    overridesCleared = false     -- and release every throttle / top-speed / stop-counter hold on the next update (they persist across sessions)
    drops = {}; dropFailed = {}; hopeless = {}; pendingDrop = {}; R.gateRetry = {}; R.gateRetryT = {}; R.dropPend = {}
    dropCount, dropSpots, escapeLogged = {}, {}, {}
    R.stallEngT, R.stallRestarts = {}, {}; R.stallRestartN = 0
    R.wetHint = {}
    R.dropN, R.dropOK, R.dropsOff, R.dropFlips, R.gateMoves = 0, 0, false, 0, 0
    R.dropVoid = 0
    R.dropFailN, R.dropFailClear = 0, 0
    R.rateOK, R.rateN = 0, 0
    gateStage = {}
    scaled = false
    R.count = 0; R.repairedCount = 0; R.limpCount = 0; R.retiredCount = 0
end

-- top-speed cap for a car that was just set back on the track (1e9 = none); racecraft combines it with
-- its yellow-flag cap, since both write physics.setAITopSpeed
function R.rampCap(i)
    if rejoinUntil[i] and rampLimit(i) < 1 then return RAMP_TOPSPEED end
    return 1e9
end

-- body damage SINCE the car's last repair (km/h of impact) -- what the other modules should react to
function R.damageOf(i)
    local car = ac.getCar(i)
    if not car then return 0 end
    return effImpact(car, i)
end

-- per-car recovery state for the diagnostics log (never used for decisions)
-- (0.15) a car Verve retired must STAY retired. The one-off hold in parkInPits did not survive: back on track, racecraft's
-- throttle management reset the limit to 1 and the car raced out at 188 km/h (tu15_off_1, mv29_m2_on_1, 30 Sep). Verve.lua now
-- skips racecraft for a parked car and calls this every frame; it re-applies the hold twice a second until AC retires the car.
R.PARK_HOLD = true
R.holdT = {}   -- (reset by R.reset)
function R.isParked(i) return parked[i] == true end
function R.holdParked(i, car)
    if not R.PARK_HOLD or (car and car.isRetired) then return end
    local now = os.clock()
    if now - (R.holdT[i] or 0) < 0.5 then return end
    R.holdT[i] = now
    pcall(function() physics.setAIThrottleLimit(i, 0); physics.setAITopSpeed(i, 0); physics.setAIStopCounter(i, 36000) end)
end
function R.stateOf(i)
    return {
        rec = (recT[i] or 0) > 0, recT = recT[i] or 0, repairN = repairN[i] or 0, laps = R.lapsOf(i),
        rescued = rescued[i] == true, handedBack = handedBack[i] == true, limpDone = limpDone[i] == true,
        parked = parked[i] == true, dmgBase = dmgBase[i] or 0, episodeT = episodeT[i] or 0,
        rescueN = rescueN[i] or 0, ramp = rampLimit(i), dropFailed = dropFailed[i] == true,
        parkWhy = R.parkWhy[i], parkDmg = R.parkDmg[i] or 0, parkSusp = R.parkSusp[i] or 0, parkLap = R.parkLap[i] or 0,
        dropPending = R.dropPend[i] ~= nil and os.clock() - R.dropPend[i] < 30,   -- (30 = DROP_JUDGE_T: bounded even if the judge never runs)
    }
end

-- MANUAL "unstick my car" -- fired by a UI button, not the auto loop. Repairs the car's body, force-
-- places it back on the racing line at its current progress facing forward (with the small forward push
-- so it sets off cleanly), and clears its recovery state so nothing fights the reset. Does NOT touch fuel.
-- Meant to be pressed while stuck (a retired car can't be brought back). Returns true if it repositioned.
-- `auto` (item 11 R2): true when an AUTOMATIC path called this, which suppresses the dropFailed clear below.
-- The manual unstick passes nothing, so the driver's button keeps its deliberate bypass.
function R.forceRecover(i, auto)
    if type(i) ~= 'number' or i < 0 then return false end
    local ok, sim = pcall(ac.getSim)
    if not ok or not sim then return false end
    if not auto and sim.isInMainMenu then return false end   -- (0.16.6) a manual press on the pre-session / setup screen: the session has not started, leave the car in its box
    local done = false
    pcall(function()
        local car = ac.getCar(i); if not car then return end
        -- Same reliable progress source as the automatic path (splinePosition works even deep off-track);
        -- the old world-projection returned garbage for a beached car.
        local progress = car.splinePosition
        if type(progress) ~= 'number' or progress < 0 or progress > 1 then
            local tc = ac.worldCoordinateToTrack(car.position); progress = tc and tc.z
        end
        if type(progress) ~= 'number' or progress < 0 or progress > 1 then return end
        local center = ac.trackProgressToWorldCoordinate(progress, false); if not center then return end
        -- Repositions onto the racing line at the car's progress -- crucially, this DOES move a car out
        -- of the pit lane (AC's own resetCarState just repairs in place and leaves it stuck in the pits).
        repairBody(i, car)
        local gr = R.gateRetry[i]
        if type(gr) == 'number' then R.gateRetry[i] = false end   -- (GATE_FAIL_RETRY) a forced move is HERE, never the retry spot (review 2026-09-28)
        done = putBackOnLine(sim, i, progress, center, true)   -- honest: false if the physics call failed
        if not done and type(gr) == 'number' then R.gateRetry[i] = gr end   -- nothing moved (held for traffic): the retry still stands
        overriding[i] = true; releaseControls(i)             -- whatever we last wrote to its controls, let go
        recT[i] = nil; stuckT[i] = nil; repaired[i] = nil; repairRecT[i] = nil
        rescued[i] = nil; handedBack[i] = nil; limpT[i] = nil; limpDone[i] = nil; hasMoved[i] = true
        if not auto then dropFailed[i] = nil end              -- a MANUAL unstick is the driver's call: always allowed.
                                                              -- (R2) an automatic caller must not erase the bar.
        if parked[i] then     -- un-park: release the brake/throttle hold we put on a car we retired
            parked[i] = nil
            pcall(function() physics.setAIStopCounter(i, 0); physics.setAIThrottleLimit(i, 1); physics.setAITopSpeed(i, 1e9) end)   -- (and R.holdParked's top-speed cap)
        end
    end)
    return done
end

-- ===================================================================================================================
-- (0.16.8) Drive back and the ghosted rejoin. Owner-approved recovery plan, 25 Nov 2026 (design note
-- pc2/recovery_modes_design_note_20261125.md). State lives here, outside carBody, so carBody's upvalue count is unchanged.
-- ===================================================================================================================
R.driveFailed = {}
local DB, GH = {}, {}       -- Drive back episodes, ghosted cars (until = os.clock())
function R.driveClear(i, why)
    local st = DB[i]
    if st then
        DB[i] = nil
        pcall(function() physics.setAITopSpeed(i, 1e9); physics.setAIThrottleLimit(i, 1) end)
        -- recovery ended at racing speed (endRec at REJOIN_HANDBACK) during a Drive back episode: it drove itself back
        if why == 'endRec' then R.driveOkN = (R.driveOkN or 0) + 1; if R.GHOST_REJOIN and i ~= 0 then R.ghostStart(i, 'drive') end end
        pcall(function() ac.log(string.format('Verve: drive back car %d end (%s) after %.1f s', i, tostring(why), st.t or 0)) end)
    end
    if why == 'endRec' or why == 'reset' then R.driveFailed[i] = nil end
end
-- one frame of a Drive back episode: 'driving' (keep going), 'done' (on the road and moving), 'gaveup' (fall back)
function R.driveBack(sim, i, car, progress, nearDist, dt)
    local st = DB[i]
    if not st then
        st = { t = 0, best = nearDist, bestT = 0, hold = 0 }; DB[i] = st; R.driveN = (R.driveN or 0) + 1
        repairBody(i, car)   -- repaired in place at the start (R.REPAIR_BODY = the user's repairOnTrack), then it drives back
        pcall(function() ac.log(string.format('Verve: drive back car %d start, %.0f m from the line', i, nearDist)) end)
    end
    st.t = st.t + (dt or 0)
    if nearDist < st.best - 1.0 or (car.speedKmh or 0) > 5 then st.best = math.min(st.best, nearDist); st.bestT = st.t end   -- (25 Nov) moving counts as progress on the road
    if (st.t - st.bestT) > R.DRIVE_NOPROG_S or st.t > R.DRIVE_MAX_S then
        R.driveClear(i, 'gaveup'); R.driveFailed[i] = true; R.driveGaveUpN = (R.driveGaveUpN or 0) + 1
        return 'gaveup'
    end
    local onRoad = nearDist <= 3.0 or math.abs(latOf(car.position)) <= 1.0
    if onRoad and (car.speedKmh or 0) >= REJOIN_HANDBACK then
        R.driveClear(i, 'done'); R.driveOkN = (R.driveOkN or 0) + 1
        if R.GHOST_REJOIN and i ~= 0 then R.ghostStart(i, 'drive') end
        return 'done'
    end
    pcall(function()
        physics.preventAIFromRetiring(i); physics.setAIStopCounter(i, 0)
        if onRoad then   -- (25 Nov fix) on the road: release AC's hold every frame and lift the Drive back throttle limit
            pcall(physics.setAINoInput, i, false, false); physics.setAIThrottleLimit(i, 1); physics.setAITopSpeed(i, 1e9); return
        end
        physics.setAIThrottleLimit(i, R.DRIVE_THROTTLE)
        -- traffic check at the edge: hold while a car behind would reach the merge (dropSafe), at most DRIVE_HOLD_MAX_S
        if nearDist <= R.DRIVE_EDGE_M and not onRoad and st.hold < R.DRIVE_HOLD_MAX_S and not dropSafe(sim, i, progress) then
            st.hold = st.hold + (dt or 0); physics.setAITopSpeed(i, 0)
        else
            physics.setAITopSpeed(i, onRoad and 1e9 or R.DRIVE_CAP_KMH)
        end
    end)
    return 'driving'
end
function R.ghostStart(i, why)
    if not R.GHOST_REJOIN or i == 0 then return end
    local ok = pcall(physics.disableCarCollisions, i, true)
    if ok then GH[i] = { t0 = os.clock(), why = why }; R.ghostN = (R.ghostN or 0) + 1; pcall(function() ac.log(string.format('Verve: ghost car %d on (%s)', i, tostring(why))) end) end
end
function R.ghostEnd(i, why)
    if GH[i] then local d = os.clock() - GH[i].t0; GH[i] = nil; pcall(physics.disableCarCollisions, i, false); pcall(function() ac.log(string.format('Verve: ghost car %d off (%s) after %.1f s', i, tostring(why), d)) end) end
end
function R.ghostEndAll(why) for i in pairs(GH) do R.ghostEnd(i, why) end end
function R.driveOpen(i) return DB[i] ~= nil end   -- (25 Nov fix) carBody keeps an open episode running
function R.driveClearAll(why) for i in pairs(DB) do R.driveClear(i, why) end; for k in pairs(R.driveFailed) do R.driveFailed[k] = nil end end
local capsRepT = 0
-- every frame from Verve.lua (also while Verve is disabled): end a ghost on its timer, once clear, in the pit lane, or retired
function R.ghostTick()
    local now = os.clock()
    -- (0.16.8) Drive back caps end for a car that retired or entered the pit lane (endRec / park / give-up / reset clear the rest)
    for i in pairs(DB) do
        local c = ac.getCar(i)
        if not c or c.isRetired or c.isInPitlane then R.driveClear(i, 'tick') end
    end
    -- the smoke gate's evidence: which cars Verve still has capped or ghosted, every 30 s while any Verve recovery state exists
    if now - capsRepT > 30 and (R.driveN or R.ghostN) then
        capsRepT = now
        local a, b = {}, {}
        for i in pairs(DB) do a[#a + 1] = tostring(i) end
        for i in pairs(GH) do b[#b + 1] = tostring(i) end
        pcall(function() ac.log(string.format('Verve: caps report: drive-capped [%s] ghosted [%s] | drive starts %d ok %d gave up %d | ghosts %d | order moved %d held %d | wrap-gated %d',
            table.concat(a, ','), table.concat(b, ','), R.driveN or 0, R.driveOkN or 0, R.driveGaveUpN or 0, R.ghostN or 0, R.orderMovedN or 0, R.orderHeldN or 0, R.wrapGateN or 0)) end)   -- (xlfix) wrap-gated drops
    end
    if next(GH) == nil then return end
    for i, g in pairs(GH) do
        local c = ac.getCar(i)
        local done = not c or c.isInPitlane or c.isRetired or (now - g.t0) >= R.GHOST_S
        if not done and (now - g.t0) >= 1.0 then
            local clear = true
            pcall(function()
                for j = 0, ac.getSim().carsCount - 1 do
                    local o = j ~= i and ac.getCar(j)
                    if o and o.position:distance(c.position) < R.GHOST_CLEAR_M then clear = false; break end
                end
            end)
            done = clear
        end
        if done then R.ghostEnd(i, 'tick') end
    end
end

return R
