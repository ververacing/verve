"""Did the machine keep real time?

Assetto Corsa's CPU occupancy warning means the physics thread is out of budget; when that happens the simulation
stops advancing one sim-second per wall-second and every wall-clock-based judgement the harness makes (lap budgets,
"stopped" detection, the pit-box timeout) drifts with it. Nothing in the diag recorded it, so this measures it after
the fact and for free: the leader's own lap times come from AC (sim seconds), the wall-clock time of each of its lap
crossings comes from the diag snapshots, and the ratio of the two is how fast the world actually ran.

1.00 = real time. Below ~0.95 the machine was behind and that race's wall-clock-derived numbers are suspect.
Resolution is the diag snapshot interval (~8 s), so read the median over several laps, not a single lap.

On a --practice/--quali weekend only the RACE session is measured. A weekend opens a fresh diag and feed file
per session, but the new files open a moment before AC reports the new session, so the race's files can start
with the tail of qualifying, and lap numbers from the two sessions then share one table: a qualifying lap time
gets divided by a race wall-clock interval and the answer is wrong with no warning on it. Reproduced on a
synthetic weekend 2026-09-24 (race at 1.00, qualifying tail at 0.60): before this, the tool reported worst lap
0.600 and called a race that had kept real time suspect. Reported from PC #2 as "0 usable laps" the same day.

    python tools/realtime.py <diag_race_*.jsonl> [race_out_*.json]
    python tools/realtime.py --all          # every scored race in this folder, grouped by grid size
"""
import glob
import json
import os
import statistics
import sys

MIN_LAPS = 3          # fewer than this and the +-8 s snapshot resolution swamps the answer
SNAP_S = 8.0          # the diag snapshot interval: every wall-clock anchor taken from it carries this much error
LAP1_MAX_ERR = 0.03   # refuse a lap-1 ratio whose anchor error exceeds this fraction - see lap1_ratio()
SUSPECT = 0.95        # below this the race ran slower than real time


def _rows(diag_path):
    out = []
    with open(diag_path, encoding="utf-8") as f:
        for line in f:
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if d.get("grid") and d.get("t"):
                out.append(d)
    return out


def _sim_laps_from_feed(diag_path, car, lap_window=None):
    """{lap number: sim seconds} for one car, from the LAST session in the race feed.

    AC only writes race_out when a session ends cleanly, and some tracks never do - no Baku race on either machine
    has produced one. The feed's lap events carry the sim lap time, and its own `t` is SIM time (verified: the gap
    between consecutive lap events equals the lap time to 0.1 s), so the feed alone cannot give a real-time ratio -
    but combined with the diag's wall-clock `t` it can.

    Which session a feed line belongs to is written down nowhere in the feed: checked every file in verve_feed on
    2026-09-24 and the header carries only track/laps/cars, with `laps` 0 even for a race because the header is
    emitted before AC has filled raceSessionLaps in. `t` cannot mark the boundary either - battle events are
    back-dated to the start of the fight, so `t` already steps backwards by 1-3 s dozens of times inside an
    ordinary single-session file (46-263 times per file across those 93 files). The lap numbering can: per car it
    is strictly increasing within a session (no exception in any of the 93 files), so a lap event that does not
    increase is the start of a new session. Keep the last run only - the race is the last session of a weekend,
    and both files are opened by the same session reset, so the diag's last session block and the feed's last run
    are the same session.

    lap_window is (lowest, highest) lap number the diag's race rows show for this car. Laps outside it are dropped:
    sibling() pairs the feed to the diag by timestamp within 3 minutes, so a mis-paired feed is possible, and
    returning no laps - the caller then reports "not measurable" - beats returning a wrong ratio.
    """
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import race_card
    feed = race_card.sibling(diag_path, "feed")
    if not feed or not os.path.exists(feed):
        return {}
    laps = []                                     # (lap number, sim seconds), in the order the feed wrote them
    with open(feed, encoding="utf-8") as f:
        for line in f:
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if (d.get("e") or d.get("type")) != "lap" or d.get("car") != car:
                continue
            # lap_ms is AC's own lap timer (sim time; ms, the > 1000 branch below converts). time_s is a delta of the
            # feed's os.clock, i.e. WALL time (feed.lua:39) - a fallback only; a ratio built on it is wall over wall.
            t = d.get("lap_ms") or d.get("time_s") or d.get("time")
            n = d.get("lap") or d.get("n")
            if t and n:
                t = float(t)
                laps.append((int(n), (t / 1000.0 if t > 1000 else t, d.get("t"))))   # (lap time, sim clock at the event)
    start = 0                                     # first index of the last run of increasing lap numbers
    for k in range(1, len(laps)):
        if laps[k][0] <= laps[k - 1][0]:
            start = k
    out = dict(laps[start:])
    if lap_window:
        lo, hi = lap_window
        out = {n: t for n, t in out.items() if lo <= n <= hi}
    return out   # {lap: (lap time s, feed sim clock s or None)}


