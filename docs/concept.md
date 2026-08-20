# cl-piston — a two-stroke engine you can start by hand

Design document — v1, August 2026

---

## 1. What this is, and what it is not

A single-cylinder two-stroke petrol engine, simulated honestly enough that
it has to be *started*, and drawn well enough that watching it is the point.

You see it in section. The crank turns, the piston runs, the charge moves —
visibly — from carburettor to crankcase to transfer ports to cylinder, burns,
and leaves through the exhaust. Some of it leaves through the exhaust
*without burning*, because that is what a two-stroke does, and being able to
watch that happen is worth more than a paragraph explaining it.

You hear it, and what you hear is computed. The bark is the pressure at the
open end of the exhaust pipe, the rattle is the piston crossing its clearance
at TDC, and neither is a recording (§7). You see what leaves the pipe, too:
the plume is a solved velocity field, it pulses once per revolution because
the port opens once per revolution, and it goes blue when the engine is
running badly (§6).

It does not run because a timer says so. It runs because you spun it fast
enough, with enough mixture, for a cycle to make more work than the next one
costs. Drag the piston. Open the throttle. If you were too gentle it turns
over twice and dies.

**What it is not.** Not an engine design tool: nobody should port a real
cylinder from this. Not CFD — there is no three-dimensional flow solver here
and §5.4 is explicit about the picture being a plausible story told over a
zero-dimensional model. Not a general IC-engine framework; it is one engine,
built well.

### 1.1 The subject, and why this one

A **~50 cm³ air-cooled, piston-ported, loop-scavenged single** — the scooter,
chainsaw and moped engine.

Chosen for one reason above all others: **the piston is the valve.** There is
no camshaft, no valve train, no hidden state. Every port opens and closes
because a piece of metal you can see moved past a hole you can see. The whole
gas-exchange story — the part of engine operation that is normally invisible
and taught with diagrams — is *geometry in the picture*.

That is also what makes the simulation honest cheaply. Port timing is not a
table the animation reads. It is where the crown is relative to the port
window, computed once from bore, stroke and port heights, and used by both
the mesh builder and the flow solver (§2.1).

The second reason: a two-stroke fires every revolution and has a violently
uneven torque curve within one turn, so the flywheel *visibly* earns its
keep, and the within-cycle speed fluctuation is something you can watch
rather than a number in a table.

---

## 2. Design principles

### 2.1 The picture is generated from the model

One parameter block (§3.1) holds the engine. The mesh builder reads it to cut
the ports; the flow solver reads it to know when they open. There is no
second copy of the geometry, and therefore no way for the animation and the
physics to drift apart.

This is carried over from antsim, whose ant mesh is generated from the same
skeleton tables the vertex shader articulates, "so that the drawing and the
articulation cannot drift apart." It is the single most valuable structural
idea in that project and it applies here more strongly, because here the
geometry *is* the valve timing.

### 2.2 Every calibrated number names its source

Each fitted or chosen constant is a `defparameter` whose docstring names the
correlation, measurement or published table it came from. A number nobody can
trace is a number nobody can correct. §12 is the bibliography those docstrings
point into, and it is explicit about which numbers are still unchecked.

### 2.3 Headless is the test path

Every frame is capturable to PNG with no window and no window server, through
EGL. That is what makes a renderer testable at all, and what lets a
regression be *looked at* rather than described. The live window is the
second consumer of the same draw call, never a fork of it.

### 2.4 Determinism

The integrator advances in fixed **crank-angle** steps. Same initial state,
same control inputs, same run — bit-for-bit. The window's wall clock scales
how much crank angle passes per frame; it never changes what the engine does.

### 2.5 The core knows nothing about graphics

`cl-piston` — geometry, thermodynamics, dynamics — has no dependencies at
all. It builds, runs and is tested on a machine with no GPU and no graphics
stack. Only `cl-piston/render` knows that OpenGL exists. This is antsim's
§4.1 split and it is worth having for the same reasons: the physics can be
tested in CI, and a rendering bug can never be a physics bug in disguise.

### 2.6 Slow motion is a first-class mode

At 7000 rpm a cycle is 8.6 ms. Everything interesting — blowdown, the
transfer streams meeting, the flame kernel, short-circuit loss — happens
inside it. The clock therefore runs *down* as readily as up: 0.001× is a
normal working speed, and the shipped default view of combustion is slower
than real time, not faster.

### 2.7 Nothing is sampled, nothing is faked

There is no recorded engine note in this project and no hand-authored smoke
curve. The sound is radiated from pressures the model computed (§7); the
plume is a fluid solver fed by the exhaust port's actual mass flow (§6); the
flame is the heat release curve (§5.5). Where a shortcut is taken it is named
as one — §5.4 is the single place the picture claims more than the model
knows, and it says so in its own heading.

The test is simple: if a subsystem would still produce something plausible
with the engine model disconnected, it is a gimmick and does not belong.

---

## 3. The engine model

### 3.1 Geometry, and the scale it sets

One block, from which everything else derives. The values below are a
plausible 50 cm³ air-cooled piston-port single of the moped/scooter class;
§12 records which of them are chosen and which still need pinning to a
source.

| | | |
|---|---|---|
| Bore | `B` | 40.0 mm |
| Stroke | `S` | 39.2 mm |
| Swept volume | `V_s` | 49.26 cm³ (derived) |
| Piston area | `A_p` | 1256.6 mm² (derived) |
| Crank radius | `r = S/2` | 19.6 mm |
| Conrod centres | `l` | 80.0 mm |
| Rod ratio | `λ = r/l` | 0.245 |
| Clearance volume | `V_c` | 4.59 cm³ |
| Trapped compression ratio | `CR_t` | 7.5 : 1 |
| Geometric compression ratio | `CR_g` | 11.7 : 1 (derived) |
| Crankcase volume at BDC | `V_cc` | 123 cm³ |
| Crankcase compression ratio | `CCR` | 1.40 |
| Reciprocating mass | `m_rec` | 120 g |
| Crank + flywheel inertia | `J₀` | 5.0 × 10⁻³ kg·m² |

**Two compression ratios, and only one of them is the engine's.** The
geometric ratio is computed over the full stroke and is the number stamped on
the box. The **trapped** ratio is computed from where the exhaust port closes,
because until that moment the cylinder is still open to atmosphere and
nothing is being compressed. It is the trapped ratio that sets peak pressure,
knock margin and thermal efficiency, and a two-stroke's two numbers differ by
a factor of about 1.6. Both are derived from geometry here; neither is
entered by hand, so they cannot disagree.

**Port timing.** All angles from TDC, positive after.

| Port | Opens | Closes | Duration |
|---|---|---|---|
| Exhaust | 95° | 265° | 170° |
| Transfer (×2 + boost) | 120° | 240° | 120° |
| Inlet (skirt-controlled) | 290° (= 70° BTDC) | 70° | 140° |

Two consequences fall straight out of the table and they are the two central
facts about this engine:

**Everything is symmetric about BDC** (or about TDC, for the inlet). The
piston uncovers a port on the way down and covers it again at the same height
on the way up, so opening and closing angles are mirror images and *cannot be
chosen independently*. A four-stroke picks its valve events freely; a
piston-ported two-stroke does not get to. This is why it needs a reed or a
rotary valve to have asymmetric induction, and why the tuned exhaust pipe of
M9 exists at all — the pipe is how you recover the charge that symmetric
timing throws away.

**Blowdown is 25°.** The exhaust opens 25° before the transfers do, and that
window is the whole margin the engine has to drop cylinder pressure below
crankcase pressure before the fresh charge is asked to enter. Too short and
the transfers blow backwards; too long and the useful expansion is thrown
away. It is a number worth putting on the HUD.

### 3.2 Kinematics — the crank-slider

Distance from crank axis to piston pin, θ measured from TDC:

```
x(θ) = r·cos θ + √(l² − r²·sin² θ)
```

Piston descent from TDC, which is what the ports care about:

```
s(θ) = x(0) − x(θ) = r(1 − cos θ) + l(1 − √(1 − λ²sin² θ))
```

Rod obliquity, the angle the conrod makes with the cylinder axis:

```
sin φ = λ · sin θ
```

Velocity and acceleration come from `dx/dθ` and `d²x/dθ²` in closed form, and
the test suite checks them against a numeric derivative of `x(θ)` at a few
hundred angles. That test is cheap and it is the one that catches a sign
error in the obliquity term, which is otherwise invisible until forces come
out wrong at M7.

Cylinder and crankcase volumes:

```
V_cyl(θ)  = V_c  + A_p · s(θ)
V_case(θ) = V_cc + A_p · (S − s(θ))
```

The second one is the part people forget the two-stroke has: the underside of
the same piston is a pump, and the two volumes are exactly out of phase. The
engine breathes with the same part it works with.

### 3.3 Port timing is not a schedule, it is an area

A port does not snap open. The crown crosses the top edge of the window and
from there the open area grows as the piston descends, bounded by the window
shape.

```
A_port(θ) = w(h) integrated over the uncovered height h = s(θ) − h_top
```

For a rectangular window with corner radii this is a smooth curve with a
short soft start; for the two transfers it is two of them, and for the boost
port a third with its own edge height. `A_port(θ)` is tabulated once at
startup over the crank-angle grid, because it depends on nothing that
changes, and the flow solver of §3.7 just indexes it.

This matters more than it sounds. With a step-function port the blowdown
pulse is a discontinuity, the integrator has to be babied through it, and the
picture shows gas appearing rather than starting to move. With an area curve
the whole thing is continuous and both problems go away.

### 3.4 Thermodynamics — filling and emptying

Cylinder and crankcase are each one **zero-dimensional open control volume**:
uniform pressure, uniform temperature, ideal gas, but *not* uniform
composition across the two volumes and not a fixed gas constant. Each volume
carries three masses — fresh charge, burned products, and (for the cylinder)
the fuel still unburned — from which `R` and `c_v` are mixed each step.

State per volume: `(m_fresh, m_burned, T)`. Pressure follows from
`p = mRT/V`. The first law for an open system, per crank angle:

```
d(m·u)/dθ = −p·(dV/dθ) + dQ_comb/dθ − dQ_wall/dθ + Σ_i (ṁ_i·h_i)/ω
dm/dθ     = Σ_i ṁ_i / ω
```

where `i` runs over the ports connected at this angle, `h_i` is the enthalpy
of whichever side is upstream, and `ω` converts the flow solver's per-second
rates into per-degree ones.

Solving for temperature and integrating `(m_fresh, m_burned, T)` for both
volumes, plus `(θ, ω)` for the crank, gives a state vector of ten numbers.
That is the entire simulation state, and it is small enough to log every step
of a cycle into a ring buffer for the instruments of §5.7 without thinking
about it.

**Integration.** Classical RK4, in **time**, with the step *bounded* in crank
angle:

```
dt = min( dt_max , Δθ_max / ω )   Δθ_max = 0.25 °CA, 0.1 °CA through combustion
```

The crank-angle bound carries the argument this paragraph was originally
written around, and that argument is unchanged: the stiff part of the problem
is the pressure rise near TDC, which is stiff *in crank angle* and stays
exactly as stiff at 1000 rpm as at 8000, so a bound chosen once is right
everywhere. Whenever the engine is turning, that bound governs and the
integrator is stepping in crank angle in all but name.

But crank angle cannot be the integration *variable*, and M1 is where that
stopped being theoretical. Rewriting §3.9's equation of motion with θ as the
independent variable gives

```
dω/dθ = ( τ − ½·(dJ/dθ)·ω² ) / ( J(θ)·ω )
```

which divides by ω — and ω is exactly zero in the two situations this project
is *about*: an engine standing still waiting to be kicked, and an engine
stalling under load (§3.11). A formulation that cannot represent a stopped
engine is no use to a simulation whose entire interaction is starting one.

