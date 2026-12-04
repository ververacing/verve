"""Is this branch releasable? Mechanical checks only, and it REFUSES a verdict it cannot back.

    python tools/release_check.py              # check HEAD (the checked-out commit) against origin/main
    python tools/release_check.py --base main --head dev016
    python tools/release_check.py --machine pc2     # PC #2: sgfnk gates in place of sgf (a named deviation)

Written 2026-10-12 at the owner's request: "I'd like to get more disciplined moving forward to make sure every
release is high quality and really proven out to work really well."

WHY A TOOL AND NOT A CHECKLIST. Decision 0001 already said the regression suite runs before any default changes. It
did not stop me recommending the cold-tyre default to the owner in a morning email on evidence that the suite later
CONTRADICTED - I caught that only because I went looking afterwards. A prose rule that depends on remembering is not
a gate. This exits non-zero instead.

AND IT REFUSES RATHER THAN GUESSES, which is the lesson leak_check taught the same day: a check that cannot tell
"I verified this" from "I could not look" will quietly mint a pass. Every item below prints PASS, FAIL or REFUSED,
and REFUSED counts as a failure.

THE BAR, each line a thing this script actually tests:
  1. SUITE FRESHNESS - the named regression suite must have run AFTER the last commit touching always-on app code
     (lib/, Verve.lua, diag.lua). This is the one that was silently false on 2026-10-12: last app commit 00:00,
     newest suite run 18:13 the PREVIOUS day. A switch-gated change is not the only thing that can regress - feed,
     recovery and racecraft all changed in always-on paths.
  2. SUITE COMPLETENESS - all three named cells present (Spa, Barcelona, Monza) in the freshest suite, with enough
     runs each to mean anything. The sprint cells need MIN_SIDE because their run-to-run spread is large; one run of
     a 2-lap sprint is noise with a label on it.
  3. NOT WORSE THAN THE BASELINE - the actual bar from CLAUDE.md, and the one this script was missing on the day it
     was written: "a default only changes if the suite is not worse on contact, heavy hits, DNFs or pace". It
     compares the freshest suite prefix against the previous one, cell by cell. A cell FAILS when the new mean falls
     outside the baseline's whole observed range in the worse direction - with three runs a side that is the
     strongest honest statement available, and it does not pretend to a significance test three points cannot
     support. Fewer than two runs a side REFUSES: a single point has no range, so it can neither show a regression
     nor rule one out. (27 Oct) A GATING cell now REFUSES below MIN_GATING_ARM (6) a side, or when its base and
     head runs were not interleaved in run time (see interleave_problem).
  4. EVIDENCE PER DEFAULT CHANGE - every R.* default that differs from base must have at least MIN_SIDE runs per arm
     in results.csv, and a line in LESSONS.md. A default with no A/B is a guess. A NEW R.* switch that defaults
     ON (absent on base, `= true` on head) is a default change too: R.CV_SMOOTH shipped ON on 27 Oct and this item
     printed "no R.* default value differs", because it only compared keys present on both sides.
     (B5, 1 Nov) Any module table counts (S.LUNGE_MAX_M lives in strategy.lua and was invisible to an R-only pattern),
     a NEW key counts when it defaults to `true` or to a quoted string (a mode: R.HINT_FADE 'gap'), evidence rows and
     the LESSONS line match the WHOLE key (REPOSITION_FAR is not NO_REPOSITION), and every counted key must have a line
     in docs/DECLARED_DEFAULTS.md. A NEW key at a number (S.LUNGE_MAX_M = 12 on its first release) is not counted: its
     DECLARED_DEFAULTS line plus the director's review is the control for that case.
  5. NO WITHDRAWN CLAIM IN SUPPORT - no switch being defaulted may have WITHDRAWN on its LESSONS line.
  6. IDENTITY GATE - leak_check clean over every file the push would publish.
  7. DOCS CURRENT - docs_check reports no drift.
Items 4-5 are only as good as the registry and LESSONS being honest, which is why the docs routine is mandatory;
this script says which it could not evaluate rather than passing them.

VOLATILE, NOT A FAILURE (owner item 26-37, 27 Oct): cfg/race.ini is written fresh by the harness every run by
design (harness.py builds each row from race.ini.harness-backup as a template; handback.py keeps that backup on
purpose). Its content therefore differs run to run, and AC's own INIReader warnings against it - e.g.
"KEY_NOT_FOUND: [SESSION_0] ADDITITIONAL_LAP" seen in crash .report/errors.txt - are benign. Neither this gate nor
the docs check treats race.ini's churn or those warnings as a release failure; it is a volatile input, not a tracked
artifact. (Documented so a future error/log scanner is not written to fail a run on it.)
"""
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
VERVE = os.path.dirname(HERE)
DOCS = os.path.join(os.path.expanduser("~"), "Documents", "Assetto Corsa", "verve_desk", "docs")
RESULTS = os.path.join(HERE, "harness_results", "results.csv")
PACE_CSV = os.path.join(HERE, "harness_results", "pace.csv")   # written by tools/pace.py from the feed
APP_PATHS = ["lib", "Verve.lua", "diag.lua"]

# The arm token is OPTIONAL. An earlier version of this regex demanded an `on` and an `off` arm per cell, which was a
# pairing I had invented: the suite is a BASELINE-versus-HEAD comparison, not a switch A/B, so every row sits on the
# same side. Completeness therefore failed for all three cells while a real regression went unexamined.
SUITE_RE = re.compile(r"^(rc\d+[a-z]?)_(spa12|spa|bcn|mon|sgfnk|sgf)(?:_(on|off))?_\d+$")  # spa12 BEFORE spa, sgfnk BEFORE sgf
# Recomposed 2026-10-13 on the owner's yes (decision 0027). GATING cells are the two 12-lap races; the 2-lap
# sprints are still run and scored but judged on opening-lap character, not on contact counts. The old suite put
# nine of ten runs in the sprints, and a 12-lap cell's own spread is 1.40x against a sprint arm's 3.50x on identical
# code - so the sprints cannot see a regression a long race can, and would need about n=10 to try.
GATING_CELLS = {"mon": 6, "spa12": 6, "sgf": 6}     # cell -> runs needed; these decide releasability
# (27 Oct, verve-47's gate fix) SIX A SIDE, INTERLEAVED, for the gating cells. Measured the same day: identical
# settings gave 6 attacker-hits-car crashes in one Singapore set and 17 in another, so n=3 a side resolves only
# huge effects, and a baseline run on another day carries that between-queue drift into the comparison (the
# 2026-10-15 drift finding below). Interleaved = base and head rows alternate in run time; a block design (all base
# rows, then all head rows) REFUSES. MAX_STREAK allows one retried run (A,B,B,A) without calling it a block.
MIN_GATING_ARM = 6
INTERLEAVE_MAX_STREAK = 2

# `sgf` IS THE SINGAPORE FORMULA CELL (decision 0035): singapore_2020, uniform 20-car SF70H, 5 laps, ai-level 100,
# with NEW_LATERAL_GRIP_ESTIMATION=1 and FIX_GRIP_MULT=1 STATED EXPLICITLY on every row. It gates because the two
# GT3 cells are structurally blind to the worst defect this project has found, twice over: the formula interaction
# cannot appear on a GT3 field at any sample size (every Verve-ON GT3 row at key >= 1 retired zero cars, 0 of 12),
# and every other gating row runs the keys at 0, which is the one configuration where the bug cannot exist. So a
# build could take a default-CSP formula field from 12 retirements to 20 and the old suite would report PASS.
# IT RUNS ON PC #1 ONLY - the keys do not exist on CSP 3465, so a 3465 suite cannot produce this cell in any form.
# That is handled by completeness: `sgf` is in NEEDED_CELLS, so a suite without it is reported SHORT rather than
# passing on the cells it managed, which is what decision 0035 requires.
#
# DELIBERATELY **NOT** IN BASELINE_ALIAS, and this is the part to read before adding one. The obvious candidates
# (cspf1_dflt_on, cspf3_full, cspf4_full) are all disqualified by the 2026-10-15 drift finding: the stock arm of
# this very cell read 9/4/9, then 4/7/9, then 10/11/13 across three queues whose `cmd` strings are identical
# character-for-character with no commit between them. An alias must "differ from the new cell in NOTHING but the
# code version", and a baseline drawn from one of those queues silently carries up to ~6 retirements of
# between-queue movement. With no alias the cell lands in rep.refuse - "neither shows a regression nor rules one
# out" - which is the honest state and NOT a pass. The baseline to wire here is cspf5's `full` arm once it lands,
# because cspf5 interleaves full WITH stock in one queue, so the drift can be read instead of assumed.

# A cell ADDED to the suite has no baseline under the suite's own naming, and never will. Decision 0027 created the
# Spa 12-lap gating cell on 2026-10-13, so there is no rc16c_spa12_* and the comparison has to use the pre-existing
# equivalent run. This map is explicit rather than a regex widening, so the substitution is auditable.
# A baseline named here MUST have run on pre-change code and differ from the new cell in NOTHING but the code
# version. Verified for this entry: ksc_spa12_gt3_keysoff_1..3 ran 2026-10-12 09:58-12:07, all before the
# 2026-10-13 00:30 app commit; the arm columns differ in NO dimension; track, cars, ai_level and leader_laps match.
BASELINE_ALIAS = {"spa12": "ksc_spa12_gt3_keysoff"}

# NAMED DEVIATION, PC #2 ONLY (27 Oct). `sgfnk` is the sgf definition minus the two CSP grip keys, nothing else
# changed, because CSP 3465 has no such keys. The 27 Oct email's item 30 said "on PC #2 that race runs without them",
# and the owner answered "Yes to everything except 39 and 40". Decision 0035 still holds for sgf itself. sgfnk is
# a different cell, not a weaker sgf, and its numbers never pool with sgf's. It applies only with --machine pc2.
# A bare run on PC #2 reports sgf SHORT, which fails closed rather than passing quietly.
MACHINE_CELLS = {"pc2": ("sgf", "sgfnk")}           # machine -> (gating cell replaced, its replacement)


def use_machine(name):
    """Swap one gating cell for the machine's named deviation, in place (NEEDED_CELLS is the same dict)."""
    old, new = MACHINE_CELLS[name]
    GATING_CELLS[new] = GATING_CELLS.pop(old)
    return "named deviation (%s): gating cell %s replaces %s" % (name, new, old)

# NAMED DEVIATION, BASE BUILD (11 Nov 2026, v0.16.4; verve-47 ruling, owner ship decision). v0.16.2 and v0.16.3 shipped
# racecraft.lua:1552 calling scaleToTrack's local m() out of scope, which switched most of racecraft off on every
# car with a follower (the fix164 cell: shipped 0.16.3 had mon 51 / spa 63 contacts per race against 71.5 / 109 fixed,
# ranges separate). A not-worse gate against those builds would gate on the bug: a working build fails by design.
# So the v0.16.4 suite's BASE arm runs v0.16.1 (359b23e), the last release with racecraft running, instead of the
# 0.16.3 build origin/main holds. The rows cannot prove which build a base arm ran (verve_commit reads <HEAD>-dirty
# on a swapped runtime), so the queue sidecar (label, build, ref) is the evidence and must be kept with the suite.
# Printed on every run, and repeated on every not-worse line whose base is the named prefix.
BASE_DEVIATION = {"rc022a": ("v0.16.1", "359b23e", "0.16.2/0.16.3 shipped a racecraft-disabling bug (racecraft.lua:1552); "
                                                  "comparing against them would gate on the bug")}


def base_deviation_note(prefix):
    """The printed named-deviation line for a suite base prefix, or None when the base is an ordinary one."""
    if prefix not in BASE_DEVIATION:
        return None
    ver, ref, why = BASE_DEVIATION[prefix]
    return "named deviation (base): suite %s base = %s (%s), not origin/main's build; %s" % (prefix, ver, ref, why)

