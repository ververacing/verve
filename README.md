<img src="icon.png" width="96" align="left" alt="Verve">

# Verve — AI that feels human

[![ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/ververacing)


A Custom Shaders Patch (CSP) Lua app for Assetto Corsa that makes the AI feel human and keep
racing, on **any** car and track. Toggle and tune everything in the in‑game panel.

## Features
- **Human pace variability** — per‑driver personality, slow lap‑to‑lap pace drift, end‑of‑stint
  tyre fade, nerves under pressure, and a slipstream tow on straights.
- **Class‑aware physics** — cold‑tyre warm‑up (slicks need heat, vintage barely), wet‑weather
  caution, and dirty‑air grip loss following closely through corners. Scaled by car class, which
  is auto‑detected (tags → name → car data) and overridable per car.
- **Our own racecraft** — cars close up and pressure, dive the inside of a corner when it's open,
  pass on the side the defender isn't, and make one clean defensive move. Per‑class tactics (an
  F1 slipstreams from far and passes precisely; a touring car dive‑bombs the inside).
  Collision‑awareness stays on, so they position, not ram.
- **Human errors** — one visible mistake per driver every few laps: a late brake and lock‑up, a
  missed apex, a snap and lift. The rate follows pace, so a rookie errs every two or three laps
  while a class's quickest driver rarely does. Offs are rare and spins rarer — open‑wheelers,
  prototypes and hypercars get half those odds, and on NASCAR and drift cars a mistake never
  becomes an off or a spin.
- **Self‑recovery** — spun or beached AI that aren't wrecked get themselves going again: gentle
  throttle + steering back to the line, reversing off walls and out of car‑to‑car locks, waiting
  for traffic before rejoining. Never touches the race start or pit exit.
- **Formula DRS discipline** — closes DRS when the game says it isn't available (outside a zone /
  out of range); in‑zone DRS is left to the game.

## Requirements
- **Custom Shaders Patch** build 3465 or newer (`REQUIRED_VERSION` in `manifest.ini`).
  Tested on 3465 and the preview builds players are on (3749–4157).
- Content Manager recommended.

## Install
- **Content Manager:** drag the `Verve` zip onto CM and confirm.
- **Manual:** unzip so the folder lands at `assettocorsa/apps/lua/Verve` (the zip is structured
  `apps/lua/Verve/…` for this). Then enable the **Verve AI** app in CM's app settings.

In game, open the **Verve AI** app from the app sidebar and enable it. You can review each car's
detected class and set per‑car levels on the grid before the lights.
The settings button on the Verve AI window opens a compact panel with the main switches; everything else is in
the app window.

## Before you race (three things that matter)
1. **The difficulty slider is real.** 80 is a beginner field, 90 an intermediate one, 100 expert pace.
   Verve makes the launcher's number the truth for every car without a driver (Content Manager's per-car grid
   levels only keep their spread around it, unless you hand-set them more than 10 apart), so start where you
   actually are — 100 is not the default, it's the top. **Driver profiles are opt-in**: unless you hit
   Randomize or assign one yourself, every car on the grid is governed by that slider.
   A car you *do* give a driver runs at that driver's own pace instead, whatever the slider says. Roughly, on a
   GT3 field: Rookie ≈ 83, Midfielder ≈ 87, Veteran ≈ 93, and the quickest named driver in a class runs at the
   **full 100** — each class's best sits at the ceiling by design, so a profiled grid is led at expert pace and
   strung out below it. The exact numbers shift by class (the same drivers on a formula field read about 82, 85,
   90 and 100) because every class has its own difficulty curve. Career events use their own curve again.
2. **Keep damage on, 50 % or more.** With damage off nothing ever retires, a wrecked car sits on the line all
   race, and the field never strings out the way a real one does.
3. **Turn off other AI mods and CSP's AI rubber‑banding / adaptation.** They write the same AI values Verve
   does. Verve watches for this and says so in its window; when it does, switch the other one off.

## Troubleshooting

**My formula / open-wheel races fall apart — cars spinning and retiring everywhere.**
Set `NEW_LATERAL_GRIP_ESTIMATION = 0` under `[AI_TWEAKS]` in Custom Shaders Patch's `new_behaviour.ini`.
CSP's lateral-grip estimation and Verve's own grip control both adjust AI grip. Each is sensible on its own —
CSP's setting genuinely *improves* stock AC — but together, on open-wheel cars, they can take a 20-car field
down to a handful of finishers. In our own testing a 20-car formula grid lost 12–20 cars with the key at 1 and
0–1 with it at 0. GT and touring cars are not affected, you do **not** need to change `FIX_GRIP_MULT`, and none
of this applies to CSP 3465 or older, where the setting does not exist.

**Cars retire or get parked more than I expect.**
Two settings matter most. Leave **damage on** at a real value rather than zero — with damage off Verve cannot
tell a wreck from a tap. And leave **Recovery on**: it is what clears a stricken car before the rest of the
field arrives. Turning Recovery off makes races worse, not purer — a field that finished intact with it on lost
five to seven cars of eighteen with it off, with roughly twice the incidents and no pace gained.

**The AI feels slower than the difficulty I chose.**
If you have assigned driver profiles, a profiled car sets its own pace and **ignores the slider** by design;
expect the quickest driver in a class to run at the level you chose and the rest to sit below it. If you have
not assigned any, every car follows the slider — see "Before you race" above for what each level means.