Stepping in time costs nothing and removes the singularity, and `dt_max` takes
over precisely where the crank-angle bound would have been meaningless anyway.
It also turns out to be where §7.4's audio floor belongs, and to make it
simpler than it looked — see there.

### 3.5 Ignition and combustion

**On the name.** A *glow* plug is what methanol–nitro model engines use: it
stays hot, needs no timing and no electrical system, and the charge lights
whenever conditions reach it. A *spark* plug is what a petrol engine uses, and
§1.1's subject is a petrol scooter engine — so what is modelled here is spark
ignition, fired by a magneto in the flywheel. The distinction is not
pedantry: half of what follows exists only because the spark has to be
*generated*, at a time, by a machine that is itself being turned by the engine.

#### The spark is an event, not a parameter

Combustion begins because something lights it. Until M3 the plan had ignition
as a bare angle `θ_ign` feeding the heat-release curve below, which is enough
to make a running engine run and not enough to make a stopped one start. The
model therefore carries a spark with three properties:

- **When.** `θ_ign`, 10–30° BTDC, a control (§8.2).
- **Whether.** A spark either happens or it does not, and a cycle with no
  spark releases no heat at all. This is what makes an engine that is turning
  over fail to fire, which is most of §3.11.
- **How strong.** See the magneto, below.

#### The magneto, and why kicking harder helps twice

A 50 cm³ two-stroke has no battery. Ignition energy comes from magnets in the
flywheel passing a coil, so the induced EMF goes as the rate of flux change:

```
V ∝ dΦ/dt ∝ ω
```

Spark energy therefore **scales with crank speed**, and below some threshold
speed there is no usable spark at all.

This is worth the modelling because it changes the answer to §3.11's central
question. A slow kick fails for two independent reasons, not one: the flywheel
carries too little energy to survive the next compression *and* the magneto
never made a spark to survive it with. The second is the one a rider actually
experiences — an engine that will not fire however long it is turned over
slowly — and it falls out of one term rather than being a rule.

It also means the flywheel is doing three jobs at once: smoothing torque
(§3.9), carrying the engine past both dead centres, and generating the
ignition. Removing mass from it does all three kinds of damage.

#### Ignition delay and the flame kernel

A spark does not release heat; it starts a kernel that does. Between the spark
and appreciable heat release there is a delay, longer when the charge is cold,
dilute or slow-moving:

```
Δθ_delay = f(density, residual fraction, ω)
```

The Wiebe window opens at `θ_ign + Δθ_delay`, not at `θ_ign`. At M4 this is
also the moment §5.5's flame kernel appears at the electrode.

#### Misfire, and the two-stroke's rough idle

If the kernel cannot propagate — too much residual, too little fresh charge —
the cycle produces *no* heat release. It misfires.

This matters because it is the honest mechanism behind a behaviour §3.5
previously attributed entirely to burn duration. A two-stroke at small throttle
traps a great deal of its own exhaust, and past some residual fraction the
mixture will not reliably light. So it fires, then misfires, then fires — which
is the four-stroking that anybody who has idled one has heard. Both mechanisms
are real and both belong: a slow burn makes idle weak, and intermittent misfire
makes it *lumpy*, and only the second explains the sound.

#### Heat release — the Wiebe function

Heat release as a burned mass fraction:

```
x_b(θ) = 1 − exp( −a · ((θ − θ_ign)/Δθ_b)^(m+1) )
dQ_comb/dθ = m_fuel,trapped · LHV · dx_b/dθ
```

with `a = 5` (99.3 % burned at the end of the window) and `m = 2`, the
standard values for a spark-ignition engine.

The burn **duration** is not a constant. It scales with the residual fraction
in the trapped charge and with the trapped mass:

```
Δθ_b = Δθ_0 · (1 + k_r · f_res) · (m_ref/m_trapped)^n
```

This is the single modelling choice that makes the throttle behave like a
throttle. At small openings a two-stroke traps very little fresh charge and a
great deal of its own exhaust — residual fractions of 40 % and more are
normal — so the burn is slow, late and weak, the engine idles roughly and
four-strokes (misfires on alternate cycles) exactly as a real one does. Open
it up and the residual falls, the burn shortens, and the torque arrives. With
a fixed burn duration none of that happens and the throttle is a volume knob.

Ignition timing `θ_ign` is a control, 10–30° BTDC, and getting it wrong in
either direction is meant to be possible.

### 3.6 Heat transfer — Woschni

```
h_c = 3.26 · B^(−0.2) · p^(0.8) · T^(−0.55) · w^(0.8)     [W/m²K]
w   = C₁·S̄_p + C₂·(V_s·T_r)/(p_r·V_r)·(p − p_motored)
```

with `C₁ = 6.18` during gas exchange and `2.28` during compression and
expansion, `p` in kPa, `T` in K, `B` in m. Wall temperature fixed per surface
— piston crown hotter than the liner, liner hotter than the head, because
this is an air-cooled engine and that ordering is what makes the exhaust
temperature come out plausible.

It is here rather than in a "refinements later" list because without it the
expansion line is wrong by a wide margin, and the expansion line is half the
area of the p–V loop the instruments draw.

### 3.7 Flow through the ports — one function, no special cases

Compressible flow through a restriction of area `A` and discharge coefficient
`C_d`, from stagnation state `(p₀, T₀)` to back pressure `p`:

```
subcritical, p/p₀ > (2/(γ+1))^(γ/(γ−1)):
  ṁ = C_d·A·p₀/√(R·T₀) · √(2γ/(γ−1)) · √( (p/p₀)^(2/γ) − (p/p₀)^((γ+1)/γ) )

choked, p/p₀ ≤ 0.528 (γ = 1.4):
  ṁ = C_d·A·p₀/√(R·T₀) · √γ · (2/(γ+1))^((γ+1)/(2(γ−1)))
```

**Upstream is whichever side has the higher pressure.** That one line is what
makes this a single function instead of six. Blowdown out of the exhaust,
transfer up from the crankcase, crankcase blow-back out through the inlet
when the case is pressurised and the throttle is shut, exhaust gas sucked
*back* into the cylinder when the pipe pulse arrives at M9 — all of it is the
same equation with the arguments swapped, and none of it needs a state
machine deciding which regime the engine is in.

`C_d` per port, 0.6–0.85, fitted.

**The throttle acts on the carburettor's throat, not on the inlet port**, and
the two sit in series so that whichever is tighter governs:

```
1/A² = 1/A_port² + 1/A_carb²        A_carb = throttle · π/4 · d²
```

This is the one part of §5.9's deferred carburettor that could not be
deferred. Metering, atomisation and the oil fraction are a project of their own
and buy nothing the model needs; but a carburettor *bore* is not metering, it
is a hole, and leaving it out gave the throttle almost no authority. A
fifth-open throttle still passed 54 mm² through the inlet window, which fills a
50 cm³ crankcase without trying, and the engine reached 9500 rpm at 20%
throttle. A 13 mm bore — a real figure for this class — brings that to about
6300.

**And the engine needs something to drive.** §8.2's load control is a brake:
constant torque, which is what a dynamometer applies and the right model for
one. It is the wrong model for what an engine is usually attached to. Almost
everything an engine drives loads it as **ω²** — a propeller, a cooling fan, a
vehicle against aerodynamic drag — and that quadratic characteristic is what
makes a throttle behave like a throttle. Against a constant brake an engine
either pulls away or stalls; against a quadratic load every throttle opening
has a speed at which it settles:

```
light fan   10%: 3644   25%: 5724   50%: 7330   100%: 7900 rpm
no load     10%: 4741   25%: 6990   50%: 9396   100%: 11109 rpm
```

The live window therefore drives a fan by default. Neither of these replaces
M9: full-throttle over-rev is still the tuned pipe's business, and taking the
load off still lets the engine run away — which is what an unloaded two-stroke
does.

### 3.8 Scavenging — the two-stroke's whole problem in three numbers

Fresh charge enters the cylinder while the exhaust port is still open. Some
of it pushes the burned gas out, some of it mixes with it, and some of it
goes straight out of the exhaust having done nothing at all. That is the
central compromise of the engine type and the three numbers that describe it
are:

| | | |
|---|---|---|
| **Delivery ratio** | `DR` | charge delivered ÷ reference mass (`V_s`× ambient density) — how much you pushed in |
| **Trapping efficiency** | `TE` | charge trapped ÷ charge delivered — how much of it stayed |
| **Scavenging efficiency** | `SE` | trapped fresh ÷ total trapped mass — how clean what stayed is |

with charging efficiency `CE = DR · TE` closing the set.

The model is **Benson–Brandham**: a perfect-displacement phase in which
incoming charge pushes burned gas ahead of it without mixing, up to a
scavenge ratio `Λ_pd`, followed by perfect mixing thereafter; plus a
short-circuit fraction `σ` of the incoming flow that bypasses the cylinder
contents entirely and leaves through the exhaust. `Λ_pd` and `σ` are the two
fitted parameters and they are what "loop-scavenged, Schnürle ports" means
numerically.

It is the right model here for a reason beyond fidelity: the three phases it
distinguishes — displacement, mixing, short-circuit — are exactly the three
things the volume rendering of §5.4 has to *show*. A model that lumped them
would leave the picture with nothing to draw.

### 3.9 Dynamics — angle-dependent inertia, and why the flywheel earns its keep

The reciprocating mass moves at a speed that depends on crank angle, so the
kinetic energy of the mechanism is

```
E = ½·J₀·ω² + ½·m_rec·(dx/dθ)²·ω² = ½·J(θ)·ω²
J(θ) = J₀ + m_rec·(dx/dθ)²
```

and the honest equation of motion is therefore

```
J(θ)·ω̇ + ½·(dJ/dθ)·ω² = τ_gas(θ) − τ_load − τ_fric(ω)
```

The second term on the left is not decoration. It is the torque the engine
spends accelerating and decelerating its own piston twice per revolution, and
it is why a single-cylinder engine shakes.

Gas torque, from the net axial force on the piston through the rod:

```
F      = (p_cyl − p_case)·A_p          ← both faces, this is a two-stroke
τ_gas  = F · r · sin(θ + φ) / cos φ
```

`p_case` appears because the underside of this piston is not open to
atmosphere but to the crankcase pump, which is at 1.4 bar when it is being
compressed. Leaving it out is a small error most of the time and a large one
during transfer.

Friction `τ_fric(ω) = τ_0 + c₁ω + c₂ω²` — breakaway, viscous, windage. `τ_0`
is what a soft kick fails to overcome in §3.11.

### 3.10 The forces worth drawing

Everything in §3.9 exists as a vector before it is collapsed into a torque,
and the vectors are more instructive than the number:

- **Gas force**, down the cylinder axis, spiking near TDC.
- **Reciprocating inertia force** `−m_rec·a_piston`, which *opposes* the gas
  force near TDC and at high rpm largely cancels it — the reason peak bearing
  load is not simply peak cylinder pressure.
- **Rod force** `F/cos φ`, along the conrod.
- **Side thrust** `F·tan φ`, pressing the piston into the liner. It swaps
  sides as the rod crosses the axis at TDC, and that swap is piston slap.
  Drawing it is the clearest possible explanation of why a piston has a
  thrust face and why cylinders wear oval.
- **Tangential force at the crank pin**, `F·sin(θ+φ)/cos φ`, which is the one
  that becomes torque, and whose sign flips four times a revolution.

### 3.11 Starting, idling, stalling — the loop the whole thing hangs on

The interaction of §8 is only interesting because these three states are all
reachable and none of them is scripted.

**Starting** requires the crank to be turning fast enough, when the mixture
first fires, that the cycle produces more work than the following compression
stroke costs before the flywheel runs out of energy. Kick it hard with the
throttle shut: the case fills poorly, the burn is slow and weak, it fires
once and stops. Kick it hard with the throttle cracked: it catches. Kick it
gently and it fails twice over — `τ_0` wins during the first compression, and
the magneto (§3.5) never turned fast enough to make a spark in the first
place. That second failure is the one that matches experience: an engine
turned over slowly will not fire *however long you keep turning it*, which no
argument about flywheel energy alone can explain.