# NAMED EXCEPTION, ONE CELL ONE METRIC ONE SUITE (11 Nov 2026, v0.16.4; verve-47 ruling 1). rc022 mon pace_s came back
# "?" (head 109.572 v base 108.227-109.543, within one spread). Evidenced by hand in the release decision record
# (verve_desk/pc2/rc022_suite_result_20261111.md): p50 level 112.719 v 112.690; best level against shipped 0.16.3
# (fix164 B 109.001 v C 108.922); +0.38 s against 0.16.1 pooled over fix164 + rc022 (n=12 v 9), already disclosed in
# the 0.16.2 notes; rc022's +0.77 is one row (rc022b_mon_1 111.080). It covers ONLY a "?" on exactly the listed
# metrics, for exactly that suite and cell: a WORSE, an absent-pace refusal, a "?" on any other metric, or the same
# metric in another cell or suite still blocks. The line prints EXEMPT with the reason, never PASS. rule_checks proves
# each of those limits, and the selftest seeds a defect against each one.
NAMED_EXCEPTIONS = {("rc022b", "mon"): ({"pace_s"}, "verve-47 ruling 1, 11 Nov 2026: mon best pace '?' evidenced by hand "
                                                    "(p50 level; level v 0.16.3; +0.38 s v 0.16.1 pooled, disclosed in "
                                                    "0.16.2 notes); record pc2/rc022_suite_result_20261111.md"),
                    # (v0.16.5) NAMED EXCEPTION, ONE CELL ONE METRIC ONE SUITE: verve-47 ruling 16 Nov 2026.
                    ("rc0165b", "spa12"): ({"pace_s"}, "rc0165 spa12 pace_s: head 138.6 v base 137.6-138.2 ('?', within one spread). GT3 code is unchanged between base and head: the diff is the touring hint eligibility (classes.lua) and HINT_CLASS touring (tyrehint.lua), and a GT3-tagged car returns before either. contact, inc and heavy80 are inside the base range; errors gate PASS. verve-47 ruling 16 Nov 2026 after the owner's release go; record pc2/release_record_0165_20261116.md")}
EXC_WORSE_BLOCKS = True   # a WORSE is never exempt (selftest seeds False)
EXC_SUBSET = True         # every unresolved metric must be covered, not just one (selftest seeds False)
EXC_SCOPED = True         # the exception binds to its own (suite, cell) only (selftest seeds False)

# NAMED RELEASE EXCEPTION, ONE RELEASE (17 Nov 2026, v0.16.6; OWNER DECISION via verve-47, "Exception + 1 race").
# A display-only release: the runtime diff from shipped 0.16.5 is the manifest FLAGS line (SETUP on WINDOW_0), the
# windowMain setup-screen branch (Reset my car shows a note while sim.isInMainMenu) and the R.forceRecover manual-press
# guard. Racing code is unchanged. The owner checked it in game; ONE error-gate race on that exact runtime replaces the
# 36-row suite for THIS release only. It is not a weaker gate for anything else, by construction:
#   - it applies only when named on the command line (--release-exception v0.16.6), and only if changelog.txt's top
#     block is that version;
#   - the runtime TREE must be byte-identical to the pinned one (git object ids of Verve.lua, lib/ and manifest.ini at
#     HEAD), so any later code change voids it; and the diff from 0.16.5 must be exactly the pinned per-file line counts;
#   - the suite items print EXEMPT with the reason, never PASS; the error gate still runs, on the named row, which must
#     have run (runner sidecar) a ref with this same runtime, with rcErr 0, no 'Verve error' and Verve's window loaded;
#   - items 4-7 (defaults evidence, withdrawn claims, identity, docs) run exactly as without it.
RELEASE_EXCEPTIONS = {"v0.16.6": dict(
    base="6a3abb5b00156efd8da5d281b45974b20f8d85ea",
    blobs={"Verve.lua": "9dc75a6dc7402d2785d9dcecd1ba80eeaa41d8f7", "lib": "5ca4964648a47aa0632af42da38b95248553e3f0",
           "manifest.ini": "a2669d917a01e9263e43afcbd2477a6429bdbaef"},
    numstat={"Verve.lua": (13, 5), "lib/recovery.lua": (1, 0), "manifest.ini": (1, 1)},
    gate_row="rc0166b_mon_1",
    reason="owner decision 17 Nov 2026: display-only release; racing code unchanged from 0.16.5; "
           "checked by the owner in game + one error-gate race"),
    # (v0.16.7) HOTFIX, owner decision 19 Nov 2026 via verve-47 ("Exception + 1 race"): 0.16.6 did not show Verve at all on
    # some setups; the only runtime change from 0.16.6 (e0a46ac) is the manifest FLAGS line back to 0.16.5's (SETUP removed).
    "v0.16.7": dict(
    base="e0a46ac6e9d10c0ce46ed240c0d1864bc189497c",
    blobs={"Verve.lua": "9dc75a6dc7402d2785d9dcecd1ba80eeaa41d8f7", "lib": "76fba9703aae8565f0135e9ca9270c2d5154d085",
           "manifest.ini": "243d3de1f81cdccf9f766af59a14ead2adee5b8a"},
    numstat={"manifest.ini": (1, 1)},
    gate_row="rc0167b_mon_1",
    reason="owner decision 19 Nov 2026: hotfix; only change from 0.16.6 is withdrawing the SETUP window flag "
           "(back to the 0.16.5 manifest line); one error-gate race"),
    # (v0.16.9) OWNER DECISION 28 Nov 2026, the owner's own words ("i want to launch this one asap. can we push it ahead? and then you can
    # keep the suite race test running"; chose "Publish now with an exception"): ship before the 36-row release suite (rc0169m / rc0169h,
    # frozen prereg 637bbb19) completes. When the hold landed, 9 of 36 rows were done (5 base, 4 head), every per-row gate OK. The
    # suite's "not worse" check (item 3) was NOT run for this release, nor freshness / completeness: they are EXEMPT, not passed. The suite
    # resumes after the release as an after-release check, and any problem goes to the owner. The runtime is rel-0169 58545e8 (v0.16.8 + the setup-screen window,
    # the watch fix, the applyTemps hoist, HIDDEN_ONLINE on both windows), rebuilt and checked by verve-47; the setup screen and driver section checked by the owner on PC1 on a test build.
    "v0.16.9": dict(
    base="5a27c3315fdce9647b46201c6f1a628a5ebe16df",
    blobs={"Verve.lua": "55ec2e6a2cc2b6dbe625266d1f10a65dbfba95c3", "lib": "da2c79d6952a6b185d0c47decff1347be77f19c7",
           "manifest.ini": "09aacce4fd8b88c01d727f4b5e19e6c37495dd8f"},
    numstat={"Verve.lua": (58, 20), "lib/racecraft.lua": (2, 2), "lib/recovery.lua": (9, 6), "lib/watch.lua": (6, 1),
             "manifest.ini": (10, 0)},
    gate_row="rc0169h_mon_1",
    reason="owner decision 28 Nov 2026: ship before the release suite completes; 9 of 36 rows done, every per-row gate OK; "
           "the suite 'not worse' check was NOT run for this release; the suite resumes after the release; "
           "the setup screen and driver section checked by the owner on PC1 on a test build; one error-gate row"),
    # (v0.16.10) OWNER DECISION 30 Nov 2026: "yes to exception", the owner's own words in BTeam's chat, and the same words in verve-47's
    # chat, relayed. A UI-only fix to the setup-screen window: Verve.lua only, no lib/, manifest or default change. The release suite was
    # NOT run for 0.16.10: freshness / completeness / not worse are EXEMPT, not passed. The fix (ac.setWindowOpen('setup'), the app's own-
    # window API) was checked by verve-47 (rebuild and stub test) and by the owner on PC1 (4 steps, 1 Dec, CSP 4169) on 178333e, whose code
    # is identical to bcdebaf (comments only). Error-gate row rc01610_mon_1 ran on bcdebaf on PC #2, 4 Dec, gate OK. The 0.16.10 suite
    # (36 rows, base v0.16.9) runs after the release as the after-release check.
    "v0.16.10": dict(
    base="a961ef29e9f32af3594d1b23bd2d2f404024b8d0",
    blobs={"Verve.lua": "e33ce0bafdc693c2076df3a013dec8c82fa2febb", "lib": "1cf9056e2f77c955082c5557a52794f5db5f87e2",
           "manifest.ini": "3a45349a36a896e7233b80760257effd9eb47aec"},
    numstat={"Verve.lua": (63, 3)},
    gate_row="rc01610_mon_1",
    reason="owner decision 30 Nov 2026: a UI-only fix to the setup-screen window (Verve.lua only, no lib/ or default change); "
           "the release suite was NOT run for 0.16.10; checked by verve-47 (rebuild and stub test) and by the owner on PC1: "
           "the owner's 4-step check on PC1, 1 Dec, CSP 4169, on the PC1-tested build 178333e (code identical to bcdebaf)")}
REL_EXC_PINNED = True     # every pin is checked (selftest seeds False)


def release_exception_problem(key, top_version, blobs, numstat):
    """None when RELEASE_EXCEPTIONS[key] covers exactly this tree, else why not. Pure: rule_checks drives it."""
    e = RELEASE_EXCEPTIONS.get(key)
    if not e:
        return "no release exception named %r (known: %s)" % (key, ", ".join(sorted(RELEASE_EXCEPTIONS)) or "none")
    if not REL_EXC_PINNED:
        return None
    if "v%s" % (top_version or "") != key:
        return "changelog.txt's top block is %r, so this is not the %s release" % (top_version, key)
    if blobs != e["blobs"]:
        bad = sorted(k for k in set(blobs) | set(e["blobs"]) if blobs.get(k) != e["blobs"].get(k))
        return "the runtime tree is not the pinned one (differs: %s)" % ", ".join(bad)
    if numstat != e["numstat"]:
        return "the diff from %s is %s, not the pinned %s" % (e["base"][:7], sorted(numstat.items()), sorted(e["numstat"].items()))
    return None


def named_exception(prefix, cell, metrics):
    """The reason when a named exception covers `metrics` for this (suite prefix, cell), else None."""
    if not metrics:
        return None
    if EXC_SCOPED:
        entry = NAMED_EXCEPTIONS.get((prefix, cell))
    else:
        entry = next(iter(NAMED_EXCEPTIONS.values()), None)
    if not entry:
        return None
    covered, why = entry
    ok = set(metrics) <= covered if EXC_SUBSET else bool(set(metrics) & covered)
    return why if ok else None


# Rare events (heavy hits, DNFs) against a ZERO-SPREAD baseline cannot be resolved at n=3 - one event is
# indistinguishable from noise, and demanding otherwise means the gate can never pass on those metrics however good
# the code is. So a zero-spread baseline is only QUESTIONED once the new arm has produced this many events in total.
# Below it the cell passes with the count stated, which is honest: it says "1 DNF in 54 car-races against a baseline
# of none" rather than either hiding it or blocking on it.
RARE_EVENT_MIN = 3
CHARACTER_CELLS = {"spa": 3, "bcn": 3}              # run and scored, but they do NOT gate
NEEDED_CELLS = GATING_CELLS                          # what completeness and not-worse are judged on
MIN_SIDE = 3          # runs per arm before a default change is evidenced; the opening-lap spread demands 3+

# metric -> (higher is worse?, label). laptime is two-sided: drifting either way means the pace changed.
# laptime_median_s IS DELIBERATELY ABSENT. It is not a lap time: race_metrics derives it from the difference
# between DIAG SNAPSHOT timestamps, and diag writes every 8 s - so every "lap time" it produces is a multiple of 8,
# and a median over an even-length list gives multiples of 4. That is why every Monza 12-lap row in results.csv
# reads a whole number (120, 121, 124, 128) with spreads of exactly 8, 12 or 16, while a real GT3 Monza lap is
# about 110 s. It cannot resolve anything finer than ~8 s, so comparing 120.3 against 120.0 - which refused this
# release - was reading a quantisation artefact as a pace regression.
# The feed already carries AC's own lap times to the millisecond (`lap_ms`, with `cuts`), which is the right source
# for a pace gate. Until the suite scores from that, THIS GATE DOES NOT JUDGE PACE, and says so rather than
# pretending a coarse number is a fine one.
# PACE IS NOW JUDGED, from the source named above. tools/pace.py reads the feed's `lap_ms` and writes
# harness_results/pace.csv; `pace_best_s` is the field's fastest CLEAN lap, which is the pace CEILING.
# WHY THE CEILING AND NOT A FIELD AVERAGE: a field-aggregate lap time is partly a TRAFFIC metric, and the arms here
# differ in how much they overtake - which is the thing under test, so it confounds the measurement by construction.
# Measured 2026-10-13: Monza's unfiltered field median read 1.0-1.7 s "slower" on HEAD with non-overlapping ranges
# against a baseline whose own spread was 0.12 s, and the entire difference was midfield cars getting fewer clear
# laps because HEAD passes more. Filtering to laps run more than 2 s clear of the car ahead dissolved it. The
# ceiling needs no such filter - the fastest lap of a race is almost always a clear one, and filtering did not move
# it at all - so the ceiling is what this gates on.
# ONE-SIDED, NOT TWO-SIDED. The earlier two-sided treatment ("drifting either way means the pace changed") is wrong
# for a REGRESSION gate: getting faster is not a regression, and flagging it would block good work exactly as the
# better-than-baseline bug did for incidents. Whether we are faster than is REALISTIC is a different question, asked
# against reality.md's human references, not against our own previous build.
# The fourth field is the NOISE FLOOR in that metric's own units. It used to be a blanket 1.0, which reads as "one
# whole event" for a count and as "one second" for a lap time - the same number meaning two unrelated things.
# Counts keep 1.0 (you cannot resolve a rare event against a zero-spread baseline at n=3). Pace gets 0.30 s, which
# is MEASURED rather than chosen: the fastest clean lap repeats to 0.17 s across three Monza races and 0.23 s across
# three Spa races, so 0.30 s sits just above the tightest observed arm spread and otherwise lets the arm's own
# spread govern.
SUITE_METRICS = [("contact_events", True, "contact", 1.0), ("incidents", True, "inc", 1.0),
                 ("heavy80", True, "heavy80", 1.0), ("retired_or_parked", True, "dead", 1.0),
                 ("pace_best_s", True, "pace_s", 0.30)]
