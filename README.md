# cl-piston

**A two-stroke petrol engine, simulated well enough that it has to be
started.**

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

**M0 — the stack stands up. ✅ done.**

Six ASDF systems, the numeric core dependency-free. A headless GL 4.5 core
context through EGL draws a real GLSL 450 frame into a multisampled FBO and
writes a PNG; a synthesised tone goes out through PulseAudio and lands in a
WAV that the suite measures the spectrum of. `vec3`/`mat4`/quaternions are
written rather than depended upon, and pinned by identities.

Verified on this machine:

| | |
|---|---|
| core suite | 2073 checks, no GPU and no sound card |
| audio suite | 37 checks, no sound card opened |
| render suite | 1109 checks on **both** backends — GL 4.5.0 NVIDIA 580.159.04 / RTX 3070, and GL 4.5 core Mesa 26.0.2 llvmpipe in software — nothing skipped on either |
| `make smoke` | `out/m0-smoke.png`, 720×900 |
| `make tone` | 439.9 Hz measured against 440.0 asked, played through PulseAudio |

Next: **M1**, the kinematics and dynamics, with no combustion and no GL at
all.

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

make smoke          # a headless frame -> out/m0-smoke.png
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