**Idling** is a genuine equilibrium — a small throttle opening at which the
work of one cycle exactly covers friction — and it is an unstable-ish one,
which is why real two-strokes idle badly and this one should too.

**Stalling** under load, when `τ_load` exceeds what the current charge can
make, follows without any extra code.

None of these are modes. They are what the same six equations do at
different points, and if the model is right they are free.

### 3.12 The acceptance list — what must be true without a picture

Numeric, checkable headless, and banded rather than pointwise, because a
model of this class should be asked for the right order of magnitude and the
right *shape*, not for three significant figures.

**Ignition** — added at M3 with the spark (§3.5):

- A cycle with no spark releases exactly zero heat.
- Below the magneto's threshold speed no spark occurs, so an engine cranked
  slowly never fires no matter how many revolutions it is given.
- Above it, ignition timing shifts peak pressure the way advancing and
  retarding a real engine does: earlier spark, earlier and higher peak.
- Residual fraction above the misfire limit produces a cycle with no heat
  release, and the population of misfires at small throttle is what makes
  idle lumpy rather than merely weak.

**Structural** — must hold exactly, and hold at every step:

- Mass closes: Σ mass in both volumes plus what left through the ports equals
  what entered, to round-off.
- A motored cycle (ignition off, no friction, no heat transfer) returns to its
  starting state and its p–V loop encloses zero net work.
- `s(θ)` from the closed form matches a numeric integration of `ds/dθ`.
- Port areas are continuous and their derivatives are bounded.
- Trapped and geometric compression ratios derived from geometry match the
  values obtained by evaluating `V_cyl` at EPC and at TDC.

**Behavioural** — bands, at wide-open throttle, ~7000 rpm:

| | Target band |
|---|---|
| Peak cylinder pressure | 30 – 40 bar |
| BMEP | 4.5 – 6.5 bar |
| Indicated power | 2.5 – 3.7 kW (3.5 – 5 hp) |
| Delivery ratio | 0.6 – 0.9 |
| Trapping efficiency | 0.5 – 0.75 |
| Scavenging efficiency | 0.7 – 0.9 |
| Exhaust gas temperature | 500 – 700 °C |
| Mean piston speed | 9.1 m/s (derived — a sanity check on the geometry) |

**These bands are stated from general engineering knowledge and are not yet
sourced.** They are the right order and they are what the class of engine
does, but before any of them becomes a failing test they get pinned to a row
in §12 — Blair Ch. 1–2 for the scavenging numbers, Heywood Ch. 2 and 6 for
BMEP and heat transfer. A test threshold nobody can trace is worse than no
test, because it will eventually be "fixed" by moving it.

---

## 4. Architecture

### 4.1 Systems

The split is antsim's §4.1, for antsim's reasons: the numeric core has no
dependencies at all, so the engine can be built and tested on a machine with
no GPU and no graphics stack, and only `cl-piston/render` knows that OpenGL
exists.

```
cl-piston.asd
  cl-piston            core. deps: none
  cl-piston/render     GL 4.5, meshes, shaders, headless EGL, PNG.
                       deps: cffi, cl-opengl
  cl-piston/live       window, orbit camera, UI.  deps: cl-glfw3
  cl-piston/audio      radiation, modal body, PulseAudio/ALSA.  deps: cffi
  cl-piston/test       FiveAM core suite — no GPU required
  cl-piston/render-test  GL tests, skipped when no context is available
  cl-piston/audio-test   spectra of rendered WAVs — no sound card required

cl-piston-gl-preload.asd
  cl-piston-gl-preload   pulled in via :defsystem-depends-on
```

The preload **must** be a separate primary system in its own `.asd`, pulled
in with `:defsystem-depends-on`, because that is the only ASDF hook that runs
before ordinary dependencies — and it has to run before `cl-opengl` binds a
libGL. This is not stylistic. See §5.8.

```
src/package.lisp          the CL-PISTON package (nickname PIST)
src/util.lisp             specialised array types + constructors   [from antsim]
src/math/vec.lisp         vec3/vec4: dot, cross, normalise
src/math/mat.lisp         mat4: mul, invert, perspective, look-at, quaternions
src/engine/params.lisp    §3.1 — the one geometry and calibration block
src/engine/geom.lisp      crank-slider, volumes, the port area tables of §3.3
src/engine/gas.lisp       ideal-gas mixtures, orifice flow, Wiebe, Woschni
src/engine/scavenge.lisp  Benson–Brandham, and the three efficiencies
src/engine/cycle.lisp     the RK4 step: thermodynamics and dynamics together
src/engine/history.lisp   ring buffers — p–V, torque, pressure traces
src/render/preload.lisp   the driver's libGL, before cl-opengl  [from antsim]
src/render/png.lisp       dependency-free PNG writer            [from antsim]
src/render/egl.lisp       headless GL 4.5 core context          [from antsim]
src/render/offscreen.lisp FBO target, shader compile/link       [from antsim]
src/render/mesh.lisp      procedural parts, built from engine/params
src/render/shaders.lisp   GLSL: solids, section caps, volume, arrows
src/render/camera.lisp    perspective orbit camera  [antsim's view.lisp shape]
src/render/charge.lisp    the scavenging scalar field of §5.4
src/render/plume.lisp     §6 — the fluid grid, its GPU passes, the raymarch
src/render/scene.lisp     the frame — surface-agnostic, FBO or window
src/render/hud.lisp       the 3×5 font and the instruments      [from antsim]
src/render/ui.lisp        immediate-mode sliders and toggles
src/audio/source.lisp     §7.1 — monopole radiation from port volume flow
src/audio/body.lisp       §7.3 — the modal resonator bank
src/audio/mix.lisp        §7.4 — decimation, the ring buffer, the mix
src/audio/wav.lisp        dependency-free WAV writer, the PNG writer's twin
src/audio/backend.lisp    §7.5 — PulseAudio, ALSA behind it
src/live/window.lisp      GLFW, input, the clock
tests/                    FiveAM suites, including §3.12
```

Six of those files arrive from antsim as working code rather than as designs.
That is most of the reason this project can reach a picture in two milestones
instead of five, and it is worth being explicit that M0 is largely a **copy
job with attribution**, not a rewrite.

### 4.2 What we own instead of depending on

Two pieces are written rather than pulled in.

**Linear algebra** (`src/math/`). A `mat4`/`vec3`/quaternion module is about
250 lines and every one of them is unit-testable against identities that do
not require a GPU: `M·M⁻¹ = I`, `look-at` composed with its inverse, a
perspective matrix mapping the frustum corners to the NDC cube. Pulling in
`3d-matrices` would put a dependency into the one system that is meant to
have none, to save code that the test suite would have to pin anyway.

**Immediate-mode UI** (`src/render/ui.lisp`). The throttle slider, the load
slider and the toggles are a rectangle, a hit test and a drag. Built on the
same textured-quad path the HUD already needs, it is roughly 250 lines and
introduces no foreign library, no event model and no second way of getting
input. A GUI toolkit here would be the largest dependency in the project, in
service of four widgets.

### 4.3 The clock

Steps are taken in time and **bounded** in crank angle (§3.4 — it is that way
round rather than a fixed crank-angle step, and §3.4 says why). The window
converts wall-clock time into crank angle:

```
Δθ = ω · Δt_wall · speed        steps = floor(carry += Δθ/Δθ_step)
```

carrying the fractional remainder, so that very slow speeds do not quantise
to zero and fast ones do not depend on the frame rate. This is
`antsim/src/live/window.lisp:528` with the units changed, and the carry is
the part that matters — without it 0.001× simply stops.

`speed` spans 10⁻⁴ to 4. Slow motion is the working range (§2.6).

**Resolution is a setting, and what it costs is measured.** The step bound
decides both accuracy and speed, and §7.6 needs the simulation to keep up with
a sound card. Three settings, measured with the whole pipeline running —
simulation, audio, geometry and HUD:

| | Δθ | Δθ burning | realtime @6000 | @9000 | IMEP | peak |
|---|---|---|---|---|---|---|
| `:fine` | 0.25° | 0.10° | 0.83× | 0.74× | 5.84 bar | 30.0 bar |
| `:normal` | 0.50° | 0.20° | **1.84×** | **1.47×** | 5.83 bar | 29.9 bar |
| `:fast` | 1.00° | 0.40° | 2.45× | 2.27× | 5.80 bar | 29.2 bar |

`:normal` is the default because those numbers say it should be: it is
indistinguishable from the reference — 0.03% on IMEP, 0.3% on peak pressure,
nothing at all on the three efficiencies — and two and a half times faster.
M1's convergence test had already reported this without anyone drawing the
conclusion: halving the step did not move the answer, which means the step was
smaller than it needed to be.

**The suite always runs at `:fine`**, so no published figure is ever produced
at a resolution nobody would publish. A test compares the settings against
each other, which is what licenses offering the knob at all.

### 4.4 State, and why it is small

Ten doubles: `(θ, ω)` for the crank, `(m_fresh, m_burned, T)` for each of the
cylinder and the crankcase, plus `m_fuel` unburned in the cylinder. Nothing
else in the model persists between steps.

That smallness is worth protecting, because it means an entire cycle can be
recorded step-by-step into a ring buffer for the instruments of §5.7 at no
cost, a state can be snapshotted and restored for free, and there is no
allocation anywhere in the integrator.

That last clause is a claim about the *compiler*, not only about the code, and
it needs measuring rather than asserting. It was false for a long time and by
a wide margin: 16 MB a frame, about a gigabyte a second. SBCL derives
`(sqrt x)` and `(expt x y)` on doubles as `(or double-float
(complex double-float))` — a negative argument really would give a complex —
and that union propagates into everything built on the result, so the
arithmetic goes generic and every intermediate is boxed. None of §3's
radicands or bases can be negative; declaring so took a quarter of the
allocation and seven per cent of the frame, and left the physics identical to
the last printed digit. `make profile` is what says whether it is still true.

The renderer's charge field (§5.4) is *not* part of this. It is a display
quantity, driven by the model, and nothing in the physics reads it. Keeping
that boundary sharp is what stops the picture from quietly becoming an input
to the simulation.

---

## 5. Rendering

### 5.1 The pipeline

Perspective, depth-buffered, forward-rendered, MSAA on. Passes in order:

1. **Solids** — cylinder, piston, rod, crank, flywheel. Blinn–Phong with a
   rim term, one key light, one fill, one rim; metal reads as metal mostly
   through the rim and a mild environment tint rather than through a full
   PBR pipeline the scene does not need.
2. **Section caps** — §5.3, the stencil pass that makes cut metal look solid.
3. **Gas volumes** — the raymarched charge of §5.4, translucent, back to
   front, depth-tested against the solids but not writing depth.
4. **Flame** — §5.5, additive.
5. **Exhaust plume** — §6, the same raymarcher over a much larger and much
   coarser grid, plus the heat-shimmer refraction.
6. **Arrows** — §5.6, instanced, depth-tested, optional.
7. **Overlay** — §5.7, screen space, no camera.

### 5.2 The parts are generated, not modelled

Every piece of geometry is built at startup from `engine/params` by a small
set of helpers — lathe a profile around an axis, extrude a polygon, subtract
a prism to cut a port window, fillet an edge. The cylinder gets its fins from
a fin count and pitch; the piston gets its ring grooves and skirt length; the
crank gets its web shape and counterweight; the ports get cut where §3.1 says
they are.

Change the stroke and both the picture and the physics change from one edit.
That is the §2.1 principle, and it is the antmesh lesson applied to a case
where it matters even more than it did there: here the geometry *is* the
valve timing, so a mesh that disagreed with the model would be showing a
different engine from the one being simulated.