PACE_NOTE = "pace judged on pace_best_s (feed lap_ms, 0.001 s resolution, fastest clean lap = the ceiling)"
# Metrics where an ABSENT (empty) value is different from a genuine 0 and must REFUSE rather than coerce to 0.0.
# pace_best_s is joined from pace.csv and is missing until the writer runs. contact_events and incidents are
# feed-derived and - verified across the 829-row results archive - are never empty in practice, so this is
# defensive future-proofing for them (a schema gap would otherwise read as a perfect 0 = "not worse"/BETTER).
# heavy80 and retired_or_parked are NOT here: 0 is a real and common value for them, so "0 in both arms = not
# judged" (the skip rule) is correct, not a refusal.
REFUSE_IF_ABSENT = ("contact_events", "incidents", "pace_best_s")


def sh(*args):
    r = subprocess.run(list(args), cwd=VERVE, capture_output=True, text=True)
    return r.returncode, (r.stdout or "").strip(), (r.stderr or "").strip()


class Report(object):
    def __init__(self):
        self.rows = []

    def add(self, verdict, name, detail):
        self.rows.append((verdict, name, detail))

    def ok(self, name, detail=""):
        self.add("PASS", name, detail)

    def fail(self, name, detail):
        self.add("FAIL", name, detail)

    def refuse(self, name, detail):
        self.add("REFUSED", name, detail)

    def exempt(self, name, detail):
        self.add("EXEMPT", name, detail)

    def show(self):
        print()
        for v, n, d in self.rows:
            print("  %-8s %-20s %s" % (v, n, d))
        bad = [r for r in self.rows if r[0] not in ("PASS", "EXEMPT")]
        print()
        if bad:
            print("  NOT RELEASABLE - %d of %d checks did not pass:" % (len(bad), len(self.rows)))
            for v, n, _ in bad:
                print("     %s  %s" % (v, n))
            print("  A REFUSED item counts as a failure: it means this script could not verify the claim, not that")
            print("  the claim is false. Make it checkable or evidence it by hand in the release decision record.")
            return 1
        print("  all %d checks pass" % len(self.rows))
        return 0


def read_results():
    try:
        import csv
        import io
        with io.open(RESULTS, encoding="utf-8", errors="replace") as fh:
            rows = list(csv.DictReader(fh))
    except OSError:
        return None
    # Join the pace sidecar on label. Pace lives in its own file because it is computed from the FEED, not from the
    # harness row - the harness cannot write it without being imported, and importing harness.py taskkills the game.
    # A missing pace.csv, or a row absent from it, simply leaves the column empty and the gate skips the metric for
    # that cell rather than inventing a value.
    try:
        with io.open(PACE_CSV, encoding="utf-8", errors="replace") as fh:
            pace = {r["label"]: r for r in csv.DictReader(fh) if r.get("label")}
    except OSError:
        return rows
    for r in rows:
        p = pace.get(r.get("label") or "")
        if p and p.get("best_s"):
            r["pace_best_s"] = p["best_s"]
    return rows


def stamp_of(row):
    m = re.search(r"(\d{8}_\d{6})", row.get("file") or "")
    return m.group(1) if m else ""


def cells_of(suite, prefix):
    """{(cell, arm): [row, ...]} for one suite prefix.

    KEYED BY ARM, which matters: rc16b ran an `on` and an `off` arm of the same cell, and pooling them gave the
    baseline a range so wide it swallowed everything (Spa contact 12-45). A comparison is only like-for-like inside
    one arm.
    """
    out = {}
    for r in suite:
        m = SUITE_RE.match(r["label"])
        if m.group(1) == prefix:
            out.setdefault((m.group(2), m.group(3) or "-"), []).append(r)
    return out


def dedupe(suite):
    """(audit B3) one row per suite label: a re-run under the SAME label (a killed attempt that still wrote a row, or a
    retry) would otherwise count twice toward n and the interleave. Keeps the newest by run stamp; returns (rows, dropped
    labels). A retry under a NEW label (e.g. _1r) does not match SUITE_RE and was never counted."""
    best = {}
    for r in suite:
        lab = r["label"]
        if lab not in best or stamp_of(r) > stamp_of(best[lab]):
            best[lab] = r
    dropped = sorted({r["label"] for r in suite if best[r["label"]] is not r})
    return [r for r in suite if best[r["label"]] is r], dropped


def mixed_commits(rows):
    """(audit B3) the distinct non-empty verve_commit values in one prefix's rows; more than one = a mixed-build suite."""
    return sorted({(r.get("verve_commit") or "").strip() for r in rows} - {""})


FRESH_OVERRIDE = None   # (v2) --fresh <prefix>: the suite under test, instead of "prefix of the newest row"
PRIOR_OVERRIDE = None   # (v2) --prior <prefix>: its baseline, instead of "the next-newest prefix"
PAIR_SIDECAR = {}       # (v2) label -> set of (build, ref) from the runner sidecar(s) given with --sidecar
HEAD_COMMIT = None      # (v2) full hash of the checked-out tree: the commit the fresh side must have run


def load_sidecars(paths):
    """(v2) runner sidecar csv(s) -> {label: {(build, ref), ...}}. The runner records the RUNTIME it swapped in
    (build base/head, full ref); results.csv's verve_commit records git HEAD instead, so it cannot tell the sides apart."""
    import csv, io   # (v2 fix 15 Nov) release_check imports neither; the first live run died on NameError
    out = {}
    for p in paths:
        with io.open(p, encoding="utf-8", errors="replace") as fh:
            for r in csv.DictReader(fh):
                if r.get("label") and r.get("build") and r.get("ref"):
                    out.setdefault(r["label"], set()).add((r["build"].strip(), r["ref"].strip()))
    return out


RUNTIME_PATHS = ("lib", "Verve.lua", "manifest.ini")   # (v2.1) what the game loads; docs/tools commits do not change it


def same_runtime(a, b):
    """(v2.1; three-way since the 16 Nov review, R2) True = git says the runtime files are identical between commits a and b
    (rc 0), False = they differ (rc 1), None = git could not compare them (any other rc: unknown commit, no repo). Callers
    treat None as a refusal on BOTH sides: a fresh side we cannot prove equal is not head, and a baseline we cannot prove
    different is not a baseline."""
    rc_, _, _ = sh("git", "diff", "--quiet", a, b, "--", *RUNTIME_PATHS)
    return True if rc_ == 0 else (False if rc_ == 1 else None)


def _rt_cmp(fn, a, b):
    """(R2) run a runtime comparison; an exception or a non-bool answer is an error (None)."""
    try:
        v = fn(a, b)
    except Exception:
        return None
    return v if v is True or v is False else None


def resolve_pair(suite, fresh, prior, sidecar, head_commit, same_rt=None):
    """(v2) -> (fresh, prior, None) or (None, None, reason). Explicit prefixes, checked against the sidecar:
    every fresh-side suite label must have run build 'head' at head_commit; every prior-side label build 'base'
    at another ref. An inverted pair (base passed as --fresh), or a label with no sidecar record, is refused.
    (R1, review 16 Nov) a falsy head_commit is refused: it used to skip both runtime checks, so a bad --head passed OPEN."""
    if not head_commit:
        return None, None, "no checked-out commit to compare against (bad --head?)"
    have = {SUITE_RE.match(r["label"]).group(1) for r in suite}
    for name, p in (("--fresh", fresh), ("--prior", prior)):
        if p not in have:
            return None, None, "%s %s has no suite rows" % (name, p)
    if fresh == prior:
        return None, None, "--fresh and --prior are the same prefix %s" % fresh
    for p, want in ((fresh, "head"), (prior, "base")):
        for r in suite:
            if SUITE_RE.match(r["label"]).group(1) != p:
                continue
            got = sidecar.get(r["label"])
            if not got:
                return None, None, "%s has no runner sidecar record - cannot tell which runtime it ran" % r["label"]
            builds = {b for b, _ in got}
            refs = {f for _, f in got}
            if builds != {want} or len(refs) != 1:
                other = "base" if want == "head" else "head"
                return None, None, "%s ran build %s (ref %s) but the %s side must be all '%s'%s" % (
                    r["label"], "/".join(sorted(builds)), "/".join(x[:7] for x in sorted(refs)),
                    "fresh" if want == "head" else "prior", want,
                    " - inverted pair?" if builds == {other} else "")
            ref = next(iter(refs))
            # (v2.1) the fresh side must have run the checked-out RUNTIME: the same commit, or one whose lib/,
            # Verve.lua and manifest.ini are identical (a docs or tools commit on top, e.g. the release text).
            if want == "head" and ref != head_commit:
                v = _rt_cmp(same_rt or same_runtime, ref, head_commit)
                if v is None:
                    return None, None, "%s ran %s: cannot compare it with the checked-out runtime %s (git error)" % (r["label"], ref[:7], head_commit[:7])
                if v is False:
                    return None, None, "%s ran %s, not the checked-out %s (runtime differs)" % (r["label"], ref[:7], head_commit[:7])
            if want == "base" and ref == head_commit:
                return None, None, "%s (prior side) ran the checked-out commit %s" % (r["label"], ref[:7])
            # (R2, review 16 Nov) another commit with the checked-out RUNTIME is the same code under a new name: a baseline
            # on it would compare head with itself (e.g. a RESTORE_REF on a docs commit over head).
            if want == "base":
                v = _rt_cmp(same_rt or same_runtime, ref, head_commit)
                if v is None:
                    return None, None, "%s (prior side): cannot compare %s with the checked-out runtime (git error)" % (r["label"], ref[:7])
                if v is True:
                    return None, None, "%s (prior side) ran %s, whose runtime equals the checked-out %s" % (r["label"], ref[:7], head_commit[:7])
    return fresh, prior, None


def prior_prefix(suite, fresh_prefix):
    if PRIOR_OVERRIDE:   # (v2) explicit; resolve_pair in check_suite has already validated it
        return PRIOR_OVERRIDE
    return _prior_prefix_by_time(suite, fresh_prefix)


def _prior_prefix_by_time(suite, fresh_prefix):
    """(audit B2) the suite run BEFORE the freshest one: the other prefix whose newest row is latest in run time.
    A string sort put "rc017a" before "rc16c" ('0' < '1'), so a mixed-padding history picked an old suite."""
    newest = {}
    for r in suite:
        p = SUITE_RE.match(r["label"]).group(1)
        if p != fresh_prefix:
            newest[p] = max(newest.get(p, ""), stamp_of(r))
    return max(newest, key=lambda p: (newest[p], p)) if newest else None


def short_cells(counts):
    """Which GATING cells the freshest suite has too few runs of, as "cell(n of m)" strings.

    Pulled out of check_suite so the rule is testable without git or results.csv - see --selftest. The rule that
    matters is what it does NOT look at: CHARACTER_CELLS never appear here, because decision 0027 demoted the
    2-lap sprints and a sprint was previously able to refuse a whole release.
    """
    out = []
    for c in sorted(NEEDED_CELLS):
        n = counts.get(c, 0)
        if n < NEEDED_CELLS[c]:
            out.append("%s(%d of %d)" % (c, n, NEEDED_CELLS[c]))
    return out


