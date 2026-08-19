# cl-piston

**A two-stroke petrol engine, simulated well enough that it has to be
started.**

<p align="center">
  <img src="docs/images/00-poster.jpg" width="520"
       alt="A flat section through the engine: finned barrel, piston with its
            rings, conrod running down to the crankpin on a centred crank web,
            and the exhaust, transfer and inlet ports picked out in the
            cylinder wall">
</p>

Every dimension in that picture comes from the same parameter block the
physics reads. The crown sits where the crank angle puts it, and the ports are
at the heights that decide when they open — so the drawing cannot show one
engine while the simulation runs another.

A ~50 cm³ air-cooled piston-ported single, in section, in 3D. The crank
turns, the piston runs, the charge moves visibly from carburettor to
crankcase to transfer ports to cylinder, burns, and leaves through the
exhaust — some of it unburned, because that is what a two-stroke does.

It does not run because a timer says so. It runs because you spun it fast
enough, with enough mixture, for a cycle to make more work than the next one
costs. Drag the piston. Open the throttle. If you were too gentle it turns
over twice and dies.

You hear it, and what you hear is computed: the bark is the pressure at the
open end of the exhaust pipe, the rattle is the piston crossing its clearance
at TDC, and neither is a recording. You see what leaves the pipe, too — the
plume is a solved velocity field that pulses once per revolution because the
port opens once per revolution.

**The design is [`docs/concept.md`](docs/concept.md)** — §1–§12, including the
physics with its equations, the milestones with their acceptance criteria, and
an explicit list of which numbers are not yet sourced.

**[`docs/DIARY.md`](docs/DIARY.md)** is the other half: what was discovered
while building it. Where the concept says what the engine is meant to be, the
diary records which of those intentions survived contact with a compiler — and,
once there is a window to look through, what the engine turned out to do that
the design had not predicted.

## Why a two-stroke

Because **the piston is the valve.** There is no camshaft and no hidden state:
every port opens and closes because a piece of metal you can see moved past a
hole you can see. The whole gas-exchange story — normally invisible, normally
taught with diagrams — is geometry in the picture.

That is also what keeps the simulation honest cheaply. Port timing is not a
table the animation reads; it is where the crown is relative to the port
window, computed once from bore, stroke and port heights, and used by *both*
the mesh builder and the flow solver.

## Where it is

**M0 — the stack stands up. ✅ done.** Six ASDF systems with the numeric core
dependency-free. A headless GL 4.5 core context through EGL draws a real GLSL
450 frame and writes a PNG; a synthesised tone goes out through PulseAudio and
lands in a WAV whose spectrum the suite measures. `vec3`/`mat4`/quaternions
written rather than depended upon, pinned by identities.

**M1 — kinematics and dynamics. ✅ done.** The engine exists as numbers.
`engine/params` is the one block everything derives from; `engine/geom` turns
it into piston positions, cylinder and crankcase volumes and port *areas*; and
`engine/cycle` integrates §3.9's equation of motion, in which the effective
inertia depends on crank angle because the piston is being accelerated and
decelerated twice per revolution. No combustion, no GL, no sound.

The engine that falls out of the parameter block:

```
bore x stroke   40.0 x 39.2 mm      displacement    49.26 cm3
rod / lambda    80.0 mm / 0.2450    clearance vol    4.582 cm3
CR trapped      7.50 : 1            CR geometric    11.75 : 1  (ratio 1.567)
crankcase       123.2 cm3, CCR 1.40 mean pist speed  9.15 m/s at 7000 rpm

port          opens   closes  duration   full area
exhaust        94.9°   265.1°   170.2°     292.3 mm2
transfer      119.9°   240.1°   120.2°     192.5 mm2
inlet         290.1°    69.9°   139.7°     272.3 mm2
blowdown       25.0°
```

Port *heights* are the primary numbers and every timing above is derived from
them — which is the right way round, because a port height is a dimension on a
drawing and a timing is a consequence of it.

Verified on this machine:

| | |
|---|---|
| core suite | 4330 checks, no GPU and no sound card |
| audio suite | 37 checks, no sound card opened |
| render suite | 25 checks on **both** backends — GL 4.5.0 NVIDIA 580.159.04 / RTX 3070, and GL 4.5 core Mesa 26.0.2 llvmpipe in software — nothing skipped on either |
| `make smoke` | `out/m0-smoke.png`, 720×900 |
| `make tone` | 439.9 Hz measured against 440.0 asked, played through PulseAudio |