A consequence worth taking: **the port windows in the mesh are the same
numbers as the port area table**, so when you watch the crown uncover the
exhaust, the flow starting is that uncovering and not something timed to
coincide with it.

### 5.3 The cutaway

The default view is a half section, because the whole point is seeing inside.

A user-movable clip plane through `gl_ClipDistance`. The plane is on a slider
(§8) and sweeping it through the engine is one of the better ways to
understand where the transfer passages actually go.

**What fills the cut, and what M2 actually built.** The plan was a stencil
pass that finds where the solid crosses the plane and fills it with a flat
cap. What is there instead is simpler: back-face culling is off, so once the
front of a part is clipped away what remains visible is the *inside of its far
wall* — and the fragment shader flips the normal and shades that as cut
material. For a machine of nested cylinders — a bore, a piston, a skirt, a
crankcase — the inside of the far wall is very nearly where a flat cap would
be, for a fraction of the machinery and none of the requirement that every
part be watertight in the stencil's sense.

It is not the same thing and the difference is worth stating: a true cap is
flat and in the plane, this follows the far surface, and on a part with a
complex interior the two diverge. The stencil pass remains available if a part
ever needs it.

**Cut material is drawn in a contrasting warm tone**, and this is the one
place the picture uses a convention rather than a physical quantity. It earns
the exception twice. Hatching a section in a contrasting tone is how
engineering drawings have separated "surface you could touch" from "surface
the cut made" for two centuries, so it reads instantly. And it solves a
problem that only appears once a section exists: in a cutaway most of what is
visible *is* cut, so shading cut metal as pale metal — which is what it looks
like in life — turns the whole frame into one bright mass with the outside
indistinguishable from the inside. Warm cut against cool castings separates
them at a glance.

### 5.4 The gas — the beautiful part, and the honest caveat

**The physics is zero-dimensional. The picture must not be.**

Say that plainly, because it is the one place where the picture claims more
than the model knows. The cylinder in §3.4 has *one* pressure and *one*
temperature; it does not have a left side and a right side. What the renderer
does is tell a spatially plausible story that is driven, everywhere, by
quantities the model does compute.

**The column follows the piston by a remap, not by a velocity.** The gas
between crown and head occupies a column whose length the crank sets, and when
the piston descends it stretches. Written as a velocity term the motion has to
survive the advection's one-cell-per-call limiter, and at one step per frame it
does not: at 60 Hz and 7000 rpm a frame covers two revolutions, so the piston
sweeps the bore twice while the gas may move one cell. Measured at
mid-expansion the charge stopped 22.6 mm above the crown with 64% of the
cylinder empty beneath. Each cell asking where its gas was when the column had
its previous length is exact at any step size and costs one pass — and the
requirement is *step-size independence* rather than a small gap, because a
picture that depends on the rate it was drawn at shows something the model did
not say, and pausing freezes the discrepancy.

A coarse scalar field over the cylinder and crankcase carries burned fraction
and temperature. It is advected each frame along a **fixed loop-scavenge flow
template** — the Schnürle pattern, up the back wall, across under the head,
down the exhaust side — whose *strength* at each moment is the actual mass
flow through the actual transfer ports, and whose totals are renormalised to
match the model's actual masses. So the field never invents gas and never
disagrees with the burned fraction or the trapped mass; it only distributes
them.

**The exhaust duct is drawn too.** The window through the barrel wall, and a
little of the stub beyond it, carry gas — so charge is seen *going* out rather
than ceasing to exist at the liner. It is deliberately outside the
renormalisation: what is in the duct has already left the cylinder, and adding
it back to the cylinder's total would count it twice. It is also normalised
against its own peak rather than the cylinder's, because it holds around two
per cent of what the cylinder does and on a shared scale it is invisible —
which was the whole complaint that put it there.

This is *not* the plume. §6 solves the air outside the engine and gives the
exhaust somewhere to go; until M6 the duct is where the gas stops being
visible.

**Two dimensions, in the section plane, and painted rather than raymarched.**
The field lives in z = 0 — the plane §5.3 already cuts on — so it is drawn onto
the cut, blended over the metal behind. With the engine whole there is nothing
to see through and it is not drawn at all. That is a section, not a volume
render, and the difference is recorded here rather than left to be discovered.

The choice earns three of the four promises below at a fraction of the cost:
blowdown, the displacement-to-mixing transition and the short-circuit ribbon
are all in-plane. It needs no compute shaders, no 3D textures and no
ping-ponged framebuffers, and it can be advected on the CPU and **tested
without a GPU**, which the alternatives cannot. What it gives up is the fourth:
the two transfers sit at ±108° of azimuth and project onto each other at z = 0,
so the loop rises and turns over but two streams are never seen to *meet*. A
coarse 3D grid is what that would take.

Fresh charge cool and faintly blue, burned products hot orange fading down to
soot grey, opacity from density — square-rooted, because a linear ramp against
a peak that moves two orders of magnitude across a cycle leaves the scavenging
period nearly invisible. The crankcase is drawn at a fifth of the cylinder's
opacity: a 0D crankcase has one composition and one temperature, so there is no
structure in it to show, and drawing it at full strength invented detail the
model does not have while hiding the mechanism.

What you get to watch, and what makes it worth doing:

- The exhaust cracking open and the blowdown pulse leaving at speed while the
  transfers are still shut.
- The two transfer streams rising up the back wall, meeting, turning over
  under the head, and pushing the burned gas ahead of them — displacement
  scavenging, visible.
- The moment the front breaks up and mixing takes over (`Λ_pd`, §3.8).
- A ribbon of fresh mixture going straight out of the exhaust port having
  done nothing. This is the short-circuit fraction `σ`; it is why a
  two-stroke smells, why it is thirsty, and why it was legislated off the
  road. It is also the single most valuable thing in the whole picture,
  because it is the thing a diagram cannot show.

  **And it is placed rather than emergent**, which is the honest way round.
  The loop template on its own carries every incoming parcel around the
  cylinder and showed perfect displacement — nothing fresh reaching the
  exhaust at all — while §3.8 was reporting that two fifths of the delivered
  charge goes out of the pipe. The model owns the physics and the field
  distributes it: so `σ` of what enters is injected on its way across to the
  exhaust, and the ribbon between is what you see. A picture that had
  disagreed with the model about this would have been the exact failure this
  section exists to prevent.

### 5.5 The flame is the heat release

A kernel at the plug whose **radius is derived from the Wiebe burned mass
fraction**: burned mass → burned volume at the current density → radius of
the equivalent sphere, clipped to the chamber. Turbulent wrinkling is noise
on the surface, and it is cosmetic; the radius is not.

So the flame does not merely look right at the right moment — it *is* the
heat release curve, and if ignition timing is advanced on the slider the
flame starts earlier because the combustion started earlier. Anything else
would be an animation timed to coincide with the physics, which is the exact
failure mode §2.1 exists to prevent.

### 5.6 Forces as arrows

The §3.10 set, drawn as instanced 3D arrows at their real points of
application, scaled by magnitude against a legend that gives the scale in
newtons. Off by default; a toggle each for gas, inertia, rod, side thrust and
crank tangential.

The one to watch is side thrust flipping sides at TDC. It explains piston
slap, thrust faces and oval bore wear in about two seconds of watching, which
is faster than any paragraph.

### 5.7 The instruments

Screen space, no camera, drawn with antsim's 3×5 bitmap font plus a 5×7 for
headings — both authored as ASCII art in the source so they can be read and
corrected rather than being a wall of hex.

- **p–V indicator diagram**, live, with the current point on it. The classic,
  and on a two-stroke it has the loop shape nothing else does.
- **Pressure vs crank angle**, cylinder and crankcase on one axis — this is
  where you see the crankcase pump leading the cylinder by half a turn.
- **Port timing wheel**, the §3.1 table drawn as arcs with a needle at the
  current angle, and the blowdown window shaded.
- **Torque vs crank angle**, showing it going negative on compression.
- **Readouts** — rpm, throttle, the three §3.8 efficiencies, peak pressure,
  BMEP, residual fraction.

### 5.8 Headless, and the libGL trap

Carried over from antsim §5.4 verbatim, because it cost real time to find
once and should never cost it again:

> `cl-opengl` asks the loader for `libGL.so.1`. On a machine with both Mesa
> and NVIDIA it may get Mesa's — while the EGL context came up on the NVIDIA
> vendor. **Nothing errors.** Entry points resolve, buffer and framebuffer
> names are handed out, and every pixel comes back black, because the
> dispatch layer has no current context. `(gl:get-string :version)` returning
> `NIL` is the tell.

Hence `preload.lisp` via `:defsystem-depends-on`, and hence the
`guix shell nvda@580 --` wrapper on every GPU target. **If frames come back
black, check `(gl:get-string :version)` first.**

The software path (`guix shell mesa -- env LIBGL_ALWAYS_SOFTWARE=1`) gives a
real GL 4.5 core context on llvmpipe, so the render suite runs in full in CI
rather than skipping. It is slow and that does not matter.

Inside a CI container there is no guix, so `make test-render-ci` is its own
target rather than an alias for the guix-wrapped one, and it relies on the
image's own Mesa. It also sets `CL_PISTON_REQUIRE_GL`, which turns a missing
context from a **skip** into a **failure** — because the alternative is a
container with no EGL driver passing the render job having drawn nothing, and
a green result nobody looks at twice is worse than a red one.

### 5.9 What it is made of, and what is not on it yet

**Both omissions below were closed at M4.1.** The section is kept as
written because the argument for deferring them is the argument for the
order the work was done in, and that argument does not stop being true
once the work is finished. What landed is recorded at the end.

Two deliberate omissions, recorded here so they read as decisions rather
than as oversights.

**Everything is grey.** One albedo per part, no textures, no metalness or
roughness. The engine is aluminium and steel and pretending otherwise
would be the first lie the picture told, so legibility comes from the rim
term in the fragment shader and from the section, not from colouring parts
to tell them apart. That is the right *starting* point and not the right
finishing one: sand-cast aluminium, machined aluminium, forged piston
alloy, hardened steel and a ceramic insulator do not look alike, and a
viewer who cannot tell the case from the barrel is missing information the
engine is actually carrying.

**Nothing is bolted to it.** There is a plug boss but no plug, an inlet
port but no carburettor and no fuel line, an exhaust port but no stub or
pipe, a flywheel but no visible magneto. That is a gap rather than an
abstraction, and the four are not equally urgent:

| Missing part | Status |
|---|---|
| **Spark plug**, gap in the right place | **Physics, not decoration.** §3.5 fires a spark and §5.5's flame kernel starts at the electrode rather than at the chamber centre. Its position is needed at M4; its model at M4.1. |
| **Magneto**, on the flywheel | **Physics.** §3.5's spark energy scales with crank speed because the flywheel generates it. The part is cosmetic; the term is not. |
| **Exhaust stub** | M9's expansion chamber bolts to it, and its length is part of the tuned system. |
| **Carburettor**, throttle slide, fuel line | **Deliberately deferred.** The model assumes a prepared petrol–oil–air mixture arriving at the inlet, and §3.7's throttle is a discharge-coefficient multiplier on that. Metering, atomisation and the oil fraction are a project of their own and buy nothing the rest of the design needs. The part earns its place at M4.1 for one reason only: §8.2's throttle slider should visibly move something. |

So the first three are geometry with a job and belong in the parameter block
like everything else. The fourth is scenery, and is honest about it.

**One thing that is *not* deferred: the flywheel is marked.** A solid of
revolution has no cue for rotation whatsoever — a spinning flywheel and a
stationary one are the same image, so "watch the flywheel carry it down" was
an instruction that could not be followed. Twelve alternating sectors round
the rim with one in a contrasting colour fix it, and give an absolute position
as well as motion. Like the cut tint of §5.3 this is a declared convention
rather than a measurement, and a mild one: real flywheel magnetos carry timing
marks for exactly the same reason.

