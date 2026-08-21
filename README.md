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

<p align="center">
  <img src="docs/images/00-running.gif" width="480"
       alt="One revolution of the running engine in slow motion: the piston
            descends, the charge burns orange in the chamber, the exhaust port
            uncovers and a puff of smoke leaves the pipe, fresh blue charge
            loops up from the crankcase, and the crank carries it round again">
</p>

One revolution, slowed about a hundred and fifty times. Nothing in it is
animated: the crank angle is integrated, the colour in the chamber is the
burned fraction, the puff leaves when the piston uncovers the port, and the
smoke is a fluid simulation of the air around the engine being fed by the
port's actual mass flow. It is 48 frames sampled at equal *crank angles*
rather than equal times, because the engine speeds up and slows down within
a cycle and equal time steps would linger through the power stroke.

It does not run because a timer says so. It runs because you spun it fast
enough, with enough mixture, for a cycle to make more work than the next one
costs. Drag the piston. Open the throttle. If you were too gentle it turns
over twice and dies.

You hear it, and what you hear is computed: the bark is the pressure at the
open end of the exhaust pipe, the rattle is the piston crossing its clearance
at TDC, and neither is a recording. You see what leaves the pipe, too — the
plume is a solved velocity field that pulses once per revolution because the
port opens once per revolution.