**M2 — the renderer and the window. ✅ done.** Every part is generated from the
parameter block above: the barrel with its ports as real openings, the piston
with its rings and gudgeon pin, the rod, the counterweighted crank, the
flywheel and the case. An orbit camera, a movable section plane, and a GLFW
window driven by the same `draw-engine` the headless gallery uses.

![The crown uncovers the exhaust, 94.9° after top dead centre](docs/images/11-exhaust-opens.jpg)

That is the frame the milestone exists for. The crown is level with the top
edge of the exhaust window because the *same number* put both of them there —
§3.1's port height feeds the flow solver and the mesh builder alike. A wrong
port height is obvious here and nearly invisible in a table, which is why the
renderer comes before the thermodynamics.

There is no combustion yet, so the engine only turns while you drive it: hold
the up arrow and watch it spin up, let go and watch the flywheel carry it down
against §3.9's friction.

![The live window: a telemetry panel and the key legend over the sectioned engine](docs/images/16-live.jpg)

The window carries two panels drawn in a 3×5 bitmap font with no font
dependency — telemetry on the left, the key legend under it. Every number is
read from the model on the spot rather than accumulated by the window; a HUD
with its own running totals would be a second, quieter simulation able to
disagree with the first. In the frame above the crank is at 120° after top
dead centre, the exhaust is 64% open and the transfer has just cracked at 1%:
that gap is the blowdown window of §3.1, as a readout.

Verified on this machine:

| | |
|---|---|
| core suite | 4330 checks, no GPU and no sound card |
| audio suite | 37 checks, no sound card opened |
| render suite | 65 checks on **both** backends — GL 4.5.0 NVIDIA 580.159.04 / RTX 3070, and GL 4.5 core Mesa 26.0.2 llvmpipe in software — nothing skipped on either |
| `make gallery` | six frames, four at port events derived from §3.1 |

Next: **M3**, the thermodynamics — two open control volumes, compressible flow
through the ports, Wiebe heat release, Woschni heat transfer and
Benson–Brandham scavenging. The milestone where it fires.

## Running it

Everything is driven from the Makefile. The systems are found through
`CL_SOURCE_REGISTRY`, which the Makefile sets, so a checkout anywhere builds
with no symlinking into `~/quicklisp/local-projects`.

```sh
make test           # core suite — no GPU, no sound card
make test-audio     # WAV round trip and spectra — no sound card opened
make test-render    # renderer, on the GPU
make test-render-mesa   # the same suite in software on llvmpipe
make test-all       # core + audio + software renderer

make smoke          # one headless frame -> out/m2-frame.png
make gallery        # regenerate docs/images/ from the model
make live           # the window: orbit, section, drive it by hand
make tone           # synthesise, write out/m0-tone.wav, and play it
make sound-gallery  # the same, without making a noise
```

On Guix the GPU targets wrap themselves in `guix shell nvda@580 --`, because
nothing else puts the driver on the loader path. Audio needs no wrapper here:
`libpulse-simple.so.0` is in the system profile.

### Continuous integration

`.forgejo/workflows/tests.yml` runs the core suite, the audio suite and the
renderer in software on every push to `main` or a `milestone/**` branch. It
needs no GPU, no sound card and no sound server — which is precisely the claim
those two suites make, so the CI run is what keeps it true rather than
aspirational.

`make test-render-ci` is a separate target rather than an alias for
`make test-render-mesa`, because the latter wraps itself in `guix shell` and
there is no guix inside a CI container. It also sets `CL_PISTON_REQUIRE_GL`,
which turns "no GL context" from a skip into a failure: a container whose Mesa
EGL driver is missing would otherwise pass having rendered nothing at all, and
nobody looks twice at green.

`make test-render` — the GPU path — only ever runs on a workstation. A green
CI run is therefore a real result about the code and *not* a statement that
the renderer works on the hardware.

**If a render comes back black**, the cause is almost certainly two OpenGL
implementations in one process — see `src/render/preload.lisp`, which exists
to prevent it, and check `(gl:get-string :version)` first. Nothing errors when
this happens, which is what makes it worth a file of its own.

## Standing on antsim

The stack is [antsim](https://github.com/bonkzwonil/antsim)'s, deliberately.
Six files arrive from there as working code rather than as designs — the libGL
preload, the EGL context, the FBO target, the PNG writer, the array types, and
the shape of the Makefile — and the structural ideas come with them: a
dependency-free numeric core, headless rendering as the *test* path with the
window as a second consumer of the same draw call, and geometry generated from
the model's own parameters so that the drawing and the model cannot drift
apart.

Each carried file says so in its header.

## Copyright and licence

© 2026 Mathias Menzel-Nielsen.