**M4.1 is where both of these land**, and the placement is the argument.
Doing the materials before the gas of §5.4 would mean designing a lighting
model for a scene that is about to acquire a large, moving, self-luminous
volume in the middle of it — and then designing it again. Ambient
occlusion is the single biggest legibility win available on a machine of
nested cylinders, and it interacts directly with a glowing chamber. The
plug's *position* is needed at M4 for the flame to start in the right
place; the plug's *model* is not.

**What landed.** All five ancillaries, generated from the parameter block
like everything else — and one of them changed the block rather than
reading it. The head was 8 mm because 8 mm looked like a head; putting a
real plug in it put the electrode 4 mm *below* the crown at TDC, inside
the piston. The thickness is now derived from where the electrode has to
end up, which is how every other dimension in the file already worked.

Materials became roughness, metalness and a cast fraction per part, a GGX
specular term, and a procedural cast grain that fades out with `fwidth`
as the surface shrinks under the pixel — a grain finer than the pixel it
is drawn into is not a finish, it is noise, and at 900 cycles per metre
it read as salt and pepper.

The ambient occlusion is not the hemisphere kernel the literature
describes, because that needs a G-buffer of normals and this scene did
not otherwise need one. It samples depth in *opposite pairs* instead: on
a plane the two sides cancel, since one is nearer by as much as the other
is farther, and only a point with both sides coming towards the camera is
genuinely in a valley. One extra texture fetch replaces the whole
G-buffer. It multiplies the ambient terms only — a crevice is dark
because less of the sky reaches it, not because the key light stopped
working, and applying it to the key light would have dimmed the flame's
own glow, which is the interaction this milestone waited for M4 to see.

---

## 6. The exhaust plume — a real fluid, not a particle trick

The engine does not end at the exhaust port. What leaves it is hot, dirty and
buoyant, and what it then does is a fluid dynamics problem in its own right —
one that is *visible*, unlike everything inside the cylinder, and one that
anybody who has stood behind a two-stroke already knows the answer to.

So it gets simulated rather than faked. No billboard sprites, no particle
system with a hand-drawn curve, no scrolling noise texture. A velocity field
over the air around the engine, solved.

### 6.1 The solver

Incompressible Navier–Stokes on a fixed Eulerian grid over the volume
surrounding the engine, in the **Stable Fluids** formulation — semi-Lagrangian
advection, which is unconditionally stable at any step size, followed by a
pressure projection that makes the field divergence-free:

```
1. advect    u ← u(x − u·Δt)              semi-Lagrangian, MacCormack-corrected
2. forces    u ← u + Δt·(f_buoy + f_vort)
3. project   ∇²p = ∇·u/Δt ;  u ← u − ∇p    Jacobi / multigrid V-cycle
4. advect    ρ_s, T along the corrected u
```

Fields on a staggered MAC grid: velocity `u`, smoke density `ρ_s`, temperature
`T`. Buoyancy is the term that makes the plume rise and it is the obvious one:

```
f_buoy = ( β·(T − T_ambient) − α·ρ_s ) · ŷ
```

hot gas up, soot loading down.

Semi-Lagrangian advection is stable but heavily dissipative — it eats exactly
the small-scale curl that makes smoke look like smoke. **Vorticity
confinement** (Fedkiw et al.) puts it back by adding a force along the
gradient of vorticity magnitude, restoring the swirl the interpolation
damped out. MacCormack advection reduces the loss in the first place. Both
are needed; either alone gives grey mush.

The whole thing runs on the GPU as ping-ponged 3D textures — advection and
Jacobi are both trivially parallel and this is what compute shaders are for.
A 128×192×128 grid over a domain a few engine-lengths across, marched at half
resolution and upsampled, with curl-noise detail added at render time for
structure below the cell size.

### 6.2 Boundaries, and why the plume curls around the fins

The engine's own solids are voxelised into the grid as no-slip obstacles.
That is not decoration: it is what makes the plume wrap around the cylinder,
catch on the cooling fins and rise up the back of the barrel instead of
floating through it. Domain edges are open — outflow, with the field free to
leave.

There is a genuine option here for ambient air movement: a settable draught
across the domain, which blows the plume sideways and is worth having simply
because a plume in perfectly still air looks artificial.

### 6.3 The coupling — where the honesty is

The source at the pipe outlet is **not** a constant emitter, and this is the
entire point of the section.

Every quantity injected into the fluid comes from the engine model of §3:

| Injected | Comes from |
|---|---|
| Mass flux | the exhaust port mass flow of §3.7, this step |
| Jet velocity | that flow through the outlet area — choked during blowdown |
| Temperature | the cylinder gas temperature as it leaves |
| Smoke density | the soot **loading** of the leaving gas: the unburned fraction (§3.8) plus the oil in the fuel, **gated on there being a fire at all** |

Four things fall out of that table for free, and they are the four things
that make the plume worth simulating:

**It pulses.** One puff per revolution, because the engine fires every
revolution and the exhaust port opens once per revolution. At idle you see
discrete rings leaving the pipe; as the revs rise they merge into a
continuous jet. Nothing in the code says "make puffs" — the port opens and
closes and the fluid does the rest.

**It smokes when the engine is running badly.** Opacity is driven by the
short-circuit fraction `σ` and the trapping efficiency of §3.8. Rich, cold,
badly scavenged, wrong ignition — all of them show up in the air. **The blue
haze of a two-stroke is the short-circuit loss, made visible from outside the
engine.** §5.4 shows that same charge going straight out of the port inside
the cylinder; §6 shows where it ends up. They are the same mass, tracked.

*But a worse burn is not the same question as no burn.* Taken alone, "the
unburned fraction" is monotonic in the wrong direction at its limit: an
engine that has never fired is as far from burned as gas can get, and scores
the maximum. It did, and by a wide margin — motored with the spark cut it
peaked at 1087 against a running engine's 246, and pumping plain air with the
throttle shut still managed 371.

The resolution is that these are two questions and were being answered by one
number. *How dirty* the exhaust is, is the composition — and a dirtier burn
being smokier is correct and stays. *Whether there is any smoke at all* is a
separate matter, and the answer is that visible two-stroke haze is oil turned
into an aerosol by being cooked. Raw mixture pumped through a cold engine
leaves as vapour: an engine turning over without firing emits something you
can smell and nothing you can see. So the smoke carries a second factor,
`STATE-COMBUSTION-ACTIVITY`, taken from the charge the last cycle's fire
actually converted — one, saturated, for any real burn; zero for a motored or
stalled engine, one cycle after the fire goes out.

**It rises harder when it is hotter.** Exhaust gas temperature is a model
output (§3.12 bands it at 500–700 °C), and buoyancy reads it directly, so a
labouring engine has a lazier, denser, lower plume than one on song.

**It fills the screen.** A 50 cm³ engine at wide-open throttle moves on the
order of 5–7 g/s of gas. Over a few seconds that is a room's worth of plume,
and the domain is sized so that this is what happens rather than something
that has to be arranged.

*And it has to do all four of those at any time compression.* The air is
advanced in **fixed increments of simulated time with the remainder carried**,
not by the frame interval scaled by the speed. Semi-Lagrangian advection is
stable at any step and accurate only while a parcel stays near its own
neighbourhood, which a jet never does: at a sixtieth of a second and a 4.8 mm
cell, a 24 m/s bulk flow traces back eighty cells, so cells across the domain
sample the few near the mouth and copy them. That does not blur the plume, it
manufactures it — from an identical injected mass the field held **twenty-five
times more smoke at 1× than the same two seconds of simulated time held at
0.15×**, which is an engine that appears to stop smoking as soon as you slow it
down to look at it. Resolving the jet honestly is about a hundred and seventy
sub-steps a frame and is not on offer; a picture that does not depend on the
rate of the clock is, and is what §2's determinism means here.

Two things buy it. The smoke is injected as a **concentration** rather than as
an amount per second — a soot loading is a property of the gas and not of how
long anyone watches it — so how much reaches the air comes out of the jet's own
volume flow instead of out of the step size. And the step is short against a
**revolution** rather than against a second, so that the source is bounded by
the exhaust port rather than smeared across it: below 1× that is affordable and
is exactly when the individual puffs become visible, and at 1× a frame already
spans a whole exhaust event, so there is nothing there to resolve.

The same distinction catches the dissipation, which was written per *step* and
belongs per *second*: everything else in the solver scales with the step, so a
per-frame decay shrinks what comes out without shrinking what goes in, and the
plume starves in slow motion.

The same applies to §5.4's charge field, and for the same reason — see the
note there on the piston column being remapped rather than advected.

### 6.4 Rendering it

The same raymarcher as §5.4, over the plume's density field: single
forward-scattering approximation, a warm in-scatter from the key light, and
optical depth from `ρ_s`. Heat shimmer over the fins and immediately above
the pipe as a screen-space refraction driven by the temperature field —
cheap, and one of those details whose absence is felt rather than noticed.

---

## 7. Sound — the engine as an acoustic source

The sound is a **simulation result**, not an asset. Nothing is sampled,
nothing is looped, and there is no table of engine noises indexed by rpm.
Every sample that reaches the speaker is computed from a pressure or a force
the model already produced for other reasons.

That constraint is worth stating sharply because it is easy to violate
half-way and end up with a physically-driven filter over a recorded loop,
which is what most engine audio actually is. Here the chain from cylinder to
loudspeaker has no recording anywhere in it.

### 7.1 What actually makes the noise

Four sources, three of them already computed:

**The exhaust, which is most of it.** An engine is loud because a pipe open
at one end is being pressure-pulsed at the other. The acoustic source is the
**volume velocity** at the outlet, and a compact source radiating into half
space gives

```
p(r, t) = ρ₀/(2πr) · dQ/dt (t − r/c)
```

— the far-field pressure is the *time derivative* of the volume flow. That
derivative is why an engine barks rather than hums: the sharpness of the
blowdown edge, not its size, is what you hear.

**The intake.** The carburettor mouth is a second open end being pulsed by
the same piston, half a turn out of phase, and it is the source of the honk
a two-stroke makes under load. Same equation, on the inlet port flow of §3.7.

**Piston slap.** §3.10's side thrust reverses at TDC as the rod crosses the
axis, and the piston crosses its clearance and hits the other side of the
bore. The magnitude of that impulse is the *rate* of the thrust reversal,
which the dynamics already computes. It excites the structure — see §7.3 —
and it is the mechanical rattle that says "two-stroke" as much as the exhaust
note does.

**Combustion knock and bearing load.** The pressure rise at ignition is a
step input to the same structure, and its steepness is `dp/dθ`, which §3.5
already produces. Advance the ignition too far on the slider and it should
become audible before it becomes visible.

### 7.2 The pipe is the instrument — and M9 pays for it twice

At M3 there is no pipe, and the exhaust source is the port flow through the
compact-monopole radiation above. That is already a real, rpm-dependent bark
with the right harmonic series, and it is enough to make the engine feel
alive from the moment it first runs.

At **M9** the quasi-1D unsteady solver arrives in the expansion chamber, for
the sake of the power band — and it computes, at every step, the pressure at
the open end of the pipe. *That is the sound.* No extra model, no acoustic
approximation bolted alongside: the same solver that gives the engine its
torque curve gives it its voice, because in a real two-stroke those are
literally the same physics. The megaphone and the baffle cone that plug the
port also shape every harmonic that leaves it.

There is a happy accident in the numbers. The pipe solver's step is bounded
by CFL — mesh spacing over the speed of sound in hot gas, roughly 5 mm over
~700 m/s ≈ 7 µs. That is a **140 kHz sample rate**. The gas dynamics solver
is already running at nearly three times audio rate for reasons that have
nothing to do with audio.

### 7.3 The body, as a set of resonators