def _header_t(diag_path):
    """Wall-clock time the diag header was written = the session reset the feed's sim clock counts from."""
    try:
        with open(diag_path, encoding="utf-8") as f:
            for line in f:
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                if d.get("hdr"):
                    return d.get("t")
                if isinstance(d.get("grid"), list):
                    return None
    except OSError:
        return None
    return None


def _first_motion(diag_path, rows):
    """(wall t, feed sim t) of the start: the first diag snapshot and the first feed state with a car above 20 km/h."""
    wall = next((r["t"] for r in rows if any((c.get("spd") or 0) > 20 for c in r["grid"])), None)
    if wall is None:
        return None
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import race_card
    feed = race_card.sibling(diag_path, "feed")
    if not feed or not os.path.exists(feed):
        return None
    try:
        with open(feed, encoding="utf-8") as f:
            for line in f:
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                if d.get("type") == "state" and any((c.get("spd") or 0) > 20 for c in d.get("cars", [])):
                    return wall, float(d.get("t") or 0)
    except OSError:
        return None
    return None


def _race_rows(rows):
    """The last session's rows - the race on a weekend, the only session on a plain quick race.

    diag.lua stamps every row with `session` (3 = race) and `sessionIdx`, and a weekend writes one file per
    session, so normally every row here is already the race. Not always: the new file opens a moment before AC
    reports the new session, so the race's file can start with the tail of qualifying, and those rows still carry
    the previous session's LAP COUNT (race_card.build hit the same thing on 2026-09-21 and trims it the same way).
    Left in, they put one session's lap numbers into the same crossing table as another's. Files old enough to
    predate the session field are left alone - they are single-session quick races.
    """
    if not any("session" in r for r in rows):
        return rows
    race = [r for r in rows if r.get("session") == 3]
    if not race:                                  # a practice- or qualifying-only run (the solo pace runs)
        key = (rows[-1].get("session"), rows[-1].get("sessionIdx"))
        race = [r for r in rows if (r.get("session"), r.get("sessionIdx")) == key]
    # the first snapshots of a session can still carry the previous one's lap count: start at the first lap-0 row
    k0 = next((k for k, r in enumerate(race) if r.get("leaderLap", 0) == 0), 0)
    return race[k0:]