def per_cell(byarm):
    """{cell: total runs} across arms, for the completeness count."""
    out = {}
    for (cell, _), rows in byarm.items():
        out[cell] = out.get(cell, 0) + len(rows)
    return out


def nums(rows, key):
    vals = []
    for r in rows:
        try:
            vals.append(float(r.get(key) or 0))
        except (TypeError, ValueError):
            pass
    return vals


def interleave_problem(a, b):
    """None when the base rows `a` and head rows `b` alternate in run time, else why not.

    Rows are ordered by the timestamp in their diag file name. A row with no readable timestamp makes the order
    unknowable, which refuses rather than passes.
    """
    seq = []
    for side, rows in (("base", a), ("head", b)):
        for r in rows:
            s = stamp_of(r)
            if not s:
                return "%s row %s has no run timestamp, so the run order cannot be read" % (side, r.get("label"))
            seq.append((s, side))
    seq.sort()
    streak, longest, worst, prev = 0, 0, None, None
    for _, side in seq:
        streak = streak + 1 if side == prev else 1
        prev = side
        if streak > longest:
            longest, worst = streak, side
    if longest > INTERLEAVE_MAX_STREAK:
        return "not interleaved: %d %s runs in a row (at most %d) - run base and head alternately in one queue" % (
            longest, worst, INTERLEAVE_MAX_STREAK)
    return None


def check_suite(rep, rows):
    """1 and 2: the suite must post-date the last app-code commit, and cover all three cells deeply enough.

    Returns (freshest prefix, suite rows) for check_not_worse, or None when there is nothing to compare.
    """
    rc, out, _ = sh("git", "log", "-1", "--format=%ad", "--date=format:%Y%m%d_%H%M%S", "--", *APP_PATHS)
    if rc != 0 or not out:
        rep.refuse("suite freshness", "could not read the last app-code commit date from git")
        return None
    last_app = out.strip()
    suite = [r for r in rows if SUITE_RE.match(r.get("label") or "")]
    suite, dropped = dedupe(suite)
    if dropped:
        rep.ok("suite retries", "%d label(s) had more than one row; kept the newest of each: %s" % (len(dropped), " ".join(dropped)))
    if not suite:
        rep.fail("suite freshness", "no regression-suite rows in results.csv at all")
        return None
    newest = max((stamp_of(r) for r in suite), default="")
    if not newest:
        rep.refuse("suite freshness", "suite rows carry no readable timestamp")
        return None
    if newest < last_app:
        rep.fail("suite freshness",
                 "newest suite run %s PRE-DATES the last app-code commit %s - re-run the suite on HEAD"
                 % (newest, last_app))
    else:
        rep.ok("suite freshness", "suite %s is newer than the last app commit %s" % (newest, last_app))

    # completeness of the FRESHEST suite prefix only
    fresh_prefix, best = None, ""
    for r in suite:
        s = stamp_of(r)
        if s > best:
            best, fresh_prefix = s, SUITE_RE.match(r["label"]).group(1)
    if FRESH_OVERRIDE:   # (v2) explicit pair, refused outright if the runner sidecar does not back it
        f, p, why = resolve_pair(suite, FRESH_OVERRIDE, PRIOR_OVERRIDE, PAIR_SIDECAR, HEAD_COMMIT)
        if why:
            rep.refuse("suite pair", why)
            return None
        rep.ok("suite pair", "explicit --fresh %s (head %s) vs --prior %s (base); every label backed by the runner sidecar"
               % (f, (HEAD_COMMIT or "?")[:7], p))
        fresh_prefix = f
    counts = per_cell(cells_of(suite, fresh_prefix))
    # the character cells are reported for visibility and never block
    chars = ", ".join("%s x%d" % (c, counts.get(c, 0)) for c in sorted(CHARACTER_CELLS))
    short = short_cells(counts)
    if short:
        rep.fail("suite completeness", "freshest suite %s is short: %s" % (fresh_prefix, " ".join(short)))
    else:
        rep.ok("suite completeness", "%s gating %s | character (not gating) %s" % (
            fresh_prefix, " ".join("%s x%d" % (c, counts[c]) for c in sorted(NEEDED_CELLS)), chars))
    return fresh_prefix, suite


# ERROR GATE (10 Nov 2026, fix164). v0.16.2 and v0.16.3 shipped with racecraft.lua:1552 calling scaleToTrack's
# LOCAL m() out of scope: a nil-global call on most car-frames with a follower, swallowed by R.evaluate's pcall, so
# the rest of evalBody (offset, aggression, R.last) silently did not run. Every gating row ended with rcErr in the
# millions and every CSP log carried the error, and this gate read neither. Now every gating row of the freshest
# suite must end its race with rcErr == 0 (diag.lua writes R.errN as "rcErr" on every grid row), and its CSP log
# must hold no "Verve error" line (Verve.lua's noteErr logs each distinct swallowed error once, every module).
# A row whose diag or CSP log cannot be found, or whose diag has no rcErr field, REFUSES: not looked is not clean.
CHECK_ERRORS = True
VERVE_ERR = "Verve error"


def error_verdict(last_rc, csp_lines):
    """(verdict, detail) for one row. last_rc: the final rcErr int, or None when unread. csp_lines: list or None."""
    if not CHECK_ERRORS:
        return "PASS", "error gate off"
    if last_rc is None or csp_lines is None:
        return "REFUSED", "rcErr %s, csp log %s" % ("unread" if last_rc is None else last_rc, "unread" if csp_lines is None else "read")
    errs = [x for x in csp_lines if VERVE_ERR in x]
    if last_rc != 0 or errs:
        return "FAIL", "rcErr %d, %d '%s' line(s)%s" % (last_rc, len(errs), VERVE_ERR, (": " + errs[0].strip()[-120:]) if errs else "")
    return "PASS", "rcErr 0, no '%s'" % VERVE_ERR


def last_rcerr(diag_name):
    """The last rcErr in a diag file (the race-end value), read from the file's tail. None if absent."""
    for d in (VERVE, os.path.join(HERE, "harness_results", "archive")):
        p = os.path.join(d, diag_name or "")
        if diag_name and os.path.isfile(p):
            with open(p, "rb") as fh:
                fh.seek(0, 2); n = fh.tell(); fh.seek(max(0, n - 262144))
                hits = re.findall(rb'"rcErr":(\d+)', fh.read())
            return int(hits[-1]) if hits else None
    return None


def csp_log_lines(label, stamp):
    """The CSP log the harness saved for this row (csp_logs/<YYYYMMDD_HHMM>_<label>.log), or None."""
    d = os.path.join(HERE, "harness_results", "csp_logs")
    try:
        cand = sorted(f for f in os.listdir(d) if f.endswith("_%s.log" % label))
    except OSError:
        return None
    if not cand:
        return None
    pick = [f for f in cand if stamp and f[:13] == stamp[:13]] or cand[-1:]   # same YYYYMMDD_HHMM as the diag
    with open(os.path.join(d, pick[-1]), encoding="utf-8", errors="replace") as fh:
        return fh.readlines()


def check_errors(rep, suite, fresh_prefix):
    """Every gating row of the freshest suite: race-end rcErr == 0 and no 'Verve error' in its CSP log."""
    if not suite or not fresh_prefix:
        rep.refuse("errors", "no suite to check")
        return
    rows = [r for r in suite if SUITE_RE.match(r["label"]).group(1) == fresh_prefix
            and SUITE_RE.match(r["label"]).group(2) in NEEDED_CELLS]
    bad = {"FAIL": [], "REFUSED": []}
    for r in rows:
        v, d = error_verdict(last_rcerr(r.get("file")), csp_log_lines(r["label"], stamp_of(r)))
        if v in bad:
            bad[v].append("%s (%s)" % (r["label"], d))
    if bad["FAIL"]:
        rep.fail("errors", "%d of %d gating rows: %s" % (len(bad["FAIL"]), len(rows), "; ".join(bad["FAIL"][:4])))
    if bad["REFUSED"]:
        rep.refuse("errors unread", "%d of %d gating rows: %s" % (len(bad["REFUSED"]), len(rows), "; ".join(bad["REFUSED"][:4])))
    if not bad["FAIL"] and not bad["REFUSED"]:
        rep.ok("errors", "%d gating rows of %s: rcErr 0 at race end, no '%s' in any CSP log" % (len(rows), fresh_prefix, VERVE_ERR))


def check_release_exception(rep, rows, key, head):
    """With --release-exception: verify its pins, EXEMPT the suite items, and run the error gate on its one named row."""
    e = RELEASE_EXCEPTIONS.get(key) or {}
    top = None
    try:
        with open(os.path.join(VERVE, "changelog.txt"), encoding="utf-8", errors="replace") as fh:
            top = fh.readline().strip()
    except OSError:
        pass
    blobs = {}
    for path in ("Verve.lua", "lib", "manifest.ini"):
        rc_, out_, _ = sh("git", "rev-parse", "%s:%s" % (head, path))
        blobs[path] = out_.strip() if rc_ == 0 else None
    numstat = {}
    rc_, out_, _ = sh("git", "diff", "--numstat", e.get("base", "origin/main"), head, "--", *(APP_PATHS + ["manifest.ini"]))
    for ln in (out_.splitlines() if rc_ == 0 else []):
        a, d, f = ln.split("\t")
        numstat[f] = (int(a), int(d))
    why = release_exception_problem(key, top, blobs, numstat)
    if why:
        rep.refuse("release exception", "%s does not apply: %s" % (key, why))
        return
    note = "named release exception %s: %s" % (key, e["reason"])
    print("release_check: " + note)
    for item in ("suite freshness", "suite completeness", "not worse"):
        rep.exempt(item, "EXEMPT, " + note)
    lab = e["gate_row"]
    hit = [r for r in rows if r.get("label") == lab]
    if not hit:
        rep.refuse("errors", "the exception's error-gate row %s is not in results.csv" % lab)
        return
    r = max(hit, key=stamp_of)
    ran = PAIR_SIDECAR.get(lab) or set()
    if not ran or any(b != "head" or not same_runtime(f, head) for b, f in ran):
        rep.refuse("errors", "%s has no runner sidecar record of build head on this runtime (got %s); pass --sidecar" % (lab, sorted(ran)))
        return
    csp = csp_log_lines(lab, stamp_of(r))
    v, d = error_verdict(last_rcerr(r.get("file")), csp)
    {"PASS": rep.ok, "FAIL": rep.fail}.get(v, rep.refuse)("errors", "%s (%s): %s" % (lab, "/".join(sorted(x[:7] for _, x in ran)), d))
    win = [x.strip() for x in (csp or []) if "App is loaded" in x and ("Verve'" in x or "Verve`" in x) and "windows: " in x]   # (0.16.9) CSP 4169 quotes the path with a backtick, 3465 with a straight quote
    if win and not win[0].rstrip().endswith("windows: 0"):
        rep.ok("window registered", "%s: %s" % (lab, win[0][-110:]))
    else:
        rep.fail("window registered", "%s: no 'App is loaded ... Verve ... windows: N' line in its CSP log" % lab)