**The game stutters, or the log says "99% CPU occupancy" or names Verve in a "Slow script" line.**
Cap your frame rate (for example at 60, or at your screen's refresh rate) and close background apps that run
embedded web views. Verve's name in a "Slow script" log line means CSP noticed a stall while Verve was running.
On its own it does not show that Verve caused it.

**The app does not appear, or every car sits still at the lights.**
That is Verve failing to load rather than a racing problem. Check CSP's Lua log for an error on startup, and
make sure you copied the whole `Verve` folder, `lib` included.

## Notes
- Verve controls AI grip via CSP's public physics API. If you also run another AI‑grip mod
  (e.g. AI Whisperer), they'll fight over the setting — Verve detects common ones and lets you
  defer ("Control AI grip" off; self‑recovery keeps working). **Use one AI‑grip layer at a time.**
  **Only switch "Control AI grip" off if another mod is controlling AI grip.** In our tests, switching
  it off with no other grip mod made a Formula field crash more.
- Pace still scales with the **race difficulty %** for cars without a driver (a car with a driver runs at
  that driver's pace). **Base AI grip** 1.20 = stock AC (the default and the minimum: with less grip
  the AI drives too fast for its tyres and crashes); above 1.20 for extra stick.
- The **aggression slider** in Quick Race is respected — Verve uses it as the racecraft baseline for cars
  without a driver (a car with a driver uses that driver's aggression).
- **Above-expert AI** (100 to 120) is for when difficulty 100 is not hard enough. Above 100, GT3 cars at full
  difficulty get faster still. 100 = off (the normal game). Other kinds of car are unchanged.
- **Rescue crashed cars** is on by default: a stuck or wrecked car is repaired and put back on the track. Off
  leaves crashed cars to the game, and a car that can't continue retires, as in stock AC.
- **Repair damage on track** is on by default: a car put back on the track is repaired. Off, it keeps its damage and
  has to pit for it, as in stock AC.
- **Smarter dives** is off by default. On, the AI only dives up the inside from close behind, about two and a half car
  lengths: fewer hopeless lunges and tighter lines at the apex, with a little more contact overall in our tests.
- **Presets** in the Verve AI window save your settings under a name, to load or delete later. A built-in Default is always
  there. Presets don't include per‑car driver or class overrides.
- Settings and per‑car overrides are stored via CSP app storage, so **updates never wipe your
  tuning**.

## Anonymous race stats (off by default)

**Verve sends nothing unless you tick "Send anonymous race stats to improve Verve."** It is off when you
install it and stays off until you turn it on. Only races run **with Verve on** are reported — never practice
or qualifying, and nothing at all is sent from a race you run with Verve switched off. If you turn the setting
off, reporting stops immediately, including for a race already in progress.

When it is on, one small summary is sent at the end of a race, including one you leave early. The full list of
what it contains:

- **The race** — track id, layout, length, session type, whether it was a career event and which one, lap
  count, the AI level asked for and the level actually applied, car models and classes on the grid.
- **How the field did** — finishers, cars still running at the end, retirements and how many of those Verve
  retired, contact and solo incidents, crash and limp repairs, lead changes, field spread, repositions and
  whether they succeeded, parked or frozen cars, pit stops.
- **Your car** — grid and finish position, laps, best and median lap, incidents, worst damage, pit stops,
  whether you finished.
- **Every other car** — the same per‑car detail: model, class, best and median lap, incidents, damage, pit
  stops, whether it retired.
- **Conditions** — weather type and which weather controller was active, wet or dry, air and road
  temperature, time of day.
- **Your settings** — the Verve switches you are running and the applied difficulty, as a small JSON object.
- **Performance** — average frame rate, Verve's own per‑frame cost, a count of Lua errors, and the Verve file
  and line where the first one happened (file name and line only, never the error text or a path).
- **Versions** — the Verve version and the CSP build number.
- **A random install number**, generated the first time you send a report, so repeat reports from one copy can
  be grouped. It is not derived from your hardware or your account.
- **Whether the race was unattended**, so automated test runs can be excluded from human statistics.

**What is never sent:** your name, your Steam or gamer tag, any file path, any hardware id, anything about
other software on your machine, and nothing at all from practice or qualifying.

## Updating
The app checks a small `version.json` on load and shows a banner with a download link if a newer
release exists. It only **notifies and links** — it never downloads or overwrites anything.

## Packaging a release (for maintainers)
- Keep the folder name **Verve** forever (renaming orphans everyone's saved settings).
- Zip with the internal structure `apps/lua/Verve/…` so drag‑and‑drop lands correctly.
- Bump `VERSION` in `manifest.ini` **and** `LOCAL_VERSION` in `lib/update.lua` every release, and
  update `changelog.txt` and `version.json`.
- Tag the GitHub release, attach the zip, then upload the same zip + notes to OverTake.

## Credits
Verve is **original work** and contains **no code** from other AI mods. It was inspired by the
AI‑tuning ideas the community explored — notably **AI Whisperer** by Benovic Boucharenski (itself
descended from Damgam's work) — and is built on the **Custom Shaders Patch** Lua SDK by
**Ilja Jusupov (x4fab)**. Thanks to all of them.

## License
Free to use and share unmodified with a link to the official source. No selling, no re‑hosting on
mirror sites, no redistributing modified copies as your own. See `LICENSE.txt`.