**The design is [`docs/concept.md`](docs/concept.md)** — [§1](docs/concept.md#1-what-this-is-and-what-it-is-not)–[§12](docs/concept.md#12-sources), including the
physics with its equations, the milestones with their acceptance criteria, and
an explicit list of which numbers are not yet sourced.

**[`docs/DIARY.md`](docs/DIARY.md)** is the other half: what was discovered
while building it. Where the concept says what the engine is meant to be, the
diary records which of those intentions survived contact with a compiler — and,
once there is a window to look through, what the engine turned out to do that
the design had not predicted.

## The science it stands on

Nothing here is invented. The engine is assembled out of correlations and
models that have been in the literature for decades, each doing one job:

| | |
|---|---|
| **Filling and emptying** | Cylinder and crankcase as two zero-dimensional open control volumes, integrated with the first law for an open system. Ideal gas, composition-dependent `R` and `γ`. The standard treatment in Heywood. |
| **Compressible orifice flow** | Isentropic nozzle through each port, choked below the critical pressure ratio (0.528 at γ=1.4). Upstream is whichever side has the higher pressure — one function, so blowdown, transfer and crankcase blow-back are the same equation with its arguments swapped. |
| **Wiebe (1956)** | Heat release as a burned mass fraction, `x_b = 1 − exp(−a·((θ−θ₀)/Δθ)^(m+1))` with the conventional spark-ignition `a = 5`, `m = 2`. The burn *duration* is not constant: it lengthens with residual fraction and shortens with load, which is what makes the throttle feel like a throttle rather than a volume knob. |
| **Woschni (1967)** | Instantaneous heat transfer coefficient, `h_c = 3.26·B^−0.2·p^0.8·T^−0.55·w^0.8`. Without it the expansion line is wrong by a wide margin, and the expansion line is half the area of the p–V loop. |
| **Benson–Brandham (1969)** | Two-zone scavenging: incoming charge *displaces* burned gas up to a scavenge ratio `Λ_pd`, then *mixes*; plus a short-circuit fraction `σ` that goes straight out of the exhaust. Its three phases are exactly what M4's volume rendering has to show. |
| **Magneto ignition** | A 50 cm³ two-stroke has no battery — the spark comes from magnets in the flywheel, so its energy scales with crank speed and vanishes below a threshold. This is why a gentle kick fails *twice*: too little flywheel energy, and no spark to use it with. |
| **Crank-slider kinematics** | Closed form with rod obliquity, and an equation of motion whose effective inertia depends on crank angle, because the piston is accelerated and decelerated twice per revolution. |

Full citations, with what each contributes and an explicit list of what is
**not** sourced, are in [§12 of the design document](docs/concept.md#12-sources).

The models this project deliberately does *not* use yet: no CFD, no chemical
kinetics, no quasi-1D gas dynamics in the exhaust. The last of those is M9,
and it is what turns a flat torque curve into a power band.

## Why a two-stroke

Because **the piston is the valve.** There is no camshaft and no hidden state:
every port opens and closes because a piece of metal you can see moved past a
hole you can see. The whole gas-exchange story — normally invisible, normally
taught with diagrams — is geometry in the picture.

That is also what keeps the simulation honest cheaply. Port timing is not a
table the animation reads; it is where the crown is relative to the port
window, computed once from bore, stroke and port heights, and used by *both*
the mesh builder and the flow solver.

## The simulated 50

There is no configuration file, no schema and no parser, because an engine
is not a description the program reads. **It is a value the program makes.**
[`src/engine/params.lisp`](src/engine/params.lisp) has one constructor, and
the whole engine is its arguments — about fifty numbers, written in the units
a drawing uses:

```lisp
(make-engine :bore-mm 40.0d0 :stroke-mm 39.2d0 :rod-mm 80.0d0
             :trapped-cr 7.5d0 :crankcase-cr 1.40d0
             :recip-mass-g 120.0d0 :flywheel-inertia 5.0d-3
             :ignition-advance-deg 20.0d0 :afr 13.0d0
             :ports (list (make-port :name :exhaust  :kind :crown
                                     :threshold-mm 23.7d0 :height-mm 12.0d0
                                     :width-mm 25.0d0 :cd 0.80d0)
                          (make-port :name :transfer :kind :crown
                                     :threshold-mm 31.2d0 :height-mm  8.0d0
                                     :width-mm 13.0d0 :count 2
                                     :azimuth-deg 108.0d0 :cd 0.72d0)
                          ...))
```

`*engine*` is a variable holding one of those. Nothing is global about the
engine except that binding, so a test, a scenario or a comparison just makes
another and works on it — several at once if it likes.

**Which means engines can be computed.** This is the part that a
configuration file cannot do: an engine is an ordinary value produced by
ordinary code, so you can write a loop that builds a hundred of them and runs
each one. Sweeping the exhaust port up the barrel a millimetre at a time is
about ten lines, and the answer comes back as data:

```
  port height   opens     against a light load     against a heavy one
     21.0 mm    87°       5436 rpm   2.21 kW       will not pull it
     23.0 mm    93°       5728 rpm   2.56 kW       will not pull it
     25.0 mm    99°       5874 rpm   2.78 kW       will not pull it
     27.0 mm   105°       5981 rpm   2.96 kW       1792 rpm   0.45 kW
```

That is a design study, not a feature — nobody added a "port sweep" mode.
It is what falls out of the engine being an s-expression and the simulation
being a function.

*And read the last column, because the model is being honest about what it
does not have yet.* Raising the exhaust port loses power **everywhere** here
and eventually will not idle at all. On a real two-stroke it would move the
power band *up*: less at the bottom, more at the top. It does not do that
here because the gain comes from a tuned expansion chamber returning a
pressure wave to stuff the charge back in — the quasi-1D pipe of
[§7.2](docs/concept.md#72-the-pipe-is-the-instrument--and-m9-pays-for-it-twice),
which is M9 and is not built. The half of the effect whose mechanism exists
is reproduced; the half whose mechanism does not, is not.

### The same physics, a different engine

Change the bore, the stroke and the masses, scale the ports off them, and
nothing else changes — the same integrator, the same orifice equation, the
same scavenging model:

<p align="center">
  <img src="docs/images/70-family-25-cc.jpg" width="220" alt="A 25 cc engine in section">
  <img src="docs/images/70-family-50-cc.jpg" width="220" alt="The 50 cc engine in section">
  <img src="docs/images/70-family-125-cc.jpg" width="220" alt="A 125 cc engine in section">
</p>

One camera for all three, so the difference on the page is the difference in
the engines — and a banana in each, because one camera makes them comparable
with *each other* without saying how big any of them is. The meshes are built
from the block the physics reads, so this picture cannot show a size the
simulation is not running.

| | displacement | settles at | IMEP | power | delivery ratio |
|---|---|---|---|---|---|
| 25 cc | 25.4 cc | 3373 rpm | 4.29 bar | 0.61 kW | 0.71 |
| 50 cc | 49.3 cc | 3182 rpm | 4.51 bar | 1.18 kW | 0.71 |
| 125 cc | 123.7 cc | 3903 rpm | 5.69 bar | 4.58 kW | 0.72 |

**And you can drive them.** `make live ENGINE=125` opens the window on the
125, and nothing about the window is specific to the 50: the meshes, the
section plane, the charge field and the plume's domain are all derived from
whatever engine it is handed.

In the window they all look the same size, though — the camera frames each
engine from that engine's own dimensions, so a 25 and a 125 fill the viewport
identically and nothing on screen tells you which. Hence `b`, which puts the same
banana next to it as the pictures above. It's 18 cm — `*banana-length*` is
0.180 m, a supermarket banana. It does not scale with the engine, which is the entire
point of it, and it sits on the side of the crankcase the section plane
keeps, so it is still there when you cut the engine open. The one thing that does not scale is the load —
the `L` key's four settings are absolute torque constants fitted to the 50, so
on the 125 even the heaviest of them is a light one, and it will rev out
happily.

Each pulls a load of its own size. Ask the 25 to pull the 50's and it fires
five times, misfires six, and dies — which nothing in the code tests for. The
fan law is quadratic, a small engine cannot make the torque to hold a big
engine's speed, and
[§3.11](docs/concept.md#311-starting-idling-stalling--the-loop-the-whole-thing-hangs-on)'s
starting loop does the rest. Those figures are pinned by tests, so the table
cannot quietly go stale.

**Where the openness stops**, since it is better to say than to imply: every
*dimension* is yours, but the port *topology* is not. The flow solver reads
three named ports — `:exhaust`, `:transfer`, `:inlet` — and `:count` repeats a
window, so a five-port cylinder is four transfers and works. A fourth *kind*
of port would be drawn by the mesh and ignored by the physics. Reed and rotary
valves are the same boundary seen from the other side, and
[§3.3](docs/concept.md#33-port-timing-is-not-a-schedule-it-is-an-area) says why
they are the only way a piston-ported engine gets asymmetric induction.

## Why Common Lisp

Because a simulation is arithmetic, and Common Lisp is the language where
arithmetic behaves the way it does on paper until you ask it not to.

```lisp
(sqrt -1)      => #C(0.0 1.0)      ; a complex number, not NaN and not a crash
(/ 1 3)        => 1/3              ; exact, not 0 and not 0.333…
(+ 1/10 2/10)  => 3/10             ; exactly three tenths
(expt 2 200)   => 1606938044258990275541962092341162602522202993782792835301376
```

No imports, no `BigInteger`, no `decimal` module, no wrapper type. Integers do
not silently wrap at 64 bits; ratios stay exact; a real square root of a
negative number is a complex number, because that is what it is.

That arrangement has a name — the **numeric tower**. The types are stacked,
each contained in the one above, `integer ⊂ rational ⊂ real ⊂ complex`, and
an operation *climbs* when its answer will not fit where it started: `2^100`
outgrows a machine word and becomes a bignum, `3/4` is not an integer and
becomes a ratio, `√-4` has no real value and becomes a complex. The
hierarchy is not the point — plenty of languages have a `Number` class. The
point is what happens at the edge of a type: conventional arithmetic stays
put and returns a wrong answer, wrapping `2^100` to garbage and truncating
`3/4` to zero. This climbs and returns the right one.

**What this is not** is freedom from floating-point error, and it is worth
saying plainly because the claim is often overstated. `(+ 0.1d0 0.2d0)` is
`0.30000000000000004d0` here exactly as it is in C, Java and JavaScript — a
double is an IEEE 754 double everywhere. What the tower gives you is the
*choice*: reach for rationals and the answer is exact, reach for doubles and
you get the machine's arithmetic at the machine's speed.

### The part this project actually measured

The interesting thing is that the tower and the performance are the same
feature seen from two sides, and [§6](docs/concept.md#6-the-exhaust-plume--a-real-fluid-not-a-particle-trick)'s profile is the evidence.

Because `(sqrt x)` on a double **might** return a complex, SBCL derives its
type as `(or double-float (complex double-float))`. That union propagates
into every expression built on the result: the arithmetic downstream becomes
generic, and each intermediate is boxed on the heap. One `sqrt` in the
crank-slider — √(l² − r²sin²θ) — was enough to box the whole of `PIN-HEIGHT`,
and the engine was allocating 16 MB a frame.

The rod is longer than the crank throw, so that radicand cannot be negative.
Saying so, in four declarations and one helper, gave back:

| | before | after |
|---|---|---|
| allocation per frame | 16.2 MB | 12.3 MB |
| `PIN-HEIGHT` | boxed | 0 bytes |
| whole frame | 11.92 ms | 11.04 ms |

with the state after twenty thousand steps **identical to the last printed
digit**. The declarations changed no arithmetic; they told the compiler which
part of the tower this program lives in, and it emitted the same float
instructions a C compiler would.

That order — correct by default, fast by declaration — is the right way round
for a simulation. You get the physics right while the numbers still behave
like numbers, and then narrow the domain where the profiler says it matters,
without rewriting anything in another language. Julia, for one, chose the
opposite trade deliberately: `sqrt(-1)` is an error there, and you must write
`sqrt(complex(-1))`, so that a function's return type never depends on a
value. That buys type stability up front and costs you the mathematics.
Neither choice is wrong. But when the thing being built is an engine whose
correctness is judged by numbers rather than by pictures, being able to reach
for exact rationals in a test, complex roots in a derivation, and declared
doubles in the inner loop — in one language, without a rewrite between them —
is worth a great deal.

## Where it is

**M0 — the stack stands up. ✅ done.** Six ASDF systems with the numeric core
dependency-free. A headless GL 4.5 core context through EGL draws a real GLSL
450 frame and writes a PNG; a synthesised tone goes out through PulseAudio and
lands in a WAV whose spectrum the suite measures. `vec3`/`mat4`/quaternions
written rather than depended upon, pinned by identities.

**M1 — kinematics and dynamics. ✅ done.** The engine exists as numbers.
`engine/params` is the one block everything derives from; `engine/geom` turns
it into piston positions, cylinder and crankcase volumes and port *areas*; and
`engine/cycle` integrates [§3.9](docs/concept.md#39-dynamics--angle-dependent-inertia-and-why-the-flywheel-earns-its-keep)'s equation of motion, in which the effective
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
[§3.1](docs/concept.md#31-geometry-and-the-scale-it-sets)'s port height feeds the flow solver and the mesh builder alike. A wrong
port height is obvious here and nearly invisible in a table, which is why the
renderer comes before the thermodynamics.

There is no combustion yet, so the engine only turns while you drive it: hold
the up arrow and watch it spin up, let go and watch the flywheel carry it down
against [§3.9](docs/concept.md#39-dynamics--angle-dependent-inertia-and-why-the-flywheel-earns-its-keep)'s friction.

![The live window: a telemetry panel and the key legend over the sectioned engine](docs/images/16-live.jpg)

The window carries two panels drawn in a 3×5 bitmap font with no font
dependency — telemetry on the left, the key legend under it. Every number is
read from the model on the spot rather than accumulated by the window; a HUD
with its own running totals would be a second, quieter simulation able to
disagree with the first. In the frame above the crank is at 120° after top
dead centre, the exhaust is 64% open and the transfer has just cracked at 1%:
that gap is the blowdown window of [§3.1](docs/concept.md#31-geometry-and-the-scale-it-sets), as a readout.

Verified on this machine:

| | |
|---|---|
| core suite | 4330 checks, no GPU and no sound card |
| audio suite | 37 checks, no sound card opened |
| render suite | 65 checks on **both** backends — GL 4.5.0 NVIDIA 580.159.04 / RTX 3070, and GL 4.5 core Mesa 26.0.2 llvmpipe in software — nothing skipped on either |
| `make gallery` | six frames, four at port events derived from [§3.1](docs/concept.md#31-geometry-and-the-scale-it-sets) |

**M3 — it fires. ✅ done.** Two open control volumes, compressible flow through
every port, spark ignition off the flywheel magneto, Wiebe heat release,
Woschni heat transfer and Benson–Brandham scavenging. Checked headless, with no
picture involved.

At wide open throttle it settles on numbers that sit inside the bands [§3.12](docs/concept.md#312-the-acceptance-list--what-must-be-true-without-a-picture)
asks for:

```
peak cylinder pressure  31 – 36 bar      IMEP              5.6 – 5.9 bar
indicated power         3.4 – 3.8 kW     delivery ratio    0.68 – 0.71
trapping efficiency     0.57 – 0.61      scavenging eff.   0.88 – 0.89
peak gas temperature    2680 – 2780 K    trapped residual  0.11
```

And it behaves like an engine rather than like a script. Kick it at 1200 rpm
with the throttle cracked and it catches. Kick it with the throttle shut and it
runs badly — 32 firing cycles against 42 misfires, which is four-stroking. Kick
it at 200 rpm and it will not fire *however long you keep turning it*, because
the magneto never made a spark. Eight newton-metres stalls it.

It over-revs to about 10 000 rpm unloaded, and that is the correct answer for
now: a two-stroke's power band is made by its exhaust pipe, and the pipe is M9.

**M5 — first light on sound. ✅ done**, taken before M4. The engine is audible,
and every sample is computed: far-field pressure is the time derivative of the
volume flow at the exhaust and intake ports, piston slap is the side-thrust
reversal the dynamics already computes, and both shake a bank of modal
resonators standing in for the castings. Nothing is sampled and nothing is
looped.

```
make listen                            hear it, at 6000 rpm wide open
RPM=1800 THROTTLE=0.06 make listen     hear it idle, misfiring
make sound-gallery                     five WAVs, no sound card opened
```

It is checked the way the pictures are — headless, against files. The
fundamental lands on rpm/60 (a two-stroke fires every revolution; a
four-stroke single would give rpm/120), a throttle sweep moves it
monotonically, the top octave holds 0.066% of the audible band, and nothing
clips. Peak level is about 103 Pa at one metre, roughly right for an
unsilenced two-stroke.

Two things worth knowing. The **loudest** partial in the note is not its
fundamental — it is the structure ringing, several hundred hertz above the
firing rate — so measuring the period needs autocorrelation, not a spectrum
peak. And sound only plays near real time: below about half speed the
simulation produces less audio than the sink consumes, which is a click rather
than a slow engine, so slow motion mutes and says so.

### It runs in real time

The simulation is configurable in resolution, because sound needs it to keep
up. `:normal` is the default and is indistinguishable from the reference —
0.03% on IMEP, 0.3% on peak pressure, nothing at all on the efficiencies — for
two and a half times the speed. `k` cycles it in the window, and the HUD shows
what the simulation is actually achieving against the wall clock.

| | Δθ | realtime @6000 rpm | @9000 rpm |
|---|---|---|---|
| `:fine` | 0.25° | 0.83× | 0.74× |
| `:normal` | 0.50° | **1.84×** | **1.47×** |
| `:fast` | 1.00° | 2.45× | 2.27× |

Measured with everything running — simulation, audio, geometry and HUD. The
suite always runs at `:fine`, so a published number never comes from a
resolution nobody would publish.

The engine also has something to drive. Against a constant brake an engine
either pulls away or stalls; against a **quadratic** load — a fan, a propeller,
a vehicle against drag — every throttle opening has a speed it settles at,
which is what makes a throttle behave like one. `l` cycles the load.

**M4 — the gas picture. ✅ done.** A coarse scalar field over the section plane
carries fresh mass, burned mass and temperature; it is advected along the
Schnürle loop, fed at the transfer port and drained at the exhaust port *where
those actually are*, and burned inside a kernel at the plug whose radius is the
heat release rather than an animation of it.

![Fresh charge crossing to the exhaust — the short circuit](docs/images/42-short-circuit.jpg)

The physics is still zero-dimensional, and this is the one place the picture
claims more than the model knows. What keeps it honest is that after every step
the field's totals are scaled to the cylinder's and crankcase's actual masses —
so it can be wrong about *where* the gas is and can never be wrong about how
much there is or what it is made of. A test asserts that to a part in a
million.

**M4.1 — the ancillaries, and what things are made of. ✅ done.** A spark plug
whose gap is where the flame kernel starts, a magneto on the flywheel, the
exhaust stub M9's pipe will bolt to, and a carburettor with a slide that the
throttle visibly moves. All five come out of the same parameter block as
everything else — and one of them changed it, because putting a real plug into
an 8 mm head put the electrode 4 mm below the crown at top dead centre. The
head thickness is now derived from where the electrode has to end up.

Parts also stopped being interchangeable grey. Each carries a roughness, a
metalness and a cast fraction, lit through a GGX specular term, so sand-cast
aluminium, machined aluminium, forged piston alloy, hardened steel, ceramic and
copper read as different substances.

| with ambient occlusion | without |
|---|---|
| ![](docs/images/50-with-occlusion.jpg) | ![](docs/images/51-without-occlusion.jpg) |

The same geometry, twice. On the right the crankcase is a flat grey slab with a
rod painted on it; on the left the barrel stands on the case, the fins separate
from each other, and the rod is in front of the flywheel rather than drawn on
it. Occlusion multiplies the ambient terms only — a crevice is dark because
less of the sky reaches it, not because the key light stopped working, and
applying it to the key light would dim the flame's own glow.

It is not the hemisphere kernel the textbooks describe, which needs a buffer of
surface normals this scene had no other use for. It samples depth in *opposite
pairs* instead: on a flat face tilted away from the camera one side is nearer
by as much as the other is farther, so the pair cancels, and only a point with
both sides coming towards it is genuinely in a valley. One extra texture fetch
in place of a G-buffer, and 0.1 ms per frame at 1280×800.

**M6 — the plume. ✅ done.** The engine does not end at the exhaust port. What
leaves it is hot, dirty and buoyant, and what it then does is a fluid dynamics
problem in its own right — one that is *visible*, unlike everything inside the
cylinder. So it is simulated rather than faked: no sprites, no particle system
with a hand-drawn curve. Incompressible Navier–Stokes on a grid around the
engine, as compute shaders — semi-Lagrangian advection with a MacCormack
correction, buoyancy, vorticity confinement, and a Jacobi pressure projection,
at 3 ms a frame.

![The exhaust, four seconds after starting](docs/images/60-plume.jpg)

The engine's own castings are obstacles in the grid, so the plume wraps the
barrel and catches on the fins instead of floating through them. And the
source is not an emitter with a timer on it — every quantity comes from the
model on the step being drawn:

| injected | comes from |
|---|---|
| mass flux | the exhaust port mass flow of [§3.7](docs/concept.md#37-flow-through-the-ports--one-function-no-special-cases) |
| jet velocity | that flow through the stub bore |
| temperature | the cylinder gas as it leaves |
| smoke | the unburned fraction going with it, plus the oil in the fuel |

Three things follow from that table without anything arranging them. Traced
over one revolution at 4000 rpm: the port is shut through compression while
the charge burns to 2470 K; it cracks at 95° and blows down at **227 m/s** and
1690 K carrying almost no smoke, because what leaves first is burned products;
then the flow falls to 30 m/s, the gas cools to 560 K, and the smoke rises
twentyfold, because what leaves now is fresh charge that crossed the cylinder
without being trapped. **The blue haze of a two-stroke is the short-circuit
loss**, and here it arrives as a consequence rather than as an effect. [§5.4](docs/concept.md#54-the-gas--the-beautiful-part-and-the-honest-caveat)
shows that same charge going straight out of the port inside the cylinder;
[§6](docs/concept.md#6-the-exhaust-plume--a-real-fluid-not-a-particle-trick) shows where it ends up.

`p` turns it off, which is the easiest way to believe it.

It was also, for a while, entirely invisible — and the way it failed is the
most useful thing in this section. At the resolution the window actually
runs, the smoke field was **exactly zero**: the source disc sat centred on
the mouth of a stub that is voxelised solid through, so half of it was inside
metal by construction, and whether the other half landed in an open cell was
decided by where the grid lines fell. Every test ran at a resolution where
they fell kindly. Three more followed it — a divergence kernel that treated
the open domain edge as a wall while the pressure solve treated it as open
(which makes the pressure equation unsolvable, not merely ugly), an advection
clamp that painted the boundary cell across most of the grid, and a
once-per-frame sample of a port that opens twice per frame at 7000 rpm, which
left nineteen frames in forty with no exhaust in them at all.

A missing source renders as a clear day; a sealed box as a wall of smoke; an
overwritten field as haze; an aliased source as a jet. All four look like
plumes. Not one was found by looking at the picture — they were found by
printing peak density against resolution, residual against sweep count, and
frames-with-no-exhaust against rpm. [The diary](docs/DIARY.md) has the
measurements.

One correction the plume needed afterwards, because it is a nice example of a
number being right everywhere you look and wrong at a limit you always visit.
Smoke was driven by the *unburned* fraction of the exhaust — which is correct
about how dirty a burn is, and says that an engine which has never fired,
being as far from burned as gas can get, is the smokiest thing in the
program. It was: motored with the spark cut it peaked at four times a running
engine, and pumping plain air with the throttle shut still smoked. A worse
burn being smokier and no burn making no smoke are two different claims, and
one number was making both. Visible two-stroke haze is oil that has been
*cooked*; raw mixture through a cold engine leaves as vapour. So the smoke is
now gated on the charge the last cycle actually burned, and a motored engine
emits nothing.

Next: **M7**, forces and instruments — the arrows, the p–V diagram, the
pressure and torque traces, and the port-timing wheel.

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
make live ENGINE=125    # ...on the 125 instead, or 25
make tone           # synthesise, write out/m0-tone.wav, and play it
make sound-gallery  # the same, without making a noise

make test-app       # the shipped binary's command line — no window
make binary         # out/cl-piston, a standalone executable
make appimage       # dist/cl-piston-<version>-x86_64.AppImage
make icon           # regenerate the desktop icon from the model
```

On Guix the GPU targets wrap themselves in `guix shell nvda@580 --`, because
nothing else puts the driver on the loader path. Audio needs no wrapper here:
`libpulse-simple.so.0` is in the system profile.

### Continuous integration

The same four suites run on both remotes, and the duplication is the point.

`.forgejo/workflows/tests.yml` is the gate on day-to-day work: it runs on every
push to `main` or a `milestone/**` branch, which is where every commit
actually lands. `.github/workflows/tests.yml` runs on the release mirror, where
pushes arrive by hand — so it fires rarely, and on a *different machine*. The
upstream runs inside `node:20-bookworm`; GitHub runs on `ubuntu-latest`.
Different distribution, different Mesa, different SBCL. A green run there says
the project is not quietly depending on one container, which is the claim a
release needs and the one the upstream cannot make about itself.

Both split the work the same way. The `core` job takes the core suite and the
audio suite and installs **no** graphics stack, no sound server and no sound
card — which is precisely what those two suites claim to need, so the job is
what keeps the claim true rather than aspirational. The `render` job has Mesa
and GLFW, and takes the renderer plus the shipped binary's command line; the
latter lives there because `cl-glfw3` opens `libglfw` when it is *loaded*, and
putting it in `core` would quietly take away that job's whole argument.

`make test-render-ci` is a separate target rather than an alias for
`make test-render-mesa`, because the latter wraps itself in `guix shell` and
there is no guix inside a CI container. It also sets `CL_PISTON_REQUIRE_GL`,
which turns "no GL context" from a skip into a failure: a container whose Mesa
EGL driver is missing would otherwise pass having rendered nothing at all, and
nobody looks twice at green.

Neither runner has a display, so neither opens a window. `make test-app` calls
`main` with an argument list; it checks argv, usage and exit codes, which is
the half of the shipped binary that a release's own smoke test cannot reach.

`make test-render` — the GPU path — only ever runs on a workstation. A green
CI run is therefore a real result about the code and *not* a statement that
the renderer works on the hardware.

**If a render comes back black**, the cause is almost certainly two OpenGL
implementations in one process — see `src/render/preload.lisp`, which exists
to prevent it, and check `(gl:get-string :version)` first. Nothing errors when
this happens, which is what makes it worth a file of its own.

## Getting a build

Releases carry two standalone artefacts, and neither needs SBCL, Quicklisp
or a checkout:

| | |
|---|---|
| **Linux** | `cl-piston-<version>-x86_64.AppImage` — `chmod +x` and run |
| **Windows** | `cl-piston-<version>-windows-x86_64.zip` — unpack and run |

```sh
cl-piston --help      # the options, and the keys the window responds to
cl-piston --check     # what this machine offers: graphics, audio
```

Both want a graphics driver with OpenGL 4.5, which is any GPU driver of the
last decade. Sound is optional and its absence costs the sound and nothing
else — PulseAudio or ALSA on Linux, winmm on Windows.

The boundary is the interesting part, and `docs/shipping.md` argues it in
full. In short: **GLFW is bundled** because it is not installed on a stock
Ubuntu desktop and "install libglfw3 first" is not a way to hand somebody an
engine to look at. **OpenGL never is**, on either platform — it belongs to
the graphics driver, it has to match the kernel module actually loaded, and a
second GL implementation in the process is exactly the trap
`src/render/preload.lisp` exists to prevent. **The audio libraries never
are** either, for a related reason: they are clients of a daemon already
running on the user's machine.

There is no data directory in either package. The engine is generated from
`src/engine/params.lisp` and the meshes from the engine, so the package is
the executable and its one library — which is one thing here that is simpler
than in antsim, where the same design ships a folder of scenario files and
needs a search path with three answers.

A release is a tag, and the version in `cl-piston.asd` is the single source
of truth: both release workflows refuse a tag that disagrees with it.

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

cl-piston is free software: you may use it, study it, modify it and pass it
on under the terms of the [GNU General Public License](COPYING) as published
by the Free Software Foundation, either version 3 of the licence, or (at your
option) any later version.  It is distributed in the hope that it will be
useful, but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the licence for the
details.