The impulses of §7.1 do not reach the ear directly; they shake a lump of
aluminium first. A small bank of damped modal resonators stands in for the
structure:

```
ÿ + (ω_k/Q_k)·ẏ + ω_k²·y = impulse_k(t)
```

A dozen modes with fitted frequencies and Q factors — the barrel, the
crankcase, the fins, the mounting. This is modal synthesis, and it is
physically motivated rather than sampled: the impulses are computed forces,
and the modes are the object they hit. Changing the flywheel mass or the fin
count should be able to change these, eventually.

### 7.4 Sample rate — the coupling nobody expects

The integrator steps in **crank angle** (§3.4), so its sample rate in *time*
is proportional to engine speed. At 0.25 °CA and 7000 rpm that is 168 000
steps per second — comfortably above audio. At 1500 rpm it is 36 000, which
is **below 48 kHz**, and the audio would alias badly.

So the audio requirement puts a floor under the integration step. Because
§3.4 steps in time with a crank-angle *bound*, that floor is simply the other
half of the same expression, and needs no rpm-dependent formula at all:

```
dt = min( dt_max , Δθ_max / ω )        with  dt_max = 1/96 000 s
```

At 7000 rpm the crank-angle bound governs and the engine is oversampled for
audio anyway; at idle `dt_max` governs and guarantees the rate. It costs
nothing, because idle is exactly where the compute headroom is. It is a
pleasing piece of design pressure: **the requirement to hear the engine sets a
lower bound on how well it must be integrated**, and the bound binds where the
engine is turning slowest.

From the oversampled stream, a decimating low-pass gets to 48 kHz. The
low-pass is not optional — port opening and blowdown are near-discontinuities
with energy far above 24 kHz, and without it every one of them folds down
into an audible whistle.

### 7.5 Getting it out — PulseAudio, ALSA behind it

`cl-piston/audio`, its own system, dependencies `cffi` alone.

**PulseAudio** through the `libpulse-simple` API: `pa_simple_new`,
`pa_simple_write`, `pa_simple_free`. Five foreign functions, a blocking write,
and it suits a dedicated writer thread exactly. On this machine PipeWire's
PulseAudio compatibility layer is what will answer, which is fine — it is the
same ABI. On Guix the library comes from the `pulseaudio` package and needs
the same `LD_LIBRARY_PATH`-inside-the-shell treatment as GLFW does (the
Makefile already knows this trick; `$GUIX_ENVIRONMENT` does not exist until
the shell has been entered).

**ALSA** through `libasound` — `snd_pcm_open`, `snd_pcm_writei` — as the
fallback when no PulseAudio server answers. More setup, no other difficulty.

The backend is chosen at runtime by trying PulseAudio first, and **failing to
find either is not an error**: the engine runs silently and says so once. A
simulation that refuses to start because a machine has no sound card would be
a bad trade.

### 7.6 Threading, and what happens in slow motion

The simulation writes samples into a lock-free ring buffer; the writer thread
blocks on `pa_simple_write` and does nothing else. Physics runs in bursts at
frame rate, audio drains continuously, and 50–100 ms of buffer absorbs the
difference. Nothing in the audio path allocates.

Slow motion (§2.6) is the interesting case, and it deserves a decision rather
than a fudge. Simulated time is not wall-clock time, so at 0.01× a second of
audio takes a hundred seconds to generate and the pitch falls through the
floor.

The choice taken: **play it stretched, honestly, down to 0.05×, and mute
below that.** In slow motion you hear the events come apart — the blowdown
becomes a discrete *whoomp*, the transfer a hiss, the slap a distinct knock —
and that is not a defect, it is the most instructive thing the audio can do.
It is the same argument as §2.6 makes for the picture.

The rejected alternative was a second copy of the cycle solver running locked
to real time purely to feed the speaker. It would sound right at any playback
speed, and it would mean two engines that could disagree. One model.

### 7.7 Sound is testable headless, and it is tested that way

The same argument as §2.3, applied to audio: a dependency-free **WAV writer**
alongside the PNG writer, and `make sound-gallery` producing files the way
`make gallery` produces images. No sound card involved, in CI or anywhere
else.

What the suite asserts on a rendered clip:

- The fundamental sits at **rpm/60 Hz** — a two-stroke fires every
  revolution, so 7000 rpm gives 116.7 Hz where a four-stroke single would
  give 58. Getting this wrong is the single most likely modelling error and a
  spectrum check catches it immediately.
- The harmonic series is strong and extends far, as a sharply pulsed source
  requires.
- Sweeping the throttle sweeps the fundamental, monotonically.
- No clipping, no NaN, no DC offset, and no energy above the Nyquist
  frequency that the decimation should have removed.
- After M9: the pipe's resonances appear in the spectrum at the frequencies
  its geometry predicts, and they move when the pipe is lengthened.

---

## 8. Interaction

### 8.1 Starting it by hand

Grab the piston, the flywheel or the crank web with the left mouse button and
drag. While held, the drag drives crank angle directly — the physics is
still running underneath, so you can feel compression resisting near TDC —
and on release the recent angular velocity of the drag is handed to the
crank as its initial `ω`.

Then it is §3.11's problem, and it either catches or it does not.

This is the interaction the whole project is built around, and it is worth
being clear about why it is better than a start button: a button asserts that
the engine runs. Dragging it *asks*, and the answer depends on the throttle,
the ignition timing, how hard you pulled and where the piston happened to be.

### 8.2 The controls

| | |
|---|---|
| **Throttle** slider | inlet `C_d` multiplier — §3.7, the only place it enters. ✅ **built early**: drag the bar along the bottom of the window, arrow keys for a percent a press, digits for the ninths |
| **Load** slider | `τ_load` — a brake, so you can lug it and stall it |
| **Ignition timing** slider | `θ_ign`, 0–35° BTDC |
| **Section plane** slider | §5.3 |
| **Volume** slider | §7 — and a mute that stops the writer, not the model |
| **Draught** slider | §6.2 — ambient air movement across the plume domain |
| **Speed** | 10⁻⁴ … 4×, plus pause and single-step. Audio stretches to 0.05× and mutes below (§7.6) |
| left drag | kick-start (§8.1), or orbit when not on a part |
| right drag / wheel | pan, dolly |
| number keys | preset views: section, top end, crankcase, whole engine |
| `f` `g` `p` `t` | toggle forces, gas, p–V, timing wheel |
| `e` | the plume: full, cheap, off (§10 — it is allowed to cost nothing) |
| `h` / `?` | the key legend, on by default |

**A control's picture and its hit box come from one function.** The throttle
slider is drawn from `THROTTLE-SLIDER-RECT` and hit-tested from the same
call, which is the §2 rule about the drawing and the skeleton not being
allowed to drift applied to the interface. Written as coordinates in two
files, a slider goes on looking exactly right while responding to clicks an
inch away, and nothing reports it.

The other trap is that GLFW gives the cursor in **window** coordinates while
the HUD is laid out in **framebuffer** pixels. They are the same number on an
ordinary display and differ by the scale factor on a HiDPI one, so a hit test
written against the raw cursor position works on the machine it was written
on and misses everywhere else.

Input reads **characters** rather than key positions wherever the meaning is
the character, because GLFW reports positions on a US layout and on a QWERTZ
keyboard `+` arrives as `:RIGHT-BRACKET`. antsim learned that one the hard
way; the note in its `window.lisp` is worth re-reading before writing this
file.

---

## 9. Milestones

Shaped like antsim's: each ends in something verifiable, and the risky spikes
come early. `main` holds the stable line, each milestone is developed on
`milestone/mN` and merges when its acceptance criteria pass.

**M0 — the stack stands up. ✅ done.** Six systems, package, the preload, EGL
context, PNG writer, WAV writer, FiveAM wired, Makefile with the guix targets,
and `math/vec` + `math/mat` with their identity tests. A headless context comes
up and writes a non-black PNG; a synthesised tone comes out of PulseAudio and
also lands in a WAV. *Proves the whole toolchain — graphics and audio — before
any design is committed to it.* Since several files arrive from antsim, this is
mostly a careful copy.

Verified: core suite 2073 checks green with no GPU and no sound card; audio
suite 37 checks green with no sound card opened; render suite 1109 checks green
on **both** backends — GL 4.5.0 NVIDIA 580.159.04 / RTX 3070, and GL 4.5 core
Mesa 26.0.2 llvmpipe in software — drawing a real GLSL 450 frame into a
multisampled FBO and encoding it, with nothing skipped on either. `make smoke`
writes `out/m0-smoke.png`; `make tone` measures 439.9 Hz against the 440.0 it
asked for and plays it through PulseAudio.

Three things came out of building it rather than planning it.

The **audio backend has to record what succeeded, not what loaded.** libpulse
can be present, load cleanly and still have no server behind it, in which case
ALSA is what actually holds the handle — and the first draft inferred the
backend from which library had been loaded, which would have meant writing to
an ALSA handle through `pa_simple_write`. That is a segfault in a foreign call,
found by reading rather than by running, and it is the kind of bug that only
appears on a machine configured differently from the one it was written on.

**Measuring a frequency needs more than a DFT.** At 48 kHz over 4096 samples
the bin spacing is 11.7 Hz, which is too coarse to tell a correct answer from a
nearly-correct one — and an unwindowed frame leaks a tone that is not exactly
on a bin across the whole spectrum, so the peak is not where the tone is. The
analysis therefore has a Hann window and a parabolic fit across the peak. That
machinery is not M0's convenience; it is what §7.7's later assertions need in
order to mean anything, and it was cheaper to discover it now than at M5.

And the smoke frame is drawn from a piston position **the model computed**,
through §3.2's closed form, rather than from an angle typed into the shader.
That was going to be a comment about §2.1 and became a test instead: two crank
angles must produce two different pictures, or the uniform is not arriving and
the frame is decorative. The crank-slider it uses also picked up the invariant
test that will follow it into `engine/geom.lisp` at M1 — the distance from
crankpin to piston pin is the conrod length at every angle, which is what says
the closed form is a crank-slider at all.

**M1 — kinematics and dynamics, no combustion. ✅ done.** `engine/params`,
`engine/geom`, the port area tables, and the §3.9 equation of motion with gas
forces stubbed to atmosphere. *Ends when:* closed-form kinematics match
numeric differentiation; a motored cycle conserves energy; flywheel coast-down
matches the analytic solution of the friction model; port timings derived from
geometry match §3.1's table. **No GL, no sound, no GPU.**

Verified: core suite 4330 checks green, all four criteria among them. The
engine the parameter block describes comes out at 49.26 cm³, trapped CR 7.50
against geometric 11.75 — a ratio of 1.567, which is the "about 1.6" §3.1
claims — and mean piston speed 9.15 m/s at 7000 rpm. Port *heights* are
primary and the timings §3.1 publishes are what they come out as: exhaust
94.9°, transfer 119.9°, inlet 290.1° to 69.9°, blowdown 25.0°.

Three things came out of building it.

**Crank angle cannot be the integration variable.** Written up in §3.4 above,
and the substantive change this milestone made to the design. The consolation
is that it made §7.4 simpler rather than harder.

**A stiction guard swallowed the friction it was meant to sit beside.** The
Coulomb branch of the friction model triggers below 10⁻⁴ rad/s, and as first
written it triggered whether or not there *was* a breakaway torque — so a
purely viscous engine, which is what the analytic coast-down test uses, lost
its viscous term at low speed and coasted forever at a whisker above zero.
Guarding the branch on a non-zero static torque fixes it. Found because the
acceptance test had a closed form to disagree with, which is the argument for
choosing tests that have one.

**The energy test was checked for teeth by breaking the physics on purpose.**
§3.9's `½·(dJ/dθ)·ω²` term is the easiest thing in the project to leave out:
the equation looks complete without it, and dropping it produces a perfectly
plausible constant ω. Deleting it from a scratch copy drifts the energy by
0.98% over thirteen revolutions and turns the suite red — so the test does
what its docstring claims, and that is now known rather than hoped.