def ratio(diag_path, race_out_path):
    """(whole-race ratio, worst lap, laps_measured, cars) for the leader, or (None, None, 0, 0) if not measurable.

    The first value is sim seconds over wall seconds across every measurable lap - the number to gate on; the worst
    single lap is at the diag's 8 s resolution and only says whether one lap stalled.

    KNOWN LIMITATION (v5, 26 Nov): the leader's crossings are rows where AC's lapCount went up; they are paired by ORDER with the
    feed's lap events (Verve's own spline-based count). If the leader loses an AC lap (lapCount skips), the two lists differ by one
    before that point; pairing from the END limits it to earlier laps. Hardening for later: pair by nearest time after the
    first-motion anchoring instead of by order."""
    use_feed = not race_out_path or not os.path.exists(race_out_path)
    rows = _rows(diag_path)
    if len(rows) < 8:
        return None, None, 0, 0
    rows = _race_rows(rows)                       # a weekend file can open with the tail of qualifying
    if len(rows) < 8:
        return None, None, 0, 0
    last = rows[-1]
    # spline is recorded x1000, so normalise before using it to pick the leader
    leader = max(last["grid"], key=lambda c: c.get("lap", 0) + min((c.get("spline", 0) or 0) / 1000.0, 1.0))
    car = leader.get("i")
    seen = [c["lap"] for r in rows for c in r["grid"] if c.get("i") == car and "lap" in c]
    window = (min(seen), max(seen)) if seen else None
    if use_feed:
        sim = _sim_laps_from_feed(diag_path, car, window)
    else:
        try:
            with open(race_out_path, encoding="utf-8") as f:
                session = json.load(f)["sessions"][-1]
        except (ValueError, KeyError, IndexError, OSError):
            return None, None, 0, 0
        sim = {l["lap"]: (l["time"] / 1000, None) for l in session.get("laps", [])
               if l.get("car") == car and l.get("time", 0) > 10000}
    if len(sim) < MIN_LAPS:
        return None, None, 0, len(last["grid"])
    # Wall-clock time of each of the leader's LINE CROSSINGS, read from the spline wrapping (x1000 in the diag), not
    # from AC's lap counter: AC drops a lap after a teleport about half the time, so pairing the feed's lap N (Verve's
    # own count, spline-based) with the diag's lap-N increment went one lap out after any reposition and produced a
    # uniformly wrong ratio - 0.767 median = worst on a race that ran at 0.999, PC #2 2026-09-24. A wrap counts as a
    # crossing only after the car has been seen in the first and second halves of the lap since the previous one
    # (the grid-before-the-line start at 0.998 -> 0.02 is not a lap), which is the same half-lap rule Verve's counter
    # and therefore the feed's lap events use, so the two lists pair by ORDER.
    # (v5, 26 Nov) a crossing is a row where AC's own lapCount (the diag 'lap') went up: teleports across the line (lapCount unchanged) and
    # set-backs never count, and short laps are not missed (the old > 0.85 -> < 0.15 spline window found 5 of 12 on BH Indy). See
    # pc2/desk_prereg_20261126_realtime.md amendment 2.
    crossings, prev_lap = [], None
    for r in rows:
        c = next((x for x in r["grid"] if x.get("i") == car), None)
        if c is None or c.get("lap") is None:
            continue
        lap = c["lap"]
        if prev_lap is not None and lap > prev_lap:
            crossings.append(r["t"])
        prev_lap = lap
    events = [sim[k] for k in sorted(sim)]          # (lap time, sim clock) in order
    n = min(len(crossings), len(events))
    if n < MIN_LAPS:
        return None, None, n, len(last["grid"])
    # Pair from the END: the leader's last crossing is the same physical event in both files (nothing follows it),
    # whereas the first can differ - the feed may not carry the first completed lap. Per-lap ratios at the 8 s
    # resolution, laps 2..n of the paired tail.
    cw, ev = crossings[-n:], events[-n:]
    rs = [ev[j][0] / (cw[j] - cw[j - 1]) for j in range(1, n) if cw[j] - cw[j - 1] > 5]
    if len(rs) < MIN_LAPS - 1:
        return None, None, len(rs), len(last["grid"])
    # The whole-race ratio, anchored on FIRST MOTION in both files (the start: the same physical moment, +-8 s in
    # the diag, +-1 s in the feed) and on the leader's last crossing. The feed's sim clock does start at 0, but at
    # a moment that is the track load plus the grid wait before the diag header - up to a minute, and it varies -
    # so the reset is not an anchor (it read 1.056 on races that ran at 1.00). Which feed lap event is the last
    # crossing is found by prediction (ratio ~1), never by counting laps: a dropped lap count or a missed 8 s wrap
    # cannot shift it by 110 s.
    span = None
    motion = _first_motion(diag_path, rows)
    if motion and ev[-1][1] is not None:
        wall_m, sim_m = motion
        predicted = sim_m + (cw[-1] - wall_m)
        cand = [e for e in events if e[1] is not None and abs(e[1] - predicted) < 60]
        if cand and cw[-1] - wall_m > 30:
            e_last = min(cand, key=lambda e: abs(e[1] - predicted))
            span = (e_last[1] - sim_m) / (cw[-1] - wall_m)
    if span is None:                               # race_out path, or no usable anchor: sum the paired laps
        span = sum(e[0] for e in ev[1:]) / (cw[-1] - cw[0])
    return round(span, 3), round(min(rs), 3), len(rs), len(last["grid"])