def check_not_worse(rep, suite, fresh_prefix, all_rows=()):
    """3: the freshest suite against the one before it, cell by cell. The bar CLAUDE.md actually states."""
    if not suite or not fresh_prefix:
        rep.refuse("not worse", "no suite to compare")
        return
    base_prefix = prior_prefix(suite, fresh_prefix)   # (audit B2) by run time, not string sort
    if not base_prefix:
        rep.refuse("not worse", "%s is the only suite prefix on record - nothing to compare against" % fresh_prefix)
        return
    for pfx in (fresh_prefix, base_prefix):            # (audit B3) one build per side
        mc = mixed_commits([r for r in suite if SUITE_RE.match(r["label"]).group(1) == pfx])
        if len(mc) > 1:
            rep.refuse("not worse", "suite %s mixes builds (verve_commit %s) - one build per side" % (pfx, ", ".join(mc)))
            return
    new, old = cells_of(suite, fresh_prefix), cells_of(suite, base_prefix)
    # ONLY THE GATING CELLS. Decision 0027 made the 2-lap sprints character-only, and this loop was still
    # judging them - so a single heavy hit in a Spa sprint (heavy80 0.3 against a 0.0-0.0 baseline) could refuse
    # the whole release on a cell the owner had explicitly demoted. The sprints are reported by completeness and
    # scored by hand for opening-lap character; they do not appear here.
    for cell, arm in sorted(k for k in new if k[0] in GATING_CELLS):
        a, b = old.get((cell, arm), []), new[(cell, arm)]
        base_label = base_prefix
        # A cell added to the suite has no baseline under the suite's naming (decision 0027 created spa12 today), so
        # fall back to the declared equivalent pre-change run. Explicit map, verified entry by entry - see
        # BASELINE_ALIAS.
        if len(a) < 2 and cell in BASELINE_ALIAS:
            pref = BASELINE_ALIAS[cell]
            a = [r for r in all_rows if (r.get("label") or "").startswith(pref)]
            base_label = "%s (aliased baseline)" % pref
        name = "not worse %s" % (cell if arm == "-" else "%s/%s" % (cell, arm))
        if base_prefix in BASE_DEVIATION:
            base_label = "%s [= %s %s, named deviation]" % (base_label, BASE_DEVIATION[base_prefix][0], BASE_DEVIATION[base_prefix][1])
        if len(a) < 2 or len(b) < 2:
            rep.refuse(name, "%s n=%d vs %s n=%d - a single run has no range, so this cell can neither show a "
                             "regression nor rule one out" % (base_label, len(a), fresh_prefix, len(b)))
            continue
        if len(a) < MIN_GATING_ARM or len(b) < MIN_GATING_ARM:
            rep.refuse(name, "%s n=%d vs %s n=%d - a gating cell needs n>=%d a side" % (
                base_label, len(a), fresh_prefix, len(b), MIN_GATING_ARM))
            continue
        why = interleave_problem(a, b)
        if why:
            rep.refuse(name, "%s vs %s: %s" % (base_label, fresh_prefix, why))
            continue
        bad, unresolved, notes, skipped, refused = [], [], [], [], []
        for key, higher_worse, label, floor in SUITE_METRICS:
            if key in REFUSE_IF_ABSENT:
                # An ABSENT value means the metric could not be computed (pace.csv not written, or a log/feed
                # gap), which is different from a genuine 0. nums() would coerce it to 0.0 and, these metrics all
                # being higher-worse, a 0.0 reads as mean < lo and prints "0.0 BETTER" - absence masquerading as
                # the best possible result. PC #1's rc17 did exactly this for pace on mon, spa12 and sgf. So an
                # absent value REFUSES the cell (a REFUSED counts as a failure) rather than being compared.
                amiss = sum(1 for r in a if not str(r.get(key) or "").strip())
                bmiss = sum(1 for r in b if not str(r.get(key) or "").strip())
                if amiss or bmiss:
                    where = "both arms" if amiss and bmiss else "baseline" if amiss else "head"
                    refused.append(label)
                    notes.append("%s REFUSED (absent: %s)" % (label, where))
                    continue
            av, bv = nums(a, key), nums(b, key)
            if key == "pace_best_s" and any(x <= 0 for x in av + bv):
                # pace can be PRESENT but 0 or negative (a stale/garbage row); that is still not a lap time.
                refused.append(label)
                notes.append("%s REFUSED (zero/negative)" % label)
                continue
            if not av or not bv or (max(av) == 0 and max(bv) == 0):
                # the sprint cells never produce a median lap time; do not pretend they did.
                # BUT SAY SO. This skip used to be silent, and the cell then read "4 of 5 metrics judged" with
                # no indication of WHICH one went missing. On the 2026-10-14 release the missing one was `dead`
                # in BOTH gating cells - retirements, the claim the whole project rests on - because GT3 at
                # Monza and Spa with Verve on retires nobody, so the metric is structurally dead there. A
                # release could regress "Verve keeps cars racing" and this gate would not notice.
                skipped.append(label)
                continue
            mean = sum(bv) / len(bv)
            lo, hi = min(av), max(av)
            # The baseline arm's OWN observed spread is the yardstick for noise - but it can be ZERO, and then the
            # allowance vanishes and the rule degenerates to "any nonzero value is a regression". That fired on
            # 2026-10-12: rc16b's Monza arm had heavy80 0 and dead 0 across n=2, so ONE heavy hit in one of three new
            # races (rc16c_mon_off_2, 1 of 54 car-races) was reported WORSE. With two runs at zero you cannot tell
            # "never happens" from "happens once in fifty" - that is absence of evidence, not evidence of a change.
            # A floor of one whole event keeps a zero-width baseline from hair-triggering; the value still falls
            # outside [lo, hi], so it lands in the REFUSED middle state and correctly asks for a deeper baseline
            # instead of passing quietly.
            w = max(hi - lo, floor)
            # For a higher-is-worse metric, anything at or BELOW the top of the baseline range is not worse -
            # including below the whole range, which is an IMPROVEMENT. The old form only passed values INSIDE
            # [lo, hi], so HEAD being better than baseline came back "?" and refused the release: Monza incidents
            # went 24,25,24 -> 22,20,21 and the gate called a four-incident improvement unresolved. A gate that
            # cannot tell "better" from "unmeasurable" will block good work as readily as bad.
            if higher_worse:
                if mean <= hi:
                    tag, where = (" BETTER", None) if mean < lo else ("", None)
                elif hi == lo and sum(bv) < RARE_EVENT_MIN:
                    # A RARE EVENT AGAINST A ZERO-SPREAD BASELINE, at n=3 a side. One heavy hit or one DNF cannot be
                    # told from noise here, and refusing on it means the gate can NEVER pass on these metrics
                    # however good the code is - it would have blocked this release on a single retirement in 54
                    # car-races. The count is stated rather than hidden or treated as a verdict.
                    tag, where = " %d in %d runs, below significance" % (int(sum(bv)), len(bv)), None
                elif mean > hi + w:
                    tag, where = " WORSE", bad
                else:
                    tag, where = " ?", unresolved
            else:                                      # two-sided (pace): drifting either way is a change
                if lo <= mean <= hi:
                    tag, where = "", None
                elif mean > hi + w or mean < lo - w:
                    tag, where = " WORSE", bad
                else:
                    tag, where = " ?", unresolved
            notes.append("%s %.1f vs %.1f-%.1f%s" % (label, mean, lo, hi, tag))
            if where is not None:
                where.append(label)
        # NOT a failure, deliberately. A skipped metric means 0 against 0, which is uninformative, and refusing
        # on it would make this gate UNPASSABLE on any GT3 cell however good the code was - the same trap the
        # rare-event rule above exists to avoid. So it is STATED and left to the reader: they can act on a
        # number they can see, and cannot act on one that silently vanished from a count.
        skip_note = ""
        if skipped:
            skip_note = " | NOT JUDGED (0 in both arms): %s" % ", ".join(skipped)
            if "dead" in skipped:
                skip_note += " -- so THIS CELL SAYS NOTHING ABOUT RETIREMENTS"
        detail = "%s(n=%d) -> %s(n=%d): %s%s | %s" % (base_label, len(a), fresh_prefix, len(b),
                                                      ", ".join(notes) or "no metric comparable", skip_note,
                                                      PACE_NOTE)
        if not notes:
            rep.refuse(name, detail)
        elif bad and not EXC_WORSE_BLOCKS and named_exception(fresh_prefix, cell, bad):
            rep.exempt(name, detail + " | EXEMPT, named exception: %s" % named_exception(fresh_prefix, cell, bad))
        elif bad:
            rep.fail(name, detail)
        elif refused:
            rep.refuse(name, detail + " | pace REFUSED: a cell's pace is absent/zero/negative; write it with "
                                      "tools/pace.py --cell <c> --write (or rerun the cell) - a non-positive pace "
                                      "must never read as '0.0 BETTER'")
        elif unresolved and named_exception(fresh_prefix, cell, unresolved):
            rep.exempt(name, detail + " | ? on %s | EXEMPT, named exception: %s" % (
                ", ".join(unresolved), named_exception(fresh_prefix, cell, unresolved)))
        elif unresolved:
            rep.refuse(name, detail + " | ? = outside the baseline range but within one spread of it; deepen the "
                                      "baseline arm before calling it either way")
        else:
            rep.ok(name, detail)


def default_changes(base, head):
    """R.* defaults whose VALUE differs between base and head, from the diff."""
    rc, out, _ = sh("git", "diff", "%s..%s" % (base, head), "--", "lib", "Verve.lua", "diag.lua")
    if rc != 0:
        return None
    return parse_default_changes(out)


CHECK_NEW_ON = True   # a NEW switch defaulting ON counts as a change (selftest seeds turn this off to prove it bites)


def parse_default_changes(diff_text):
    """{R.KEY: (old, new)} from a unified diff. old is None for a NEW key that defaults ON (`= true`).

    A new key at false, 0 or a tuning number is not counted: off-by-default changes nothing, and a new parameter
    only matters through the switch that uses it.
    """
    added, removed = {}, {}
    for line in diff_text.splitlines():
        m = KEY_RE.match(line)
        if m:
            (added if m.group(1) == "+" else removed)[m.group(2)] = m.group(3).rstrip(",")
    out = {k: (removed.get(k), v) for k, v in added.items() if k in removed and removed[k] != v}
    if CHECK_NEW_ON:
        out.update({k: (None, v) for k, v in added.items() if k not in removed and new_counts(v)})
    return out


# (B5) a module-level default: column 0 in the diff, any module table (R. racecraft/recovery/tyrehint, S. strategy, D., T., ...)
KEY_RE = re.compile(r"^([+-])([A-Z][A-Za-z]{0,2}\.[A-Z][A-Z0-9_]*)\s*=\s*([^\s;]+)")
CHECK_NEW_MODE = True   # (B5) a NEW key at a quoted string (a mode switch) counts; selftest seeds turn this off to prove it bites


def new_counts(v):
    """A NEW key is a default change when it defaults ON (`true`) or to a mode (a quoted string)."""
    return v == "true" or (CHECK_NEW_MODE and len(v) >= 2 and v[0] in "'\"" and v[-1] == v[0])


# A key the B5 scan counts that is NOT a behaviour default. Named one by one, printed as EXEMPT and never as PASS, so an
# exemption stays visible on every run. A new entry needs the director's review.
EXEMPT_DEFAULTS = {"P.DEFAULT": "preset name constant, not a behaviour default"}
CHECK_DECLARED = True   # (B5) every counted default needs a docs/DECLARED_DEFAULTS.md line; selftest seeds turn this off
WHOLE_KEY = True        # (B5) evidence matches the whole key; selftest seeds turn this off to prove it bites


def mentions(text, bare):
    """Does `text` name the switch `bare` as a whole key (not as part of a longer one)?"""
    if not WHOLE_KEY:
        return bare in text
    return re.search(r"(?<![A-Za-z0-9_])" + re.escape(bare) + r"(?![A-Za-z0-9_])", text or "") is not None


def declared_keys(text):
    """docs/DECLARED_DEFAULTS.md: one line per counted default, `- R.KEY = value | evidence ... | LESSONS ...`."""
    return set(re.findall(r"^\s*-\s*`?([A-Z][A-Za-z]{0,2}\.[A-Z][A-Z0-9_]*)", text or "", re.M))


def check_evidence(rep, rows, base, head):
    """4 and 5: every changed default needs runs per arm and an honest LESSONS line."""
    changed = default_changes(base, head)
    if changed is None:
        rep.refuse("evidence per default", "could not read the diff")
        return
    check_evidence_on(rep, rows, changed, base)


def check_evidence_on(rep, rows, changed, base="base"):
    if not changed:
        rep.ok("evidence per default", "no module default value differs from %s" % base)
        return
    try:
        import io
        lessons = io.open(os.path.join(DOCS, "LESSONS.md"), encoding="utf-8", errors="replace").read()
    except OSError:
        rep.refuse("evidence per default", "could not read LESSONS.md")
        return
    try:
        declared = declared_keys(io.open(os.path.join(DOCS, "DECLARED_DEFAULTS.md"), encoding="utf-8", errors="replace").read())
    except OSError:
        declared = None
    for sw, (old, new) in sorted(changed.items()):
        bare = sw.split(".", 1)[1]
        if sw in EXEMPT_DEFAULTS:
            rep.exempt("default %s" % bare, "%s -> %s | EXEMPT %s: %s" % ("(new switch)" if old is None else old, new, sw, EXEMPT_DEFAULTS[sw]))
            continue
        if declared is None:
            rep.refuse("default %s" % bare, "could not read docs/DECLARED_DEFAULTS.md")
            continue
        if CHECK_DECLARED and sw not in declared:
            rep.fail("default %s" % bare, "%s -> %s | not in docs/DECLARED_DEFAULTS.md (every default change needs a line there)"
                     % ("(new switch)" if old is None else old, new))
            continue
        n = sum(1 for r in rows if mentions(r.get("arm") or "", bare))
        cited = mentions(lessons, bare)
        wk = (r"(?<![A-Za-z0-9_])" + re.escape(bare) + r"(?![A-Za-z0-9_])") if WHOLE_KEY else re.escape(bare)
        withdrawn = bool(re.search(r"WITHDRAWN[^\n]*" + wk, lessons) or re.search(wk + r"[^\n]*WITHDRAWN", lessons))
        detail = "%s -> %s | %d harness rows mention it | LESSONS: %s" % (
            "(new switch)" if old is None else old, new, n, "yes" if cited else "NO LINE")
        if withdrawn:
            rep.fail("default %s" % bare, detail + " | a LESSONS line marks it WITHDRAWN")
        elif n < MIN_SIDE * 2 or not cited:
            rep.fail("default %s" % bare, detail + " | needs >=%d rows an arm and a LESSONS line" % MIN_SIDE)
        else:
            rep.ok("default %s" % bare, detail)