**M2 — the renderer and the window. ✅ done.** Procedural meshes, orbit camera,
section plane, shading, GLFW window, the clock. *First time you can see
anything*, and it comes before the thermodynamics deliberately — a wrong port
height is instantly obvious in a picture and nearly invisible in a number.

Verified: render suite 65 checks green on **both** backends — GL 4.5.0 NVIDIA
580.159.04 / RTX 3070, and GL 4.5 core Mesa 26.0.2 llvmpipe in software —
nothing skipped on either. `make gallery` writes six frames, four of them at
port events derived from §3.1, and `docs/images/11-exhaust-opens.png` is the
one that makes the argument above: the crown is level with the top edge of the
exhaust window, at 94.9° ATDC, because the same number put both of them there.

Every part is generated from the parameter block and nothing here carries a
dimension of its own, which is tested rather than asserted: build the engine
with a 50 mm stroke instead of 39.2 and the barrel gets taller, the deck drops
and the crank throw grows.

Dragging the flywheel is **not** in M2 after all. It needs mouse picking
against the mechanism's geometry, which belongs with the rest of the
interaction at M8; until then the up and down arrows apply drive and brake
torque, which is §3.9's equation of motion with the gas force at atmosphere
and is enough to watch the flywheel do its job on the coast-down. The
milestone list above has been corrected.

**M3 — it fires. ✅ done.** `engine/gas`, `engine/scavenge`,
`engine/ignition`, `engine/cycle`: the 0D thermodynamics, port flow, the spark
and the magneto, Wiebe, Woschni, Benson–Brandham. **This is the milestone that
decided whether the physics is right, and it was checked headless.**

Verified: core suite 4459 checks green, no GPU and no picture involved. At
wide open throttle the engine settles and reads:

```
peak cylinder pressure  31 – 36 bar     band 30 – 40
IMEP                    5.6 – 5.9 bar   band 4.5 – 6.5
indicated power         3.4 – 3.8 kW    band 2.5 – 3.7 at ~7000 rpm
delivery ratio          0.68 – 0.71     band 0.6 – 0.9
trapping efficiency     0.57 – 0.61     band 0.5 – 0.75
scavenging efficiency   0.88 – 0.89     band 0.7 – 0.9
trapped residual        0.11
peak gas temperature    2680 – 2780 K
```

And §3.11's loop is a *result* rather than a script. A kick at 1200 rpm with
the throttle cracked catches and runs. The same kick with the throttle shut
runs badly — 32 firing cycles against 42 misfires, which is four-stroking. A
kick at 200 rpm produces zero firing cycles however long it is turned over,
because the magneto never makes a spark. Eight newton-metres stalls it. The
misfire rate falls from 37% at a nearly-shut throttle to zero above about a
tenth open.

**It over-revs, and that is the correct answer for M3.** Unloaded it runs up
to around 10 000 rpm, because nothing in the model yet makes the torque curve
fall away at the top — the delivery ratio sags only slightly. A two-stroke's
power band is made by its exhaust pipe, and the pipe is M9. An engine with a
flat torque curve is exactly what a two-stroke without a tuned pipe *is*, so
this is not tuned away.

Four things came out of building it; they are in the diary, and the one worth
naming here is that **the burn runs through TDC**, where the crank angle wraps
from 2π to 0 — which broke every comparison of the form `θ > burn_start` and
silently truncated combustion to a tenth of its window.

*M4 and M5 are being taken in the other order.* Sound turned out to be much
less blocked than the list assumed: M0 had already built the whole audio path —
the WAV writer, the PulseAudio backend, the spectral analysis — and M3 produced
the signal it was waiting for, since §7.1's source term is the port flow the
cycle solver now computes every step. Nothing in the gas picture is a
prerequisite for it. The numbering below is left alone, because a milestone
number is a name and renaming things to record the order they happened in is
how a plan stops matching its own history.

**M4 — the gas picture. ✅ done.** The in-cylinder charge field, the advection
template, the flame kernel, and the gas drawn on the section plane. *Ends when*
short-circuit loss is visible as a ribbon out of the exhaust port and the
displacement-to-mixing transition can be watched happening — both of which it
does, and both of which are now measured by tests rather than judged by eye.

Verified: render suite 96 checks green on both backends, core 4474, audio 47.
`make gallery` writes four gas frames — blowdown, the loop, the short circuit,
and the flame.

**§11's open decision is settled: two dimensions, in the section plane** —
neither a revolved axial field nor a coarse 3D grid. It earns three of §5.4's
four promises at a fraction of the cost, needs no compute shaders or 3D
textures, and can be tested without a GPU. What it gives up is stated in §5.4
rather than implied.

**M4.1 — the ancillaries, and what things are made of. ✅ done.** Interleaved rather
than planned, and scheduled *after* M4 for the reason §5.9 gives: the lighting
has to be designed once, with the glowing gas already in the scene, rather
than twice.

**The ancillaries** of §5.9's table, all generated from the parameter block
and positioned by numbers the physics already uses: the spark plug with its
gap where §3.5's kernel starts, the magneto on the flywheel, the exhaust stub
M9's pipe bolts to, and — last and purely so the throttle slider has something
visible on the other end of it — a carburettor with a slide that moves.

**The materials**, in the order they pay:

1. **Screen-space ambient occlusion.** The largest single legibility win
   available on a machine of nested cylinders, and the reason this milestone
   waits for M4: it interacts directly with a glowing chamber.
2. **Per-part roughness and metalness** instead of one albedo, so sand-cast
   aluminium, machined aluminium, forged piston alloy, hardened steel, ceramic
   and copper read as different substances — which is information the engine
   is already carrying and the picture currently throws away.
3. **Surface finish**, which on an engine is where the material is: a barrel is
   sand-cast outside and honed inside, a crown is machined, a skirt is
   graphite-coated. The same alloy in three finishes looks like three things.
4. **An environment term**, so metal reflects something rather than nothing.
   Small next to the others, and the thing that stops polished steel looking
   like grey plastic.

*Ends when* a viewer can tell the castings from the machined surfaces without
being told.

*What it cost:* the occlusion pass draws the geometry a second time, into
its own single-sample framebuffer, because the main target is
multisampled and attaches depth as a renderbuffer rather than a texture.
The second pass runs a program with an empty fragment shader and costs
0.1 ms at 1280x800 — the entire price of the effect.

**M5 — first light on sound. ✅ done** (before M4 — see the note above).
`cl-piston/audio` end to end: the §7.1 monopole radiation from exhaust and
intake port flow, the §7.4 step-rate floor and decimation, the writer thread,
PulseAudio with the ALSA fallback. Piston slap and the modal body of §7.3.

Verified: audio suite 47 checks green with **no sound card opened**. The
fundamental lands on rpm/60 at 2500, 4500 and 7000 rpm; a throttle sweep moves
it monotonically; the top octave holds 0.066% of the audible band's energy;
nothing clips and there is no DC offset. `make sound-gallery` writes five WAVs
— idle, cruise, wide open, motored, and a run-up from a standstill — and
`make listen` plays the engine through PulseAudio at 103 Pa peak at one metre,
which is about the right order for an unsilenced two-stroke.

Crude compared to what M9 will make it, and already a real engine note
computed from real pressures — nothing is sampled and nothing is looped.

**One limitation is stated rather than fudged.** Sound only plays within about
half to double real time. Below that the simulation produces less than a
second of audio per second of wall clock and the sink underruns, which is a
click and not a slow engine; playing slow motion properly would need the
sink's own clock to slow down, and no sink will do that. So the live window
mutes outside that range and the HUD says why. §2.6's slow motion remains the
working range for *looking*; it is simply not a range you can listen to.

**M6 — the plume. ✅ done.** The §6 fluid solver on the GPU, obstacle
voxelisation, the §6.3 coupling to the exhaust port, and the raymarch.
*Ends when* the plume visibly pulses once per revolution at idle and merges
into a jet with revs; smoke density tracks the short-circuit fraction, so
that a badly-set engine smokes and a well-set one does not; and the plume
wraps the cooling fins rather than passing through them.

*What it cost, and what changed.* §6.1 specified a staggered MAC grid and
the first implementation used a collocated one, on the grounds that it was
simpler and the difference was second-order. It is not second-order — it is
structural. With velocity at cell centres the natural divergence and
gradient are both central differences over 2h, so the projection applies a
Laplacian on every *other* cell while the Jacobi sweeps solve the compact
one: two different equations, and a residual that does not fall no matter
how long you iterate. The design was right and the shortcut was wrong.
Staggered, forty sweeps cut rms divergence by 82x.

The fin resolution is the other thing worth recording. Eight fins 2.2 mm
thick at 7.9 mm pitch are 28% metal, against a 3.6 mm cell — so the grid
cannot resolve an individual fin and point-sampling each cell centre would
decide the whole stack on which side of a fin each centre happened to fall.
Supersampling every cell turns the annulus into alternating blocked and
open bands, about half solid, which is what a fin stack is at this scale.

*What it took to be visible at all.* The milestone was declared done while
the plume was, at the resolution the live window actually runs, **not
there**. Four faults, none of which announced itself:

1. **The source was inside the metal.** The exhaust stub is voxelised solid
   through, and the source disc was centred *on* the mouth plane — so half
   of it lay inside that solid by construction and was discarded, and
   whether the other half landed in an open cell was decided by where the
   grid lines fell. A cell straddling the mouth comes out exactly half
   metal under the 2× supersample, and the `>=` in the threshold sends the
   tie to solid. The entire injection was thrown away at cells-x 48 and 72
   and survived at 24, 40, 60, 84 and 96. Every test ran at 24 or 40. The
   default is 72. The fix is a source lying wholly on the open-air side of
   the mouth and two cells deep, so an open cell is reached whatever the
   alignment.

2. **The box was sealed.** §6.2 above says the domain edges are open, and
   the pressure solve implemented that — but the divergence kernel returned
   zero flux for a boundary face, which is a wall. The two disagreed, gas
   could not leave, and it stacked against the far wall into a flat
   vertical slab. It was also *unsolvable*: incompressible flow in a closed
   box requires zero net flux through its surface, and a source inside one
   makes it positive, so the pressure equation had no solution at all. The
   sweeps converge better now than before, which is the tell that this was
   a well-posedness bug and not a tuning one.

3. **The boundary was painted across the grid.** Advection clamped a
   backward trace that left the domain and read the boundary texel — which
   says the edge cell is an infinite reservoir of itself. At small Courant
   numbers only a rim of cells can reach the edge and the lie is invisible;
   at the Courant numbers an exhaust jet produces, most of the grid traces
   past the boundary, and the plume dissolved into a flat haze filling the
   box. Peak density fell from 33 to 0.12 while the total went *up*.
   Structure was not diffused away, it was overwritten. What lies outside
   the box is still, clean, ambient air, and saying so is the fix.

4. **The frame sampled the pulse away.** A revolution at 7000 rpm is 8.6 ms
   and a frame is 16.7 ms, so reading the port once per frame lands
   wherever it lands: about half the frames saw no exhaust at all, and the
   ones that caught a blowdown held 200 m/s for the whole frame. Unbiased
   in the mean, wrong in every frame — and the acceptance criterion above
   asks for a pulse once per revolution, which no such sampler can deliver.
   The flux is now accumulated over `RUN-ENGINE!`'s own substeps and handed
   over as the frame's average, which pulses by itself when the frame is
   short next to a revolution and smooths when it is not. At 1200 rpm 18 of
   40 frames still come out quiet, which is the pulse surviving the fix.

The common thread is worth stating plainly, because it is the same thread
as the collocated grid above: **every one of these renders as a plausible
picture.** A missing source looks like a clear day, a sealed box looks like
a wall of smoke, an overwritten field looks like haze, and an aliased
source looks like a jet. None of them was found by looking. All of them
were found by printing numbers — peak density against resolution, residual
against sweep count, frames-with-no-exhaust against rpm — which is what §2
means by headless being the test path.