def lap1_ratio(diag_path):
    """Sim seconds per wall second across the leader's FIRST lap, or None if it cannot be measured.

    Needs the feed's first-lap event (dev016 f240f85: feed.lua used to gate lap events behind `p.lap >= 1`, so on
    0.15.3 and earlier this returns None and that is not a fault). Wall duration runs from first motion - the grid
    actually releasing, not the session clock - to the leader's first spline wrap. A standing start is slower in sim
    time than a flying lap, which is fine: the ratio is sim over wall, so the start's own slowness cancels.
    """
    rows = _rows(diag_path)
    if len(rows) < 4:
        return None
    rows = _race_rows(rows)
    if len(rows) < 4:
        return None
    last = rows[-1]
    leader = max(last["grid"], key=lambda c: c.get("lap", 0) + min((c.get("spline", 0) or 0) / 1000.0, 1.0))
    car = leader.get("i")
    motion = _first_motion(diag_path, rows)
    if not motion:
        return None
    wall_m, _ = motion
    # the leader's first real line crossing, by the same half-lap rule ratio() uses (a grid sitting at 0.998 and
    # rolling to 0.02 is not a lap)
    prev_sp, seen_lo, seen_hi, first_cross = None, False, False, None
    for r in rows:
        c = next((x for x in r["grid"] if x.get("i") == car), None)
        if c is None:
            continue
        sp = (c.get("spline") or 0) / 1000.0
        if prev_sp is not None and prev_sp > 0.85 and sp < 0.15 and seen_lo and seen_hi:
            first_cross = r["t"]
            break
        if sp < 0.5:
            seen_lo = True
        else:
            seen_hi = True
        prev_sp = sp
    if first_cross is None or first_cross - wall_m < 10:
        return None
    sim = _sim_laps_from_feed(diag_path, car, None)
    if not sim:
        return None
    # it must BE lap 1, not merely the earliest lap the feed happens to carry. On 0.15.3 the feed skips each
    # car's first lap, so the earliest key is 2, and pairing lap 2's sim time with lap 1's wall duration
    # returns a plausible-looking number that means nothing (0.997 on a race whose lap 1 was never recorded).
    if min(sim) != 1:
        return None
    lap1 = sim.get(1)
    if not lap1 or not lap1[0] or lap1[0] < 10:
        return None
    # Both wall anchors come from 8 s diag snapshots, so each carries up to 8 s of error: on a 130 s lap that
    # is +-12% combined, against a start penalty we are trying to resolve at a few percent. WORSE, the error
    # is not symmetric - AC times lap 1 from the lights, while _first_motion fires when a car first exceeds
    # 20 km/h, so the wall interval systematically EXCLUDES the launch that the sim time includes and the
    # ratio is biased high by construction (measured 1.085 on a race whose whole-race figure was 0.994).
    # Refuse rather than return a number that looks like a measurement. This becomes usable the moment the
    # diag records a wall+sim pair at the green light and at the leader's first crossing - see the 0.16 list.
    wall = first_cross - wall_m
    if 2 * SNAP_S / wall > LAP1_MAX_ERR:
        return None
    return round(lap1[0] / wall, 3)


def feed_ratio(diag_path):
    """(median, worst, n) real-time ratio from the FEED ALONE: AC's lap timer (lap_ms, sim) over the feed's own lap
    duration (time_s, a delta of os.clock = wall), per lap event, laps 2+. ~1 Hz resolution, no diag pairing, no 8 s
    anchors. None if the feed or lap_ms is missing (feeds before 0.15 carry no lap_ms)."""
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import race_card
    feed = race_card.sibling(diag_path, "feed")
    if not feed or not os.path.exists(feed):
        return None
    rs = []
    with open(feed, encoding="utf-8", errors="replace") as f:
        for line in f:
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if d.get("type") == "lap" and d.get("lap_ms") and d.get("time_s") and (d.get("lap") or 0) >= 2                     and not d.get("first") and d["time_s"] > 20:
                rs.append(d["lap_ms"] / 1000.0 / d["time_s"])
    if len(rs) < MIN_LAPS:
        return None
    return round(statistics.median(rs), 3), round(min(rs), 3), len(rs)