def check_gate(rep, base, head):
    """6: identity gate over exactly what the push would publish."""
    rc, out, _ = sh("git", "diff", "--name-only", "%s..%s" % (base, head))
    files = [f for f in out.splitlines() if f.strip()]
    if rc != 0 or not files:
        rep.refuse("identity gate", "could not list the files the push would publish")
        return
    r = subprocess.run([sys.executable, "-I", os.path.join(HERE, "leak_check.py")] + files,
                       cwd=VERVE, capture_output=True, text=True)
    tail = (r.stdout or "").strip().splitlines()
    last = tail[-1] if tail else "(no output)"
    if r.returncode == 0 and "clean" in last:
        rep.ok("identity gate", last)
    else:
        rep.fail("identity gate", last)


def check_docs(rep):
    """7: docs_check reports no drift."""
    r = subprocess.run([sys.executable, "-I", os.path.join(HERE, "docs_check.py")],
                       cwd=VERVE, capture_output=True, text=True)
    tail = (r.stdout or "").strip().splitlines()
    last = tail[-1] if tail else "(no output)"
    if r.returncode == 0 and "current" in last.lower():
        rep.ok("docs current", last[:90])
    else:
        rep.fail("docs current", last[:90])


def rule_checks():
    """Every rule, as one list of failures. Seeded defects RE-RUN THIS, rather than a second copy of the logic.

    That matters: cspf1's scorer was proven against four synthetic cases that all shared its own assumption, so
    the test re-encoded the bug it was meant to catch. A seed must drive the real checker, not a paraphrase.
    """
    f = []
    # (v0.16.4) the base-build deviation must name its version, ref and reason, and an ordinary prefix must not get one
    nt = base_deviation_note("rc022a") or ""
    if not all(x in nt for x in ("v0.16.1", "359b23e", "racecraft.lua:1552")) or base_deviation_note("rc021a") is not None:
        f.append("base deviation note wrong: %r / rc021a %r" % (nt, base_deviation_note("rc021a")))
    # (fix164) the error gate: a non-zero rcErr, a 'Verve error' line, or an unread row must never PASS
    shipped = "  7280  M  [Lua: app] Verve error (racecraft.evaluate: racecraft.lua:1552: attempt to call global 'm' (a nil value))\n"
    for args, want in (((3008842, [shipped]), "FAIL"), ((0, [shipped]), "FAIL"), ((5, []), "FAIL"),
                       ((None, []), "REFUSED"), ((0, None), "REFUSED"), ((0, ["Verve career: ok\n"]), "PASS")):
        got = error_verdict(*args)[0]
        if got != want:
            f.append("error gate: rcErr %s / csp %s gave %s, want %s" % (args[0], "none" if args[1] is None else len(args[1]), got, want))
    full = dict(NEEDED_CELLS)
    if short_cells(full):
        f.append("a complete suite was reported short: %s" % short_cells(full))
    for c in full:
        missing = dict((k, v) for k, v in full.items() if k != c)
        if not any(s.startswith(c + "(") for s in short_cells(missing)):
            f.append("a suite missing the gating cell %r was NOT reported short" % c)
    with_chars = dict(full)
    for c in CHARACTER_CELLS:
        with_chars[c] = 0
    if short_cells(with_chars):
        f.append("a character cell at zero runs was treated as gating: %s" % short_cells(with_chars))
    # THE DEPTH ITSELF, not just which cells. Found by a seeded defect: nothing here noticed the requirement being
    # lowered to one run a cell, which would let a single race per cell satisfy the gate while every other check
    # still passed. n>=3 is the project standard and a 12-lap cell's own spread is 1.40x, so one run has no range.
    # (27 Oct) six a side for the gating cells, per cell AND per arm.
    thin = sorted("%s=%d" % (c, n) for c, n in NEEDED_CELLS.items() if n < 6)
    if thin:
        f.append("a gating cell requires fewer than 6 runs: %s" % ", ".join(thin))
    if MIN_GATING_ARM < 6:
        f.append("MIN_GATING_ARM %d is below six a side" % MIN_GATING_ARM)
    if DEFAULT_HEAD != "HEAD":
        f.append("the default head is %r, not HEAD (a branch name that is absent locally refuses items 4 and 6)"
                 % DEFAULT_HEAD)
    if MIN_SIDE < 3:
        f.append("MIN_SIDE %d is below the project's n>=3 standard" % MIN_SIDE)

    # a one-run baseline must refuse, never pass: "no range" is not "no regression"
    rep = Report()
    mk = lambda lab, inc: {"label": lab, "incidents": str(inc), "contact_events": "50", "file": "x"}
    suite = [mk("rc99a_sgf_1", 20)] + [mk("rc99b_sgf_%d" % i, 20) for i in (1, 2, 3)]
    check_not_worse(rep, suite, "rc99b", all_rows=suite)
    verdicts = [v for v, n, d in rep.rows if "sgf" in n]
    if "PASS" in verdicts:
        f.append("a gating cell with a 1-run baseline PASSED: %s" % verdicts)
    if "REFUSED" not in verdicts:
        f.append("a gating cell with a 1-run baseline was not refused: %s" % verdicts)

    # Six a side with run timestamps: base run i at minute 2i, head at 2i+1 (interleaved), or every head run after
    # every base run (block). The diag file name carries the stamp, as a real row's does.
    def arms(pa, pb, base_extra, fresh_extra, n_base=6, n_fresh=6, block=False):
        def row(p, i, minute, extra):
            return dict(mk("%s_sgf_%d" % (p, i), 20), file="verve_diag_20261027_01%02d00.csv" % minute, **extra)
        base = [row(pa, i, 2 * i, base_extra) for i in range(1, n_base + 1)]
        fresh = [row(pb, i, (30 + i) if block else (2 * i + 1), fresh_extra) for i in range(1, n_fresh + 1)]
        return base + fresh

    def verdicts_of(rows, prefix):
        r = Report()
        check_not_worse(r, rows, prefix, all_rows=rows)
        return [v for v, n, d in r.rows if "sgf" in n]

    pace = {"pace_best_s": "110.5"}
    if verdicts_of(arms("rc96a", "rc96b", pace, pace), "rc96b") != ["PASS"]:
        f.append("an identical, interleaved 6-a-side cell did not PASS: %s"
                 % verdicts_of(arms("rc96a", "rc96b", pace, pace), "rc96b"))
    if "REFUSED" not in verdicts_of(arms("rc96a", "rc96b", pace, pace, block=True), "rc96b"):
        f.append("a BLOCK design (all base runs, then all head runs) was not refused")
    if "REFUSED" not in verdicts_of(arms("rc96a", "rc96b", pace, pace, n_fresh=5), "rc96b"):
        f.append("a gating cell with 5 head runs (6 needed a side) was not refused")

    # A NEW switch that defaults ON is a default change; a new one at false/0, or an unchanged one, is not.
    seen = parse_default_changes("+R.NEW_ON = true  -- new\n+R.NEW_OFF = false\n+R.NEW_NUM = 0\n"
                                 "-R.MOVED = 1\n+R.MOVED = 2\n-R.SAME = 1\n+R.SAME = 1\n")
    if seen.get("R.NEW_ON") != (None, "true"):
        f.append("a NEW R.* switch defaulting ON was not reported as a default change")
    if "R.NEW_OFF" in seen or "R.NEW_NUM" in seen or "R.SAME" in seen:
        f.append("an off-by-default or unchanged key was reported as a default change: %s" % sorted(seen))
    if seen.get("R.MOVED") != ("1", "2"):
        f.append("a changed default value was missed: %s" % sorted(seen))
    # (B5) an S.* key (strategy.lua), a NEW string mode, a new number (not counted), and a whole-key near-miss
    seen = parse_default_changes("-S.LUNGE_OVL = 0.5\n+S.LUNGE_OVL = 0.3\n+R.NEW_MODE = 'gap'  -- a mode\n+S.NEW_NUM = 12\n")
    if seen.get("S.LUNGE_OVL") != ("0.5", "0.3"):
        f.append("an S.* default change was missed: %s" % sorted(seen))
    if seen.get("R.NEW_MODE") != (None, "'gap'"):
        f.append("a NEW string-mode default was not reported as a default change: %s" % sorted(seen))
    if "S.NEW_NUM" in seen:
        f.append("a NEW numeric key was counted (its control is the DECLARED_DEFAULTS line + review): %s" % sorted(seen))
    if mentions('{"REPOSITION_FAR":4}', "REPOSITION") or not mentions('{"NO_REPOSITION":true}', "NO_REPOSITION") \
            or mentions('{"NO_REPOSITION":true}', "REPOSITION"):
        f.append("evidence matching is not whole-key (REPOSITION_FAR / NO_REPOSITION near-miss)")
    if "R.HINT_SHIP" not in declared_keys("- R.HINT_SHIP = true | evidence ...\n") \
            or "R.UNDECLARED" in declared_keys("- R.HINT_SHIP = true | mentions R.UNDECLARED in passing\n"):
        f.append("the DECLARED_DEFAULTS reader is wrong (a declared key missed, or a key named mid-line taken as declared)")
    r = Report()
    saved_docs = globals()["DOCS"]
    try:
        import tempfile
        with tempfile.TemporaryDirectory() as td:
            io_ = __import__("io")
            io_.open(os.path.join(td, "LESSONS.md"), "w", encoding="utf-8").write("- R.UNDECLARED: a lesson\n")
            io_.open(os.path.join(td, "DECLARED_DEFAULTS.md"), "w", encoding="utf-8").write("- R.OTHER = true | x\n")
            globals()["DOCS"] = td
            ev_rows = [{"arm": '{"racecraft": {"UNDECLARED": true}}'}] * 6
            check_evidence_on(r, ev_rows, {"R.UNDECLARED": (None, "true")})
    finally:
        globals()["DOCS"] = saved_docs
    if not any(v == "FAIL" and "UNDECLARED" in n for v, n, d in r.rows):
        f.append("an undeclared default change was not failed: %s" % r.rows)
    # EXEMPT: a listed key prints EXEMPT and is not counted bad; an unlisted new key still FAILs.
    r = Report()
    check_evidence_on(r, [], {"P.DEFAULT": (None, "'Default'"), "R.UNLISTED_NEW": (None, "true")})
    if not any(v == "EXEMPT" and n == "default DEFAULT" for v, n, d in r.rows):
        f.append("an exempt key did not print EXEMPT: %s" % r.rows)
    if not any(v == "FAIL" and n == "default UNLISTED_NEW" for v, n, d in r.rows):
        f.append("an unlisted new key was let through by the exemption: %s" % r.rows)
    if [x for x in r.rows if x[1] == "default DEFAULT" and x[0] != "EXEMPT"]:
        f.append("an exempt key was also given a verdict: %s" % r.rows)

    # PACE: absent, empty, zero or negative pace must REFUSE, never read as "0.0 BETTER". nums() coerces a
    # missing pace to 0.0 and pace_best_s is higher-worse, so a 0.0 would print mean < lo = BETTER - which is
    # what PC #1's rc17 did on mon, spa12 and sgf. Three seeded cases: a missing row, a 0.0 row, a valid row.
    def pace_verdicts(fresh_pace):
        extra = {} if fresh_pace is None else {"pace_best_s": fresh_pace}
        return verdicts_of(arms("rc98a", "rc98b", pace, extra), "rc98b")
    if "REFUSED" not in pace_verdicts(None):
        f.append("a MISSING pace row did not REFUSE (would read as 0.0 BETTER): %s" % pace_verdicts(None))
    if "REFUSED" not in pace_verdicts("0.0"):
        f.append("a pace of 0.0 did not REFUSE (the '0.0 BETTER' bug): %s" % pace_verdicts("0.0"))
    if "REFUSED" in pace_verdicts("109.0"):
        f.append("a VALID pace (109.0, faster than baseline) was wrongly refused: %s" % pace_verdicts("109.0"))

    # (v0.16.4) NAMED EXCEPTIONS. The live table must be exactly the one ruled exception. Then, on the real checker,
    # an exception for (rc94b, sgf, {pace_s}) must exempt a pace "?" and NOTHING else: (i) a pace WORSE still FAILs,
    # (ii) a "?" on an uncovered metric in the same cell (inc) still REFUSES, (iii) the same pace "?" in a cell or
    # suite the exception does not name still REFUSES. Base pace 110.5 x6 gives the 0.30 s floor band: 110.6 is "?",
    # 111.0 is WORSE. Base incidents 20 x6: a head 21 is "?".
    if sorted(NAMED_EXCEPTIONS) != [("rc0165b", "spa12"), ("rc022b", "mon")] \
            or NAMED_EXCEPTIONS[("rc022b", "mon")][0] != {"pace_s"} \
            or "rc022_suite_result_20261111.md" not in NAMED_EXCEPTIONS[("rc022b", "mon")][1] \
            or NAMED_EXCEPTIONS[("rc0165b", "spa12")][0] != {"pace_s"} \
            or "release_record_0165_20261116.md" not in NAMED_EXCEPTIONS[("rc0165b", "spa12")][1]:
        f.append("NAMED_EXCEPTIONS is not exactly rc022b/mon/{pace_s} + rc0165b/spa12/{pace_s} with their records: %r"
                 % NAMED_EXCEPTIONS)
    saved_exc = dict(NAMED_EXCEPTIONS)
    try:
        NAMED_EXCEPTIONS.clear()
        NAMED_EXCEPTIONS[("rc94b", "sgf")] = ({"pace_s"}, "seeded test exception")
        q = {"pace_best_s": "110.6"}
        got = verdicts_of(arms("rc94a", "rc94b", pace, q), "rc94b")
        if got != ["EXEMPT"]:
            f.append("a covered pace '?' was not EXEMPT under its named exception: %s" % got)
        got = verdicts_of(arms("rc94a", "rc94b", pace, {"pace_best_s": "111.0"}), "rc94b")
        if got != ["FAIL"]:
            f.append("(i) a pace WORSE was not FAILED under a pace exception: %s" % got)
        got = verdicts_of(arms("rc94a", "rc94b", pace, dict(q, incidents="21")), "rc94b")
        if got != ["REFUSED"]:
            f.append("(ii) a '?' on an uncovered metric (inc) was not REFUSED under a pace exception: %s" % got)
        NAMED_EXCEPTIONS.clear()
        NAMED_EXCEPTIONS[("rc94b", "mon")] = ({"pace_s"}, "seeded test exception, other cell")
        got = verdicts_of(arms("rc94a", "rc94b", pace, q), "rc94b")
        if got != ["REFUSED"]:
            f.append("(iii) an exception for another CELL exempted this one: %s" % got)
        NAMED_EXCEPTIONS.clear()
        NAMED_EXCEPTIONS[("rc93b", "sgf")] = ({"pace_s"}, "seeded test exception, other suite")
        got = verdicts_of(arms("rc94a", "rc94b", pace, q), "rc94b")
        if got != ["REFUSED"]:
            f.append("(iii) an exception for another SUITE exempted this one: %s" % got)
    finally:
        NAMED_EXCEPTIONS.clear(); NAMED_EXCEPTIONS.update(saved_exc)

    # An ABSENT (empty) contact_events must REFUSE too; a genuine 0 must still be judged, not refused.
    def contact_verdicts(fresh_contact):
        return verdicts_of(arms("rc97a", "rc97b", pace, dict(pace, contact_events=fresh_contact)), "rc97b")
    if "REFUSED" not in contact_verdicts(""):
        f.append("an ABSENT contact_events did not REFUSE: %s" % contact_verdicts(""))
    if "REFUSED" in contact_verdicts("0"):
        f.append("a genuine-0 contact_events was wrongly refused (0 must be judged): %s" % contact_verdicts("0"))

    # (audit B2) the prior suite is chosen by run time: rc16c (Oct 13) must lose to rc017b (Oct 28) for rc018b
    pp = [dict(mk("rc16c_mon_1", 20), file="d_20261013_010000.csv"), dict(mk("rc017b_mon_1", 20), file="d_20261028_010000.csv"),
          dict(mk("rc018b_mon_1", 20), file="d_20261102_010000.csv")]
    if prior_prefix(pp, "rc018b") != "rc017b":
        f.append("the prior suite was not chosen by run time (got %r, want rc017b over rc16c)" % prior_prefix(pp, "rc018b"))
    # (audit B3) a label with two rows counts once (the newest); one prefix with two verve_commit values is mixed
    dd, drop = dedupe([dict(mk("rc95b_mon_1", 20), file="d_20261101_010000.csv"), dict(mk("rc95b_mon_1", 20), file="d_20261101_020000.csv")])
    if len(dd) != 1 or drop != ["rc95b_mon_1"] or stamp_of(dd[0]) != "20261101_020000":
        f.append("a duplicate suite label was not reduced to its newest row: %r %r" % (dd, drop))
    if len(mixed_commits([{"verve_commit": "aaa"}, {"verve_commit": "bbb"}, {"verve_commit": ""}])) != 2:
        f.append("mixed verve_commit values in one prefix were not detected")

    for cell in list(GATING_CELLS) + list(CHARACTER_CELLS):
        m = SUITE_RE.match("rc16c_%s_on_1" % cell)
        if not m or m.group(2) != cell:
            f.append("SUITE_RE does not match cell %r (got %r)" % (cell, m and m.group(2)))
    m = SUITE_RE.match("rc16c_spa12_on_1")
    if not m or m.group(2) != "spa12":
        f.append("spa12 lost its precedence over spa in SUITE_RE")
    m = SUITE_RE.match("rc017a_sgfnk_1")
    if not m or m.group(2) != "sgfnk":
        f.append("SUITE_RE does not read sgfnk as its own cell (got %r)" % (m and m.group(2)))

    # (v0.16.6, v0.16.7, v0.16.9, v0.16.10) the named release exceptions: exactly these, each bound to its own version, tree and diff only
    if sorted(RELEASE_EXCEPTIONS) != ["v0.16.10", "v0.16.6", "v0.16.7", "v0.16.9"]:
        f.append("release exceptions are not exactly [v0.16.10, v0.16.6, v0.16.7, v0.16.9]: %s" % sorted(RELEASE_EXCEPTIONS))
    for key, other in (("v0.16.6", "v0.16.7"), ("v0.16.7", "v0.16.9"), ("v0.16.9", "v0.16.10"), ("v0.16.10", "v0.16.6")):
        ver = key[1:]
        ek = RELEASE_EXCEPTIONS.get(key) or {}
        pb, pn = dict(ek.get("blobs") or {}), dict(ek.get("numstat") or {})
        if release_exception_problem(key, ver, pb, pn) is not None:
            f.append("the %s release exception refuses its own pinned tree" % key)
        eo = RELEASE_EXCEPTIONS.get(other) or {}
        for what, args in (("another version", (key, "0.17.0", pb, pn)),
                           ("an unnamed key", ("v0.17.0", "0.17.0", pb, pn)),
                           ("a changed lib tree", (key, ver, dict(pb, lib="0" * 40), pn)),
                           ("an extra changed file", (key, ver, pb, dict(pn, **{"lib/racecraft.lua": (1, 1)}))),
                           ("the other release's tree", (key, ver, dict(eo.get("blobs") or {}), pn))):
            if release_exception_problem(*args) is None:
                f.append("the %s release exception accepted %s" % (key, what))

    # The PC #2 deviation swaps sgf for sgfnk and nothing else; the default set keeps sgf.
    if "sgf" not in GATING_CELLS or "sgfnk" in GATING_CELLS:
        f.append("the default gating set is not {mon, spa12, sgf}: %s" % sorted(GATING_CELLS))
    saved = dict(GATING_CELLS)
    try:
        use_machine("pc2")
        if sorted(GATING_CELLS) != ["mon", "sgfnk", "spa12"] or GATING_CELLS.get("sgfnk") != saved.get("sgf"):
            f.append("--machine pc2 did not give {mon, spa12, sgfnk} at sgf's depth: %s" % GATING_CELLS)
    except KeyError as e:
        f.append("--machine pc2 failed: %r" % e)
    finally:
        GATING_CELLS.clear(); GATING_CELLS.update(saved)
    return f