The framing was the fifth. The camera is sized from the castings, and the
plume domain runs three stub-lengths downstream, so even a working plume
was mostly off the right-hand edge of the window. `FRAME-PLUME-CAMERA`
frames the air as well when the plume is on.

Heat shimmer over the fins, which §6.4 asks for as a screen-space
refraction, is **not** done and is the one part of §6 still outstanding.

**M7 — forces and instruments.** Arrows, p–V, pressure and torque traces, port
timing wheel, the readouts.

**M8 — the controls.** Kick-start by dragging, the sliders, preset views, the
key legend. *Ends when* someone who has not read this document can sit down
and get it running. Picking the flywheel with the mouse lands here rather than
at M2, where it was first listed: it needs a ray cast against the mechanism,
which is interaction work and not rendering work.

**M9 — the exhaust pipe, and the note it makes.** Quasi-1D unsteady gas
dynamics in a divergent–convergent expansion chamber: the mesh method over the
pipe, the negative wave off the diffuser pulling extra charge through, and the
positive wave off the baffle cone plugging the port before it closes.

This milestone pays for itself twice (§7.2). *Ends when* the engine has a
**power band** — a torque curve with a peak and a cliff rather than a smooth
hump — **and** the exhaust note becomes a two-stroke's, with the pipe's
resonances appearing in the spectrum at the frequencies its geometry predicts
and moving when it is lengthened. It is last because it is the hardest single
piece, and because everything before it is worth having without it.

## 10. Risks

**The pressure rise at TDC is stiff.** Mitigated by stepping in crank angle
rather than time (§3.4), which makes the stiffness speed-independent, and by
halving the step through combustion. If RK4 at 0.1 °CA still misbehaves the
fallback is an implicit step over the combustion window only.

**The start/idle/stall loop is a tuning problem, not a coding one.** Getting
an engine that starts *reliably enough to be satisfying* and *unreliably
enough to be honest* is a narrow band, and it depends on `τ_0`, the residual
model of §3.5 and the friction coefficients together. Budget real time at M8.

**Procedural CSG for the ports is fiddlier than it looks.** Cutting a curved
window in a cylinder wall and getting clean caps is the kind of geometry
problem that eats a day. Fallback: build the wall as a swept profile with the
window boundary already in the profile, which avoids booleans entirely.

**Volume rendering cost.** A raymarch through two volumes at 4K is not free.
Mitigated by marching at half resolution and upsampling, which is invisible
on gas.

**The 0D-model / 3D-picture boundary.** §5.4 is the place where this project
could quietly start lying. The mitigation is structural: the charge field
lives in `render/`, nothing in `engine/` reads it, and its totals are
renormalised to the model's masses every frame.

**The libGL trap.** Already solved and carried over, and the test suite
asserts a non-null GL version string rather than leaving it a mystery.

**Audio glitching is the most user-visible failure mode there is.** A dropped
frame is invisible; a buffer underrun is a click everybody hears. Mitigated by
never allocating in the audio path, a generous ring buffer, and a writer
thread that does nothing but write. The fallback if bursty physics still
starves it is to run the cycle solver a fixed lead ahead of the audio clock
rather than in step with the frame.

**Aliasing in the sound.** The §7.4 step-rate floor and the decimating
low-pass are both load-bearing. Getting either wrong produces a whistle that
tracks rpm and *sounds like an engine*, which is the dangerous part — it is
easy to mistake for a feature. The Nyquist assertion in §7.7 exists to catch
it in CI rather than by ear.

**The plume is the most expensive thing in the project.** A 128×192×128
pressure projection every frame is not free even on a 3070. Mitigated by
half-resolution marching, a multigrid V-cycle rather than raw Jacobi, and a
quality setting that is allowed to reach zero — the plume is the one
subsystem the engine is still complete without.

**An Eulerian grid has edges.** Pull the camera back far enough and the plume
walks out of its domain. Mitigated by sizing the domain generously and letting
it follow the camera loosely; a hard failure here is cosmetic, not physical.

---

## 11. Decisions

### Settled

- Single-cylinder, piston-ported, loop-scavenged, ~50 cm³, air-cooled.
- Staged gas dynamics: 0D filling-and-emptying at M3, quasi-1D exhaust at M9.
- Own linear algebra and own immediate-mode UI; the core stays
  dependency-free (§4.2).
- Fixed crank-angle stepping, RK4.
- All geometry generated from one parameter block (§2.1).
- Headless EGL as the test path; the window as a second consumer (§2.3).
- Benson–Brandham scavenging, because its phases are what the picture needs
  to show (§3.8).
- Sound is synthesised from computed pressures and forces; nothing is
  sampled (§2.7, §7). PulseAudio first, ALSA behind it, silence if neither
  answers.
- The audio requirement sets a floor under the integration step (§7.4)
  rather than the audio being resampled from whatever the physics gave it.
- The exhaust plume is a real fluid solve (§6), not a particle system, and
  its smoke density is the unburned fraction the model actually lost.
- In slow motion the sound stretches honestly down to 0.05× and then mutes
  (§7.6). One model, one clock.

### Still open

- **Reed valve or rotary inlet** as a switchable induction type. Both break
  the inlet's symmetry about TDC and would make an instructive comparison —
  the same engine, three induction systems, three torque curves. Cheap once
  §3.7 exists, because a reed is a pressure-dependent area.
- **The charge field's dimensionality** — a 2D axial–radial field revolved
  for display, or a coarse 3D grid. The 2D one is much cheaper and, with a
  loop-scavenged engine, probably tells the same story; the 3D one can show
  the two transfer streams as separate streams rather than as a ring.
- **Stereo, and where the listener stands.** Currently one channel from a
  compact source. Exhaust and intake are physically a metre apart and
  radiate differently; giving them positions and the listener a head would
  cost little and add a lot. Directivity of the pipe mouth likewise.
- **Whether the modal body of §7.3 should be derived rather than fitted.**
  A dozen frequencies and Q factors are hand-set at M5. They could in
  principle come from the geometry the mesh builder already has.
- **Two-way coupling between the plume and the engine.** Currently the
  exhaust drives the air and the air does not push back. Real back-pressure
  from a still, hot, enclosed space is a genuine effect and would be cheap
  once §6 exists.
- **Multi-cylinder.** A twin would make the flywheel argument of §3.9 much
  richer. Not before M9.
- Whether to ship a **second engine** — a small four-stroke — purely to make
  the two-stroke's compromises legible by contrast.

---

## 12. Sources

Every calibrated constant in the code carries a docstring naming the row
below that it came from (§2.2). This section is that bibliography, and it ends
with an explicit list of what is *not* sourced — because a number nobody can
trace is a number nobody can correct.

**Citations are given as precisely as they are known.** DOIs and page numbers
below have not been checked against the originals, so treat them as pointers
for finding the work rather than as verified references; the author, year and
title are the reliable part.

### The engine

- **Blair, G. P., _Design and Simulation of Two-Stroke Engines_.** SAE
  International, 1996. ISBN 0-7680-0440-3.
  <https://www.sae.org/publications/books/content/r-161/>
  The standard reference for this engine type, and the intended source for
  port timing conventions, discharge coefficients, scavenging models and the
  quasi-1D pipe method of M9. If one book underlies this project, it is this
  one.
- **Heywood, J. B., _Internal Combustion Engine Fundamentals_.** McGraw-Hill;
  2nd edition 2018, ISBN 978-1-260-11610-6.
  First-law formulation for the open control volume (§3.4), the definitions of
  BMEP, delivery ratio and the efficiencies (§3.8), and the general treatment
  of heat transfer and heat release.

### Heat release and heat transfer

- **Wiebe, I. I. (1956; German translation 1970), _Brennverlauf und
  Kreisprozeß von Verbrennungsmotoren_.** VEB Verlag Technik, Berlin.
  The burned-mass-fraction function of §3.5. The conventional
  spark-ignition constants `a = 5`, `m = 2` are what this project uses.
- **Woschni, G. (1967), "A Universally Applicable Equation for the
  Instantaneous Heat Transfer Coefficient in the Internal Combustion
  Engine".** SAE Technical Paper 670931.
  <https://doi.org/10.4271/670931>
  §3.6's correlation, including the `C₁` values of 6.18 during gas exchange
  and 2.28 with the ports shut, and the combustion term `C₂`.
- **Annand, W. J. D. (1963), "Heat Transfer in the Cylinders of Reciprocating
  Internal Combustion Engines".** Proceedings of the Institution of Mechanical
  Engineers 177(1). The main alternative to Woschni, not used here, recorded
  because a disagreement between the two is the first thing to try if the
  expansion line ever looks wrong.

### Scavenging

- **Benson, R. S. & Brandham, P. T. (1969), "A method for obtaining a
  quantitative assessment of the influence of charging efficiency on
  two-stroke engine performance".** International Journal of Mechanical
  Sciences 11(3).
  <https://doi.org/10.1016/0020-7403(69)90046-4>
  The two-zone displacement-then-mixing model of §3.8, and the pair of fitted
  numbers — `Λ_pd` and `σ` — that this project uses to mean "loop-scavenged,
  Schnürle ports".
- **Sher, E. (1990), "Scavenging the two-stroke engine".** Progress in Energy
  and Combustion Science 16(2).
  <https://doi.org/10.1016/0360-1285(90)90046-6>
  A review of the whole family of scavenging models and where each one is
  honest. The place to go when Benson–Brandham stops being good enough.
- **Schnürle, A. (1926).** The loop-scavenging arrangement the transfer ports
  of §3.1 are copied from — two transfers aimed at the wall opposite the
  exhaust, so the incoming charge turns over rather than running straight
  out. German patent; the arrangement is universally known by his name.

### The fluid and the pipe

- **Blair, ibid., chapters on unsteady gas flow.** The mesh method for the
  quasi-1D expansion chamber of M9, and the physics of why a tuned pipe
  returns charge to the cylinder.
- **Morse, P. M. & Ingard, K. U., _Theoretical Acoustics_.** Princeton
  University Press, 1986. The compact-source radiation of §7.1: far-field
  pressure as the time derivative of volume flow.

### The picture

- **Stam, J. (1999), "Stable Fluids".** SIGGRAPH '99.
  <https://doi.org/10.1145/311535.311548>
  The semi-Lagrangian advection and pressure projection of §6.1 — the reason
  the exhaust plume can be solved at any step size without exploding.
- **Fedkiw, R., Stam, J. & Jensen, H. W. (2001), "Visual Simulation of
  Smoke".** SIGGRAPH '01.
  <https://doi.org/10.1145/383259.383260>
  Vorticity confinement, which puts back the small-scale curl that
  semi-Lagrangian advection eats, and without which §6's plume is grey mush.

### What is *not* sourced

Stated plainly, because §2.2's rule is only worth having if its exceptions are
listed:

- **Every number in §3.1's geometry table.** They are a plausible 50 cm³
  piston-port single and they are internally consistent, but they are not
  taken from a specific engine's drawings.
- **Every band in §3.12.** They are the right order and the right shape for
  the class, and they are currently sourced to general engineering knowledge
  rather than to a page. They *are* used as test thresholds, which §3.12 flags
  as the thing to fix first.
- **The fitted scavenging pair** `Λ_pd = 0.55` and `σ = 0.16`, and the
  ignition group of §3.5 — magneto threshold, misfire residual limit, delay
  and burn-duration sensitivities. These were chosen to put M3's results
  inside §3.12's bands, which makes them calibration rather than measurement,
  and the bands themselves are the unsourced part.

The structural checks of §3.12 need no source and can be trusted the day they
are written. The behavioural bands cannot, and the distinction is the honest
one to keep in view.

## Copyright

© 2026 Mathias Menzel-Nielsen.