def sim_clock_ratio(diag_path, feed=None):
    """{'race', 'lap1', 'worst60', 'rows'} from the feed's OWN two clocks (0.16): sim_ms (AC's session clock) over t (wall),
    both stamped on every line at the same 1 Hz tick, so there is no diag pairing and no 8 s anchor error. race = race_start
    (else the first moving state) to the last state; lap1 = race_start to the first first-lap event (the leader's); worst60
    = the slowest 60 s stretch of state rows. Only the last session counts (sim_ms resets at each session start). None when
    the feed predates sim_ms."""
    if feed is None:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import race_card
        feed = race_card.sibling(diag_path, "feed")
    if not feed or not os.path.exists(feed):
        return None
    lines = []
    with open(feed, encoding="utf-8", errors="replace") as f:
        for line in f:
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if "sim_ms" in d and "t" in d and -1e9 < d["sim_ms"] < 1e10:      # (the first 0.16 build wrote -9.2e18 before the session clock ran)
                lines.append(d)
    states = [d for d in lines if d.get("type") == "state"]
    if len(states) < 10:
        return None
    cut = 0                                  # the last session: after the last time sim_ms went backwards between states
    for k in range(1, len(states)):
        if states[k]["sim_ms"] < states[k - 1]["sim_ms"] - 1000:
            cut = k
    t_from = states[cut]["t"]
    states = states[cut:]
    lines = [d for d in lines if d["t"] >= t_from]
    start = next((d for d in lines if d.get("type") == "race_start"), None)
    if start is None:
        start = next((d for d in states if d.get("sim_ms", 0) > 0), states[0])
    end = states[-1]
    out = {"rows": len(states), "race": None, "lap1": None, "worst60": None}
    if end["t"] - start["t"] > 30:
        out["race"] = round((end["sim_ms"] - start["sim_ms"]) / 1000.0 / (end["t"] - start["t"]), 3)
    first = next((d for d in lines if d.get("type") == "lap" and d.get("first") and d["t"] > start["t"]), None)
    if first and first["t"] - start["t"] > 10:
        out["lap1"] = round((first["sim_ms"] - start["sim_ms"]) / 1000.0 / (first["t"] - start["t"]), 3)
    run = [d for d in states if d["t"] >= start["t"]]
    worst, j = None, 0
    for k in range(len(run)):
        while j < k and run[k]["t"] - run[j]["t"] > 60:
            j += 1
        if j < k and run[k]["t"] - run[j]["t"] >= 55:
            r = (run[k]["sim_ms"] - run[j]["sim_ms"]) / 1000.0 / (run[k]["t"] - run[j]["t"])
            worst = r if worst is None or r < worst else worst
    out["worst60"] = round(worst, 3) if worst is not None else None
    return out


def _sibling(diag_path):
    """The race_out AC wrote for this race (race_card already knows how to find it)."""
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__))))
    import race_card
    return race_card.sibling(diag_path, "race_out")


def main():
    args = sys.argv[1:]
    if args and args[0] == "--all":
        import collections
        by = collections.defaultdict(list)
        for f in sorted(glob.glob("diag_race_*.jsonl")):
            med, worst, n, cars = ratio(f, _sibling(f))
            if med:
                by[cars].append(med)
        print("sim seconds per wall second (1.00 = the machine kept real time):")
        for cars in sorted(by):
            v = by[cars]
            flag = "  <-- SUSPECT" if statistics.median(v) < SUSPECT else ""
            print(f"  {cars:>2} cars  n={len(v):>3}  median {statistics.median(v):.3f}  worst {min(v):.3f}{flag}")
        return
    if not args:
        print(__doc__)
        return
    diag = args[0]
    sc = sim_clock_ratio(diag)
    if sc and sc["race"] is not None:
        print(f"sim clock: real-time ratio {sc['race']:.3f} over the race, worst 60 s {sc['worst60']}, lap 1 {sc['lap1']}"
              + ("  -- SLOWER THAN REAL TIME" if sc["race"] < SUSPECT else "")
              + "   (the feed's sim_ms over its wall clock, 1 Hz: the primary figure when present)")
    fr = feed_ratio(diag)
    if fr:
        fmed, fworst, fn_ = fr
        print(f"feed timer: real-time ratio {fmed:.3f} median over {fn_} laps, worst lap {fworst:.3f}"
              + ("  -- SLOWER THAN REAL TIME" if fmed < SUSPECT else "")
              + "   (AC's lap timer over the feed's wall clock: the primary figure)")
    med, worst, n, cars = ratio(diag, args[1] if len(args) > 1 else _sibling(diag))
    l1 = lap1_ratio(diag)
    if med is None:
        print(f"not measurable ({n} usable laps)")
        return
    print(f"{cars} cars, {n} laps: paired ratio {med:.3f} (whole race), worst lap {worst:.3f}   (diag crossings, +-8 s anchors; secondary)"
          + ("  -- SLOWER THAN REAL TIME, treat this race's timings as suspect" if med < SUSPECT else ""))
    # lap 1 separately: the whole-race figure averages it away and the worst-lap figure excludes it outright,
    # so a start-load spike is invisible in both. None on builds before the feed's first-lap event.
    if l1 is not None:
        print(f"  lap 1 (the start): {l1:.3f}"
              + ("   <-- the START is the slow part, not the race" if l1 < med - 0.02 else ""))
    else:
        print("  lap 1 (the start): not measurable")
        print("    either this build's feed carries no first-lap event, or the 8 s snapshot anchors")
        print("    leave more error than the effect being measured - see lap1_ratio()")


if __name__ == "__main__":
    main()