def pair_selftest():
    """(v2) seeded: a suite shaped like rc0165 (a = base, b = head, t/e = extra head rows SUITE_RE also matches, and
    a base re-run as the newest row). The time rule must pick the wrong pair; the explicit pair must pick b vs a; an
    inverted pair, a missing sidecar label and a fresh side on another commit must each be refused."""
    H, B = "f" * 40, "4" * 40

    def row(lab, st):
        return {"label": lab, "file": "race_%s_x.json" % st}
    suite = ([row("rc99a_mon_%d" % n, "20261115_0%d0000" % n) for n in range(1, 7)] +
             [row("rc99b_mon_%d" % n, "20261115_0%d3000" % n) for n in range(1, 7)] +
             [row("rc99t_mon_1", "20261115_170000"), row("rc99e_mon_1", "20261115_180000"),
              row("rc99a_mon_7", "20261115_190000")])
    side = {r["label"]: {("base", B)} for r in suite if r["label"].startswith("rc99a")}
    side.update({r["label"]: {("head", H)} for r in suite if not r["label"].startswith("rc99a")})
    res = []

    def t(name, cond):
        print("  pair: %-58s %s" % (name, "ok" if cond else "FAILED"))
        res.append(bool(cond))
    fp = SUITE_RE.match(max(suite, key=stamp_of)["label"]).group(1)
    t("time rule picks fresh=rc99a (the defect being fixed)", fp == "rc99a")
    t("time rule picks prior=rc99e (the defect being fixed)", _prior_prefix_by_time(suite, fp) == "rc99e")
    DIFF = lambda a, b: False   # (R2) seeded hashes are not real commits: real git now answers "error", so seeds state the runtime
    t("explicit pair rc99b vs rc99a accepted", resolve_pair(suite, "rc99b", "rc99a", side, H, same_rt=DIFF) == ("rc99b", "rc99a", None))
    why = resolve_pair(suite, "rc99a", "rc99b", side, H)[2]
    t("inverted pair (base as --fresh) refused", why and "inverted" in why)
    s2 = {k: v for k, v in side.items() if k != "rc99b_mon_3"}
    why = resolve_pair(suite, "rc99b", "rc99a", s2, H)[2]
    t("fresh label with no sidecar record refused", why and "no runner sidecar" in why)
    why = resolve_pair(suite, "rc99b", "rc99a", side, "9" * 40, same_rt=DIFF)[2]
    t("fresh side not at the checked-out commit refused", why and "not the checked-out" in why)
    t("(v2.1) fresh side on another commit with the same runtime accepted",
      resolve_pair(suite, "rc99b", "rc99a", side, "9" * 40, same_rt=lambda a, b: a == H) == ("rc99b", "rc99a", None))
    why = resolve_pair(suite, "rc99b", "rc99a", side, "9" * 40, same_rt=lambda a, b: True)[2]
    t("(R2) prior side on another commit with the head's runtime refused", why and "runtime equals" in why)
    why = resolve_pair(suite, "rc99b", "rc99a", side, "9" * 40, same_rt=lambda a, b: True if a == H else None)[2]
    t("(R2) prior side whose comparison is a git error (None) refused", why and "git error" in why and "prior side" in why)

    def boom(a, b):
        if a == H:
            return True
        raise RuntimeError("seeded git failure")
    why = resolve_pair(suite, "rc99b", "rc99a", side, "9" * 40, same_rt=boom)[2]
    t("(R2) prior side whose comparison raises refused", why and "git error" in why and "prior side" in why)
    why = resolve_pair(suite, "rc99b", "rc99a", side, "9" * 40, same_rt=lambda a, b: None)[2]
    t("(R2) fresh side whose comparison is a git error refused", why and "git error" in why and "prior side" not in why)
    t("(R2) real same_runtime on unknown commits is None (error), not False", same_runtime("9" * 40, "8" * 40) is None)
    why = resolve_pair(suite, "rc99b", "rc99a", side, None)[2]
    t("(R1) no checked-out commit (head_commit None) refused", why and "no checked-out commit" in why)
    why = resolve_pair(suite, "rc99b", "rc99a", side, "")[2]
    t("(R1) empty head_commit refused", why and "no checked-out commit" in why)
    why = resolve_pair(suite, "rc99b", "rc99a", side, "9" * 40, same_rt=lambda a, b: False)[2]
    t("(v2.1) fresh side on another commit with a different runtime refused", why and "runtime differs" in why)
    why = resolve_pair(suite, "rc99b", "rc99b", side, H)[2]
    t("same prefix both sides refused", why and "same prefix" in why)
    why = resolve_pair(suite, "rc99b", "rc99z", side, H)[2]
    t("unknown prior prefix refused", why and "no suite rows" in why)
    s3 = dict(side)
    s3["rc99a_mon_2"] = {("base", B), ("head", H)}
    t("prior label recorded under two builds refused", resolve_pair(suite, "rc99b", "rc99a", s3, H)[2] is not None)
    s4 = {k: ({("base", H)} if k.startswith("rc99a") else v) for k, v in side.items()}
    why = resolve_pair(suite, "rc99b", "rc99a", s4, H)[2]
    t("prior side on the checked-out commit refused", why and "prior side" in why)
    # (v2 fix 15 Nov) the first live run died in load_sidecars (io/csv not imported) because no test called it:
    # read a sidecar FILE written here in the runner's format, then the real rc0165 sidecar if it is on this desk.
    import tempfile
    fd, tmp = tempfile.mkstemp(suffix=".csv")
    with os.fdopen(fd, "w", encoding="utf-8", newline="") as fh:
        fh.write("time,label,build,ref,proof,attempt,outcome\n"
                 "2026-11-15 00:22:42,rc99a_mon_1,base,%s,git-diff-quiet-ok,1,started\n"
                 "2026-11-15 00:46:55,rc99a_mon_1,base,%s,,1,done-exit-0\n"
                 "2026-11-15 00:47:10,rc99b_mon_1,head,%s,,1,done-exit-0\n" % (B, B, H))
    try:
        got = load_sidecars([tmp])
    finally:
        os.remove(tmp)
    t("load_sidecars reads a runner-format csv file", got == {"rc99a_mon_1": {("base", B)}, "rc99b_mon_1": {("head", H)}})
    real = os.environ.get("RELEASE_CHECK_SIDECAR_TEST", "")   # optional: a real rc0165 sidecar, machine-local
    if real and os.path.exists(real):
        g = load_sidecars([real])
        t("load_sidecars on the real rc0165 sidecar: a/b labels, one build each",
          len([k for k in g if k.startswith(("rc0165a_", "rc0165b_"))]) == 36
          and all(len(v) == 1 for k, v in g.items() if k.startswith(("rc0165a_", "rc0165b_"))))
    return all(res)


def selftest():
    """Check the gate's own rules, then break each rule and confirm the check complains.

    THIS TOOL HAD NO SELFTEST UNTIL NOW, and it is the one place where that mattered most: it decides whether a
    release is admissible, and five rule defects were found in it by hand on 2026-10-13. A gate that admits or
    excludes evidence deserves more scrutiny than the measurement it gates, not less.

    The rules checked are the ones whose failure would be SILENT: that every gating cell is required by
    completeness (which is what makes a CSP-3465 suite report incomplete rather than passing on the cells it
    managed, decision 0035); that character cells never gate (a 2-lap sprint could once refuse a whole release,
    decision 0027); that a gating cell with a one-run baseline is refused rather than passed, which is the state
    `sgf` sits in until cspf5 provides an interleaved baseline; and that the label grammar still matches each
    cell token with spa12 winning over its own prefix spa.
    """
    pair_ok = pair_selftest()   # (R3, review 16 Nov) below the docstring, so selftest.__doc__ is set
    fails = rule_checks()
    print("=== release_check selftest ===")
    for x in fails:
        print("  FAIL %s" % x)
    print("  %s" % ("every rule holds" if not fails else "RULES BROKEN"))

    print("\n=== seeded rule defects (untrusted until each FAILS rule_checks) ===")
    global MIN_GATING_ARM, INTERLEAVE_MAX_STREAK, DEFAULT_HEAD, CHECK_NEW_ON, SUITE_RE, CHECK_NEW_MODE, WHOLE_KEY, KEY_RE, CHECK_DECLARED
    global CHECK_ERRORS, VERVE_ERR, EXC_WORSE_BLOCKS, EXC_SUBSET, EXC_SCOPED, REL_EXC_PINNED
    allok = True
    seeds = [
        ("a gating cell dropped from the requirement", "pop_sgf"),
        ("a character cell promoted to gating", "promote_spa"),
        ("the gating requirement lowered to 1 run", "loosen"),
        ("gating depth back to 3 a side", "to3"),
        ("per-arm depth lowered to 2", "arm2"),
        ("interleaving not enforced", "nointerleave"),
        ("default head a branch name again", "head"),
        ("a new default-ON switch ignored", "newon"),
        ("pc2 deviation leaves sgf gating", "pc2keep"),
        ("sgfnk read as sgf by the label grammar", "nkre"),
        ("(B5) a new string-mode default ignored", "newmode"),
        ("(B5) evidence matched by substring again", "substr"),
        ("(B5) only R.* keys parsed again", "ronly"),
        ("(B5) DECLARED_DEFAULTS not enforced", "nodecl"),
        ("(fix164) error gate switched off", "noerr"),
        ("(fix164) CSP 'Verve error' marker changed", "errmark"),
        ("(0.16.4) named exception exempts a WORSE", "exc_worse"),
        ("(0.16.4) exception covers an uncovered metric", "exc_subset"),
        ("(0.16.4) exception leaks to other cell/suite", "exc_scope"),
        ("(0.16.6) release exception ignores its pins", "relexc"),
    ]
    for name, kind in seeds:
        saved_needed, saved_chars = dict(NEEDED_CELLS), dict(CHARACTER_CELLS)
        saved = (MIN_GATING_ARM, INTERLEAVE_MAX_STREAK, DEFAULT_HEAD, CHECK_NEW_ON, SUITE_RE)
        saved_b5 = (CHECK_NEW_MODE, WHOLE_KEY, KEY_RE, CHECK_DECLARED)
        saved_machine = dict(MACHINE_CELLS)
        if kind == "pop_sgf":
            NEEDED_CELLS.pop("sgf", None)
        elif kind == "promote_spa":
            NEEDED_CELLS["spa"] = 6
        elif kind == "loosen":
            for k in list(NEEDED_CELLS):
                NEEDED_CELLS[k] = 1
        elif kind == "to3":
            for k in list(NEEDED_CELLS):
                NEEDED_CELLS[k] = 3
            MIN_GATING_ARM = 3
        elif kind == "arm2":
            MIN_GATING_ARM = 2
        elif kind == "nointerleave":
            INTERLEAVE_MAX_STREAK = 999
        elif kind == "head":
            DEFAULT_HEAD = "dev016"
        elif kind == "pc2keep":
            MACHINE_CELLS["pc2"] = ("sgf", "sgf")
        elif kind == "nkre":
            SUITE_RE = re.compile(r"^(rc\d+[a-z]?)_(spa12|spa|bcn|mon|sgf)(?:nk)?(?:_(on|off))?_\d+$")
        elif kind == "newmode":
            CHECK_NEW_MODE = False
        elif kind == "substr":
            WHOLE_KEY = False
        elif kind == "nodecl":
            CHECK_DECLARED = False
        elif kind == "noerr":
            CHECK_ERRORS = False
        elif kind == "errmark":
            VERVE_ERR = "Verve fault"
        elif kind == "exc_worse":
            EXC_WORSE_BLOCKS = False
        elif kind == "exc_subset":
            EXC_SUBSET = False
        elif kind == "exc_scope":
            EXC_SCOPED = False
        elif kind == "relexc":
            REL_EXC_PINNED = False
        elif kind == "ronly":
            KEY_RE = re.compile(r"^([+-])(R\.[A-Z0-9_]+)\s*=\s*([^\s;]+)")
        else:
            CHECK_NEW_ON = False
        got = rule_checks()
        CHECK_ERRORS, VERVE_ERR = True, "Verve error"
        EXC_WORSE_BLOCKS, EXC_SUBSET, EXC_SCOPED, REL_EXC_PINNED = True, True, True, True
        CHECK_NEW_MODE, WHOLE_KEY, KEY_RE, CHECK_DECLARED = saved_b5
        NEEDED_CELLS.clear(); NEEDED_CELLS.update(saved_needed)
        CHARACTER_CELLS.clear(); CHARACTER_CELLS.update(saved_chars)
        MIN_GATING_ARM, INTERLEAVE_MAX_STREAK, DEFAULT_HEAD, CHECK_NEW_ON, SUITE_RE = saved
        MACHINE_CELLS.clear(); MACHINE_CELLS.update(saved_machine)
        print("  %-46s %s" % (name[:46], "caught" if got else "NOT CAUGHT"))
        allok &= bool(got)
    print("\n  %s" % ("every seeded defect caught" if allok else "SELFTEST NOT TRUSTWORTHY"))
    return 0 if (not fails and allok and pair_ok) else 1


# HEAD, not a branch name: the default used to be "dev016", which is not a local branch on PC #2 (its branch is
# pc1-dev016), so a bare run REFUSED items 4 and 6 with "could not read the diff" on 27 Oct.
DEFAULT_HEAD = "HEAD"


def main():
    global FRESH_OVERRIDE, PRIOR_OVERRIDE, HEAD_COMMIT
    if "--selftest" in sys.argv:
        return selftest()
    base, head = "origin/main", DEFAULT_HEAD
    REL_EXC_KEY = None
    for i, a in enumerate(sys.argv):
        if a == "--base" and i + 1 < len(sys.argv):
            base = sys.argv[i + 1]
        if a == "--head" and i + 1 < len(sys.argv):
            head = sys.argv[i + 1]
        if a == "--fresh" and i + 1 < len(sys.argv):
            FRESH_OVERRIDE = sys.argv[i + 1]
        if a == "--prior" and i + 1 < len(sys.argv):
            PRIOR_OVERRIDE = sys.argv[i + 1]
        if a == "--release-exception" and i + 1 < len(sys.argv):
            REL_EXC_KEY = sys.argv[i + 1]
        if a == "--sidecar" and i + 1 < len(sys.argv):
            PAIR_SIDECAR.update(load_sidecars(sys.argv[i + 1].split(",")))
        if a == "--machine" and i + 1 < len(sys.argv):
            if sys.argv[i + 1] not in MACHINE_CELLS:
                print("release_check: unknown --machine %r (known: %s)" % (sys.argv[i + 1], ", ".join(MACHINE_CELLS)))
                return 2
            print("release_check: " + use_machine(sys.argv[i + 1]))
    if bool(FRESH_OVERRIDE) != bool(PRIOR_OVERRIDE) or (FRESH_OVERRIDE and not PAIR_SIDECAR):
        print("release_check: --fresh and --prior go together, with --sidecar <runner csv[,csv]>")
        return 2
    if FRESH_OVERRIDE:
        rc_, out_, _ = sh("git", "rev-parse", "--verify", head + "^{commit}")   # (R1) must name a commit, or stop
        if rc_ != 0 or not out_.strip():
            print("release_check: --head %r is not a commit (git rev-parse --verify failed)" % head)
            return 2
        HEAD_COMMIT = out_.strip()
        print("release_check: explicit suite pair --fresh %s --prior %s (v2)" % (FRESH_OVERRIDE, PRIOR_OVERRIDE))
    print("release_check: %s against %s" % (head, base))
    for pfx in sorted(BASE_DEVIATION):
        print("release_check: " + base_deviation_note(pfx))
    rows = read_results()
    rep = Report()
    if rows is None:
        rep.refuse("results.csv", "could not read %s" % RESULTS)
        return rep.show()
    if REL_EXC_KEY:   # (v0.16.6) a named release exception replaces items 1-3 for that one release, or refuses
        check_release_exception(rep, rows, REL_EXC_KEY, head)
    else:
        fresh_prefix, suite = check_suite(rep, rows) or (None, None)
        check_not_worse(rep, suite, fresh_prefix, all_rows=rows)
        check_errors(rep, suite, fresh_prefix)
    check_evidence(rep, rows, base, head)
    check_gate(rep, base, head)
    check_docs(rep)
    return rep.show()


if __name__ == "__main__":
    sys.exit(main())
