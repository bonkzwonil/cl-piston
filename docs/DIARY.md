# Diary

What was discovered while building it, and what those discoveries changed.

[concept.md](concept.md) says what the engine is and why. This file says what
happened when someone tried to build it: the things nobody knew until the code
was written, the assumptions that did not survive contact with a compiler, and
the decisions that changed as a result. The two are meant to disagree only about
tense — where a finding changed the design, the concept document was updated
and the entry here says so.

**The rule for what goes in.** An entry earns its place if it would cost
somebody an afternoon to rediscover, or if it changed a decision. This is not a
changelog — `git log` is the changelog, and a diary that lists what was added is
a worse version of it. What belongs here is the *reasoning that is not visible
in the diff*: why the obvious formulation was wrong, what a test was checked
against, which bug was found by reading rather than by running.

Entries are dated, in the order they happened, grouped by milestone. Each is
titled with the finding rather than the fix, so the contents can be read as a
list of things now known.

Once there is something to watch — M2 opens a window — this file picks up the
other half of its job: recording what the engine turned out to do, as against
what the design predicted it would. Those are rarely the same list.

---

## M0 — the stack stands up

*2026-08-18*

### The audio backend has to record what succeeded, not what loaded

`open-audio-sink` tries PulseAudio and falls back to ALSA. The first version
worked out which backend it had ended up with by looking at which library had
been loaded — `*pulse-loaded*` was set, therefore PulseAudio.

That is wrong in a way that is invisible on a working machine. `libpulse` can
be present, `dlopen` cleanly, and still have no server behind it: the load
succeeds and `pa_simple_new` then returns NULL. In that case ALSA is what
actually holds the handle, while the sink is labelled `:pulse` — and the next
`audio-write` passes an ALSA `snd_pcm_t*` to `pa_simple_write`. That is not an
error return, it is a foreign call on a pointer of the wrong type.

Found by reading rather than by running, because this machine has a working
PulseAudio and would never have taken the path. It is exactly the class of bug
that only appears on a machine configured differently from the one it was
written on — which is to say, on somebody else's.

The fix records the backend from what opened, not from what loaded.

### Measuring a frequency needs more than a DFT

[§7.7](concept.md#77-sound-is-testable-headless-and-it-is-tested-that-way) says the audio is tested by rendering it to a file and looking at the
spectrum. Writing the first such test turned up two problems with the naive
version, both of which will matter far more at M5 than they do for a 440 Hz
sine.

At 48 kHz over 4096 samples the bin spacing is **11.7 Hz**. That is too coarse
to tell a correct answer from a nearly-correct one — a test that accepts ±12 Hz
would accept an engine reported at 108 Hz when it is turning at 117.

And an unwindowed frame leaks: a tone that does not sit exactly on a bin smears
across the whole spectrum, and the peak ends up somewhere the tone is not.

So the analysis grew a Hann window and a parabolic fit across the peak's three
log-magnitudes. That machinery is not M0's convenience; it is what [§7.7](concept.md#77-sound-is-testable-headless-and-it-is-tested-that-way)'s later
assertions need in order to mean anything, and it was much cheaper to discover
now, with a signal whose right answer is known exactly, than at M5 with an
engine note nobody has heard before.

### CFFI resolves foreign symbols at call time, which is what makes silence free

[§7.5](concept.md#75-getting-it-out--pulseaudio-alsa-behind-it) promises that a machine with no audio server still runs and that callers
never branch on whether sound exists. That rests on being able to *load*
`cl-piston/audio` where there is no `libpulse` and no `libasound` at all —
otherwise the system fails to build in exactly the environment it claims to
tolerate, which is a CI container.

Rather than assume, it was checked: a `defcfun` naming a symbol that exists
nowhere loads without complaint and signals `UNDEFINED-ALIEN-FUNCTION-ERROR`
only when called. Since nothing calls a backend's functions unless that
backend's library has actually been `dlopen`ed, the silent path is safe by
construction.

Worth knowing before writing a CI job that depends on it.

### The M0 frame is drawn from a position the model computed

`render/smoke.lisp` is a sketch that gets deleted at M2, so it would have been
reasonable to place the piston by hand. It is not: the crank angle goes into
[§3.2](concept.md#32-kinematics--the-crank-slider)'s closed form and the shader receives a position it did not compute. That
is [§2.1](concept.md#21-the-picture-is-generated-from-the-model)'s boundary — model computes, shader draws — exercised on the first day,
before there is anything at stake.

It also became a test rather than a comment. Two crank angles must produce two
different pictures; if they do not, the uniform is not arriving and the frame
is decorative.

---

## CI — the workflows

*2026-08-18*

### `test-render-ci` was an alias for a target that cannot run in CI

`make test-render-ci` was defined as an alias for `make test-render-mesa`,
which wraps itself in `guix shell mesa --`. There is no guix inside a CI
container, so the render job would have failed before it ever reached a shader.

antsim has the same bug, inherited along with the Makefile.

It is now its own target, using the container image's own Mesa and setting
`EGL_PLATFORM=surfaceless` so `eglGetDisplay` succeeds with no display server
of any kind.

### A skipped GL test is worse than a failing one

The render suite skips its GL tests when no context is available. That is the
right answer on a developer machine with no driver installed and exactly the
wrong one in CI: a container whose Mesa EGL driver was missing — `libegl1` is
only the loader, `libegl-mesa0` and `libgl1-mesa-dri` are what actually draw —
would have passed the render job having rendered nothing at all.

So `CL_PISTON_REQUIRE_GL` turns a missing context from a skip into a failure,
and `make test-render-ci` sets it. Verified both ways by forcing the context
unavailable: without the flag, 7 skips and exit 0; with it, 7 failures and exit
1, with a message naming the two packages that are actually missing.

Nobody looks twice at green. That is the whole argument.

---

## M1 — kinematics and dynamics

*2026-08-19*

### Crank angle cannot be the integration variable

This is the substantive change M1 made to the design.

[§3.4](concept.md#34-thermodynamics--filling-and-emptying) specified fixed steps in **crank angle**, and the reasoning was sound: the
stiff part of the problem is the pressure rise near TDC, which is stiff *in
crank angle* and stays exactly as stiff at 1000 rpm as at 8000, so a step
chosen once is right everywhere. That argument is about the thermodynamics and
survives intact.

The dynamics cannot be integrated that way. Rewriting [§3.9](concept.md#39-dynamics--angle-dependent-inertia-and-why-the-flywheel-earns-its-keep)'s equation of motion
with θ as the independent variable gives

```
dω/dθ = ( τ − ½·(dJ/dθ)·ω² ) / ( J(θ)·ω )
```

which divides by ω. And ω is exactly zero in the two situations this entire
project is *about*: an engine standing still waiting to be kicked, and an
engine stalling under load. A formulation that cannot represent a stopped
engine is no use to a simulation whose whole interaction is starting one.

The state therefore advances in **time**, with the step *bounded* in crank
angle:

```
dt = min( dt_max , Δθ_max / ω )
```

Whenever the engine is turning, this is crank-angle stepping in all but name —
the same Δθ per step, and [§3.4](concept.md#34-thermodynamics--filling-and-emptying)'s stiffness argument unchanged. When it is not
turning, `dt_max` takes over and nothing divides by anything.

The consolation is that it made [§7.4](concept.md#74-sample-rate--the-coupling-nobody-expects) **simpler**. The audio floor had been
planned as an rpm-dependent bound on Δθ, because a crank-angle stepper's sample
rate in time is proportional to engine speed. In the new formulation the floor
is just `dt_max = 1/96000 s` — the other half of an expression that was going
to be there anyway. At 7000 rpm the crank-angle bound governs and the engine is
oversampled for audio regardless; at idle `dt_max` governs and guarantees the
rate.

[§3.4](concept.md#34-thermodynamics--filling-and-emptying), [§4.3](concept.md#43-the-clock) and [§7.4](concept.md#74-sample-rate--the-coupling-nobody-expects) are updated.

### A stiction guard swallowed the friction it was meant to sit beside

The friction model is `τ₀ + c₁·|ω| + c₂·ω²` opposing motion, with a stiction
branch below 10⁻⁴ rad/s so a breakaway torque holds the crank still instead of
letting it creep. [§3.11](concept.md#311-starting-idling-stalling--the-loop-the-whole-thing-hangs-on) needs that: "kick it gently and it never reaches
ignition speed" should be a result of the model, not a special case in the
interaction.

As first written the branch triggered whether or not there *was* a breakaway
torque. So an engine configured with pure viscous friction — exactly what the
analytic coast-down test uses, because `J·ω̇ = −c₁·ω` has the closed solution
`ω(t) = ω₀·exp(−c₁t/J)` — lost its viscous term below 10⁻⁴ rad/s and coasted
forever at a whisker above zero.

Guarding the branch on a non-zero static torque fixes it.

What is worth recording is *how* it was found: the test had a closed form to
disagree with. A test that merely asserted "it slows down" would have passed.
This is the argument for choosing acceptance criteria that have analytic
answers wherever one exists — not because the analytic case is realistic, but
because it is the only kind of test that can tell nearly-right from right.

### The energy test was checked for teeth, by breaking the physics on purpose

[§3.9](concept.md#39-dynamics--angle-dependent-inertia-and-why-the-flywheel-earns-its-keep)'s equation of motion carries a term that is easy to leave out:

```
J(θ)·ω̇ + ½·(dJ/dθ)·ω² = τ
```

The `½·(dJ/dθ)·ω²` is the torque the engine spends accelerating and
decelerating its own piston twice per revolution. Drop it and the equation
still looks complete; worse, the *result* still looks plausible, because a
motored engine then comes out at exactly constant ω — which is what anyone
would naively expect.

The acceptance test says a motored cycle conserves ½·J(θ)·ω². Rather than trust
that it would catch the omission, the term was deleted from a scratch copy and
the suite re-run: the energy drifts by **0.98% over thirteen revolutions**, and
two tests go red — the conservation one, and the one asserting that speed
fluctuates within a revolution at all.

So the test does what its docstring claims. That is now known rather than
hoped, and it cost one throwaway run.

### The numbers the parameter block produces

Port *heights* are primary and timings are derived ([§2.1](concept.md#21-the-picture-is-generated-from-the-model)). What comes out:

```
displacement 49.26 cm³    CR trapped 7.50 : geometric 11.75  (ratio 1.567)
exhaust  94.9° / 265.1°    transfer 119.9° / 240.1°    inlet 290.1° / 69.9°
blowdown 25.0°             mean piston speed 9.15 m/s at 7000 rpm
```

Every one is within a fifth of a degree, or a hundredth, of what [§3.1](concept.md#31-geometry-and-the-scale-it-sets) predicted
from heights rounded to a tenth of a millimetre. The 1.567 is the "about 1.6"
[§3.1](concept.md#31-geometry-and-the-scale-it-sets) claims for the gap between the two compression ratios — the number that
says the trapped ratio really is being measured from exhaust closure and not
silently over the full stroke.

---

## Tooling

*2026-08-19*

### A persisted shell directory overwrote the wrong project's diary

Recorded because it is a hazard of the working environment rather than of the
code. The shell used to build this project keeps its working directory between
commands. A single `cd` into `~/coden/antsim` to read that project's diary for
reference left every later relative path pointing there, and the first thing
written afterwards — this file — landed on top of antsim's copy instead.

Caught immediately (antsim's `docs/DIARY.md` was restored from git, unchanged,
and nothing else in that repository was touched), but the lesson is cheap to
record and expensive to relearn: **absolute paths, or `git -C`, when more than
one checkout is in play.** A relative path is a bet that the directory has not
moved since the last command, and that bet is invisible when it loses.

---

## M2 — the renderer and the window

*2026-08-19*

### One number found two different mesh bugs, and a picture would have found neither

Generated geometry goes wrong in two ways: a surface fails to close, or a face
is wound inward. Both happened while writing `render/mesh.lisp`, and neither is
visible in a rendered frame — an inside-out solid lights perfectly plausibly
until something cuts it, and a small hole in a barrel wall looks like a port.

`mesh-volume` catches both with the divergence theorem: `V = ⅙·Σ (a × b)·c` is
positive only if the surface closes **and** the winding is outward. The lathe
came out at exactly `−170.298 cm³` where a hand estimate said `+170.2`, which
is not an approximation failing, it is a sign — every face wound the wrong way.
And when that was fixed the piston flipped negative on its own, because its
profile had been written crown-downward while the corrected lathe wants the
material kept on the left.

Two things worth keeping from this. The estimate mattered as much as the test:
knowing roughly what the barrel *should* weigh is what turned "the number is
wrong" into "the number is exactly right and negative", which is a different
bug with a different fix. And volume is the right invariant rather than edge
counting, because these meshes duplicate vertices at every seam to get crisp
mechanical edges — an edge-sharing test would report every deliberate crease as
a crack.

### The inlet window was drawn a window-height too low, and the timing was fine

[§3.3](concept.md#33-port-timing-is-not-a-schedule-it-is-an-area) derives port timing from a crown descent, and that arithmetic was right.
But a crown port and a skirt port are uncovered from opposite ends: the crown
uncovers the exhaust *downward* from the window's top edge, while the skirt
uncovers the inlet *upward* from its bottom edge, because the skirt occupies
everything above its own lower edge and the window talks to the crankcase
through whatever is below it.

`port-window-top` returned the bottom edge for the skirt case. The physics was
unaffected — timing comes from the threshold, not from the drawing — so
nothing failed. The picture would simply have shown the inlet in the wrong
place, and the only way to notice would have been to compare it with the skirt
that is supposed to be uncovering it.

Which is now a test, and the identity it states is the interesting part: at the
inlet's threshold descent, the skirt's lower edge and the window's bottom edge
must be *the same height*, because they are the same edge of the same piece of
metal approached from two directions. That is the sort of claim [§2.1](concept.md#21-the-picture-is-generated-from-the-model) is made
of, and stating it is the only defence against a drawing that quietly disagrees
with the model it was generated from.

### The section cap that was planned is not the section cap that was built

[§5.3](concept.md#53-the-cutaway) specified a stencil pass to fill the cut face. What is there is back-face
culling turned off and the fragment shader flipping the normal: once the front
of a part is clipped away, what remains is the inside of its far wall, and
shading *that* as cut material gets most of the way for a fraction of the
machinery. On nested cylinders — which is what an engine is — the far wall is
very nearly where a flat cap would be.

The honest difference is written into [§5.3](concept.md#53-the-cutaway) rather than left implied.

What was **not** anticipated is a legibility problem that only exists once a
section exists. In a cutaway, most of what you can see is cut. Shading cut
metal the way cut metal actually looks — pale and bright — turned the entire
frame into one white mass with the outside indistinguishable from the inside.
Drawing it in a contrasting warm tone fixes it instantly, and it is not an
invention: it is what hatching a section has meant on engineering drawings for
two hundred years. The first version of that frame is the clearest argument in
the project so far for building the renderer before the thermodynamics.

### A test threshold set by intuition would have failed a working renderer

"Two crank angles must produce two different pictures" needs a number: how
much of the frame has to change. Twenty per cent felt right. The real answer
for a 300×240 sectioned view is about **four** per cent, because most of the
frame is background, barrel and crankcase — none of which move — and much of
what does move is behind the cut.

The test was written with the threshold at 20% and failed against a renderer
that was working correctly. Measuring first, then setting the bound at 2%, is
the difference between a test that guards the property and a test that guards
somebody's guess about it.

### A carried-over file was correct in a 2D project and wrong in a 3D one

`render/hud.lisp` is antsim's, near enough verbatim: the 3×5 font, the
instanced-quad shader, the persistent-mapped buffer. It worked there for
years. Here the panels drew their boxes and **not one glyph**.

antsim renders in two dimensions and never enables `GL_DEPTH_TEST`, so its
HUD never had to think about depth. `draw-engine` leaves it on. Every HUD
quad is emitted at z = 0 — depth 0.5 — so a panel's *background* passes the
test against a cleared buffer and writes 0.5, and then every glyph placed
on top of it, at exactly that depth, fails `GL_LESS` and disappears.

The symptom is what makes it worth recording. Text outside a panel drew
fine, because there was nothing under it writing depth. So the evidence was
"the boxes work, the writing does not, and loose text works" — which points
at the glyph path, the font upload, the SSBO binding, anything but the
depth buffer. Rendering the HUD alone, with no engine behind it, was what
settled it: in isolation everything worked, so the fault was in state the
engine pass left behind rather than in the HUD at all.

The lesson generalises past this bug: **when carrying working code between
projects, the risk is not the code, it is the ambient state the code
silently assumed.** `hud-draw` now saves, clears and restores the depth
test itself, which is what an overlay should have done from the start.

### Reading a frame back leaves the wrong framebuffer bound

Found immediately afterwards, while writing the test for the above.
`read-offscreen` resolves the multisample target into the readable one and
leaves the *resolve* framebuffer bound. Anything drawn after it therefore
goes somewhere that the next resolve will overwrite.

The test drew the engine, read the frame, drew the HUD and read again — and
measured that the HUD had changed exactly 0.0% of the picture. Which was
true: it had been drawn into a buffer that was then blitted over.

Nothing in the project hits this outside a test, because the real paths
draw and then capture once. It is recorded because "read it back halfway
through building the frame" is a natural thing to want to do, and the
failure is silent.

### A solid of revolution cannot be seen to spin

M2's whole promise was that you could watch the mechanism turn, and the
flywheel — the part specifically described as visibly earning its keep — is
perfectly axisymmetric. A spinning one and a stationary one produce the *same
image*. Not approximately: identically, to the last pixel.

No amount of shading fixes it, because there is nothing there to distinguish.
It is a case where the honest model and the useful picture genuinely diverge,
and the resolution is to add something real engines have anyway: twelve
alternating sectors round the rim with one in a contrasting colour, which
gives absolute position as well as motion. Real flywheel magnetos carry timing
marks for exactly the reason we needed them.

The marks are computed in **object space**, which is the part that would be
easy to get wrong: a pattern keyed to world position would paint itself onto
the scene and leave the wheel looking motionless while the marks slid over it.

Filed under things the design could not have predicted. Nothing in [§5.2](concept.md#52-the-parts-are-generated-not-modelled) was
wrong; it simply did not occur to anyone that the part chosen to demonstrate
rotation was the one part incapable of showing it.

### The gallery is ten times bigger on disk than it needs to be

`render/png.lisp` emits **stored** deflate blocks — a valid zlib stream that
needs no compressor, which is exactly the right trade for a file the test
suite writes and reads back, and which is why the PNG writer could exist
before anything it would photograph.

It is the wrong trade for a gallery. Six frames at 1000×750 came to 2.25 MB
each, because that is what 1000×750×3 bytes weighs when nothing compresses it.
Git's own zlib flattens them again in the object store, so the repository does
not carry the full cost, but the working tree does and so does anyone cloning
it.

The fix is not in the writer. `make gallery` now renders *larger* than before —
1600×1200, and the poster at 1140×1500 — and pipes the result through
ImageMagick to JPEG at quality 90, keeping only the JPEGs. Seven images come to
475 KB where six smaller PNGs came to 13.5 MB: a factor of twenty-eight, at
higher resolution.

Two details worth keeping. The binary is `convert`, not `magick` — this is
ImageMagick 6, and the newer name is not merely an alias that happens to be
missing, it is a different major version's entry point. And the conversion
forces `-sampling-factor 1x1`: these are synthetic frames with hard edges
between flat areas, and the usual 4:2:0 chroma subsampling puts coloured
fringes on exactly the port outlines the pictures exist to show.

A fixed-Huffman deflate in the PNG writer would still be worth having — perhaps
a hundred lines, no dependency — but it is no longer urgent, and it is not M2's
job. The test suite's own captures stay PNG, where losslessness is the point.

### Who owns the GL context

`render-engine-png` draws into an offscreen target but does **not** create a
context: the caller owns that, because the caller is the one that knows
whether it is a window, a test or a batch job. `render-gallery` is a top-level
command with nobody to inherit from, so it makes its own.

Getting that split wrong twice — once in the gallery, once in a test — produced
the same symptom both times: `glCheckFramebufferStatus` returning literally
zero. Which is the libGL trap of [§5.8](concept.md#58-headless-and-the-libgl-trap) wearing a different hat, and it is worth
recognising on sight: **a GL call that answers zero where it should answer an
enum is almost always "there is no current context", not "the thing you asked
about is broken."**

---

## M3 — it fires

*2026-08-19*

### The burn runs through top dead centre, where the angle wraps

The most expensive bug in the project so far, and the one that looked most
like working code.

Ignition is 20° before top dead centre. On a crank angle that runs 0..2π that
is **340°** — so the burn starts near the end of the revolution and continues
*through* the wrap to zero. Every comparison of the form `θ > burn_start` goes
false the instant the angle resets, and `wiebe-rate` returned zero for the
rest of the window.

Combustion therefore ran for about thirteen degrees and stopped. The engine
still fired. It still made positive work. Peak pressure rose from 19.6 bar
motored to 28.6 bar fired, which is a perfectly plausible-looking number, and
the whole cycle had the right shape. What gave it away was the **gas
temperature**: 1104 K, when 132 J into 40 mg of charge has to produce a rise
of some 3000 K. The pressure looked believable; the temperature could not be
argued with.

`burn-elapsed` computes `(mod (θ − start) 2π)`, which is right on both sides
of the wrap — and, usefully, reads as *nearly a full revolution* when the burn
has not started yet, which is far past any burn duration and so means "not
yet" without a special case.

The general lesson: **a cyclic coordinate is not an ordered one.** Anything
that compares two crank angles has to say what it means by "after".

### A clamp meant to prevent one bug caused a worse one

The burn rate was clamped to `cf × 200` — cylinder fresh mass times an
arbitrary constant — with the intent of stopping combustion consuming more
charge than exists. The Wiebe curve already integrates to exactly the trapped
mass over its window, so the guard was unnecessary; and the constant, chosen
by feel, throttled the heat release to about a sixth.

Two wrong things compounding: a defensive clamp for a problem that could not
occur, with a magic number nobody had reasoned about. Removing it entirely was
the fix, and the only guard now is against burning a cylinder that has somehow
already emptied.

### Normalising against the wrong reference inflated every burn duration

[§3.5](concept.md#35-ignition-and-combustion) makes burn duration scale as `(m_ref / m_trapped)^n`, so a lightly-loaded
engine burns slowly. `m_ref` was a cylinder-full of ambient air.

A two-stroke never traps a cylinder-full. Its charging efficiency is about
0.42, so even at wide open throttle the ratio read 1/0.42 and the load term
behaved as though the engine were always at part throttle. Every burn came out
a third too long — 70° instead of 54° — and the consequence was a peak nearly
twenty degrees after top dead centre, with the pressure well below band while
nothing in the model was obviously wrong.

The reference is now what this engine actually traps at full throttle. The
lesson is about *what a normalisation constant means*: a ratio is only
dimensionless in the useful sense if its denominator is a state the system can
actually reach.

### Fixing the combustion fixed the scavenging, which had looked separately broken

Before the TDC bug was found, trapping efficiency read 1.00, scavenging
efficiency 1.00 and residual fraction 0.00 — an engine that lost nothing out
of the exhaust and trapped no burned gas at all, which no two-stroke does. The
obvious suspects were the Benson–Brandham parameters, and it was tempting to
start fitting `Λ_pd` and `σ`.

They were not the problem. With combustion truncated there was very little hot
gas to blow down, so the cylinder never reached a pressure that would drive
much out of the exhaust port, and the scavenging model was being asked to
distribute almost nothing. Once the burn completed, the same untouched
parameters produced TE 0.59, SE 0.89 and a residual of 0.11 — all inside
[§3.12](concept.md#312-the-acceptance-list--what-must-be-true-without-a-picture)'s bands.

**Two wrong-looking subsystems, one cause.** The temptation to fit parameters
until the symptom goes away is exactly what would have hidden the real bug and
left a scavenging model calibrated to compensate for a broken flame.

### The engine over-revs, and that is the right answer

Unloaded it runs to around 10 000 rpm. The first instinct was that friction is
wrong; it is not — the friction model gives about 2 N·m at that speed, which
corresponds to an FMEP near 2.5 bar and is entirely reasonable.

What is missing is that a real two-stroke's torque *falls off a cliff* past its
tuned speed, and the thing that makes that cliff is the exhaust pipe. Without
one the delivery ratio sags only slightly with speed and the torque curve is a
gentle hump, so the engine keeps accelerating until windage catches it.

So this is not a defect to be tuned away with a fudged friction coefficient.
It is the honest behaviour of the model as specified, and M9 — the tuned pipe —
is exactly the milestone that fixes it. Recorded here so that nobody later
"corrects" it by inventing friction that is not there.

---

## M5 — first light on sound

*2026-08-19, taken before M4*

### The loudest thing in an engine note is not its fundamental

M0 built `dominant-frequency` — a windowed spectrum, peak-picked — and [§7.7](concept.md#77-sound-is-testable-headless-and-it-is-tested-that-way)'s
plan was to assert that the fundamental sits at rpm/60. Pointed at the engine
it reported 561 Hz for an idle and 1066 Hz at full throttle, where the firing
rates were 37 Hz and 200 Hz.

Nothing was broken. Those numbers are the **modal body** ([§7.3](concept.md#73-the-body-as-a-set-of-resonators)) ringing at 372,
610 and 915 Hz, excited by an exhaust that is a sharply pulsed source with a
long harmonic series. The loudest partial in an engine note is generally
several hundred hertz above its speed, which is exactly why an engine sounds
like an engine rather than like a low tone.

So there are two measurements, and the distinction is now explicit in the code:
`dominant-frequency` finds the loudest partial, `fundamental-frequency` finds
the *period* by normalised autocorrelation. [§7.7](concept.md#77-sound-is-testable-headless-and-it-is-tested-that-way)'s assertion is about the
period, so it uses the second.

### The octave error, and the case where halving is the right answer

Autocorrelation has a classic failure: a waveform repeating every T also
repeats every 2T, and if alternate cycles differ at all the correlation at 2T
can edge past the one at T. At 6000 rpm the measurement reported 56.8 Hz for a
114 Hz firing rate — exactly half, which is the wrong answer that looks most
like a right one.

The standard fix is sub-harmonic rejection: take the *shortest* lag within a
whisker of the best, rather than the best. Which then needed a second
correction, because "within a whisker" is not enough — the scan found a point
on the flank of the true peak and reported a frequency two percent high. The
shorter lag has to be a **peak**, not merely a value above a threshold.

The interesting part is where this stops being a bug. A two-stroke that fires
every *other* revolution is four-stroking, and its firing rate really is half
its speed — so a measurement forced to report the full rate regardless would be
lying about an engine that is audibly doing something else. The test says so:
alternate cycles at 85% still read the true rate, and alternate cycles at 5%
correctly read half.

### A one-pole anti-alias filter is not a filter

[§7.4](concept.md#74-sample-rate--the-coupling-nobody-expects) said the decimation low-pass "is not optional" and left it at that. A
single one-pole at 15 kHz is six decibels per octave, which from 15 kHz to 24
kHz is about three and a half decibels — near enough to nothing.

Measured: the top octave held **3.2%** of the audible band's energy. That is a
signal, and it folds down into a whistle that tracks engine speed, which is the
most dangerous kind of artefact because it *sounds like an engine*.

Three cascaded poles brought it to 0.15%, and moving the corner to 10 kHz to
0.066%. The cost was measured rather than guessed: about a quarter of the
energy between 4 and 6 kHz. That trade — brightness against alias rejection —
is the real engineering content of a decimator, and it is now written down with
the numbers that were used to choose.

### A brake-only dynamometer cannot motor an engine

The engine has no power band yet (M9), so it accelerates away from any speed it
is asked to hold, and a recording whose pitch is sliding has a spectrum that
means nothing. Hence a proportional governor on [§8.2](concept.md#82-the-controls)'s load control — a
dynamometer, which is a real instrument.

It could only brake. Asked to record a *motored* engine at 7000 rpm it could do
nothing but watch it fall to 5600 and decelerate hard, so the comparison
"fired versus motored" was between two different operating points and reported
the motored engine as the louder of the two.

A real dyno motors as well as absorbs. Letting the governor apply drive as well
as load fixed the comparison — and immediately exposed something worse.

### A constant exhaust temperature made a motored engine louder than a firing one

With the speeds finally matched, the model said a motored engine at 7000 rpm
was **1.7 times louder** than the same engine firing. That is absurd, and it
was believable for about a minute, because a motored two-stroke really does
still pump a full charge every revolution.

The cause was one line. A monopole radiates by displacing air, so the source
term is *volume* flow — and volume flow is mass flow divided by density. The
density was computed from a **constant** exhaust plenum temperature for both
cases. But a motored cylinder blows down at around 850 K and a fired one at
some 1500 K, so the same kilogram of gas displaces nearly twice the volume when
it has been burned. Using one figure for both understated the firing engine by
almost exactly that factor.

Outflow now carries the cylinder's own temperature and composition; only the
much rarer backflow uses the plenum's. Fired is now 4.3 to 4.6 times louder
than motored across the speed range, consistently.

Worth recording for how it was caught: not by a test, and not by listening.
By asking whether a number could possibly be right.

---

## Performance — making it run in real time

*2026-08-19*

M5 made the engine audible and immediately made a problem visible: the
simulation ran at **0.32× real time** at 6000 rpm, and audio only works near
real time ([§7.6](concept.md#76-threading-and-what-happens-in-slow-motion)). Four fixes, in the order the profiler asked for them.

### Forty per cent of the runtime was recomputing a constant

`sb-sprof` put `crank-angle-at-descent` at 40% of total time. That function
inverts the crank-slider by bisection — eighty iterations, each with a sine, a
cosine and a square root — and it was being called from the event handler
**every step**, twice, to derive port timings that are fixed properties of the
engine and had not changed since it was constructed.

Memoising them onto the port took the simulation from 0.32× to 0.56×.

Worth recording as a general point: this was not slow code. It was *correct*
code called from the wrong place, and no amount of optimising the bisection
would have found it. The profiler found it in one run; reading the code had
not, across three milestones.

### Declaring argument types tells the compiler nothing about results

With the bisection gone the profile was flat and about a quarter of it was
`SB-KERNEL:TWO-ARG-*` and friends — generic arithmetic, boxing every
double-float intermediate.

`(declaim (optimize (speed 3)))` alone barely helped, which was the surprise.
The functions all declared their *arguments* — `(declare (type f64 theta))` —
and none declared what they *returned*, so every caller received something of
unknown type and every arithmetic operation on it went through the generic
path.

Adding `ftype` proclamations took it from 0.58× to 0.82×. The lesson is
narrow and useful: **in SBCL, declaring inputs speeds up the function;
declaring outputs speeds up everyone who calls it.**

### The design had specified the optimisation three milestones earlier

[§3.3](concept.md#33-port-timing-is-not-a-schedule-it-is-an-area) says, and has said since the concept was written, that a port's open area
"depends on nothing that changes, so it is computed once at startup and the
flow solver just indexes it". `make-port-table` was written at M1 and tested at
M1. Nothing ever used it: `port-area` computed the crank-slider and a pair of
arcsines on every call, three ports deep, four Runge–Kutta stages deep, a
quarter of a million steps per simulated second.

Wiring in the table that already existed: 0.82× to 1.35×.

A design document is not an implementation, and a test that a table is correct
is not a test that anything reads it.

### The step was finer than it needed to be, and M1 had already said so

Cumulatively the above gave 3.9×, which was still not enough headroom once
graphics and audio were added. So the step bound became a setting — and
measuring the settings turned up something better than a knob.

At 0.5 °CA instead of 0.25 the answers move by 0.03% on IMEP, 0.3% on peak
pressure, and *nothing at two decimal places* on the three scavenging
efficiencies — for two and a half times the speed. M1's convergence test had
been reporting exactly this since it was written: halving the step did not
change the result, which means the step was already smaller than necessary.
Nobody read it as a statement about the default.

`:normal` is now the default and the suite pins itself to `:fine`, so a
published number is never produced at a resolution nobody would publish.

End to end, with simulation, audio, geometry and HUD all running: **0.32× to
1.84×** at 6000 rpm.

---

## Taming the revs — two things that were missing rather than wrong

*2026-08-19*

The engine reached 9500 rpm at a fifth throttle and would not stop
accelerating at full. Holding it on a dyno and reading the torque balance
showed why, and neither cause was a bug in what existed — both were things
that did not exist.

### The throttle had almost no authority, because there was no carburettor

The throttle multiplied the *inlet port* area. A fifth of a 272 mm² window is
still 54 mm², and 54 mm² fills a 50 cm³ crankcase without trying — so a
fifth-open throttle made 2.89 N·m against a fully-open 3.55.

A real engine does not restrict flow at the port. It restricts it at the
carburettor, whose bore for this class is 12 to 15 mm. [§5.9](concept.md#59-what-it-is-made-of-and-what-is-not-on-it-yet) had deferred the
carburettor as a *part* — metering, atomisation, float bowl, none of which the
model needs — and in deferring the part had also, without noticing, deferred
the hole. A bore is not metering.

Thirteen millimetres, in series with the port so the tighter one governs, took
the 20% throttle balance from 9500 rpm to about 6300.

### An engine with nothing to drive has nothing to do but accelerate

[§8.2](concept.md#82-the-controls)'s load control is a brake: constant torque, which is what a dynamometer
applies and the right model for one. It is the wrong model for what an engine
is usually attached to.

Almost everything an engine drives loads it as **ω²** — a propeller, a fan, a
vehicle against aerodynamic drag — and that quadratic characteristic is what
makes a throttle behave like a throttle. Against a constant brake an engine
either pulls away or stalls; against a quadratic load *every throttle opening
has a speed at which it settles*. With a light fan the sweep runs 3644, 5724,
7330, 7900 rpm across 10%, 25%, 50% and 100% throttle, which is a throttle.

Neither of these replaces M9. Full-throttle over-rev is still the tuned pipe's
business, and lightening the load still lets the engine run away, which is what
an unloaded two-stroke does.

---

## M4 — the gas picture

*2026-08-19, taken after M5*

### The field's ceiling was below the gas

The charge field spanned the crankcase floor up to *the crown's height at top
dead centre*. Which leaves the clearance volume — everything between the crown
at TDC and the head — outside the field entirely.

So the field had nowhere to put the gas at exactly the moment the gas matters
most: the whole of compression and combustion happened above its ceiling. It
took a test asserting that a point two millimetres above the crown's TDC height
is *cylinder* to notice, and that test had been written to check something else.

### Six passes over the grid, each re-deriving the same thing

The region test — is this cell cylinder, crankcase or metal — evaluates the
crank-slider. A field step makes six passes over the grid: advect, inject,
burn, and three inside the renormalisation. At 56 × 104 cells that is thirty-
five thousand crank-slider evaluations per step.

Caching the mask once per step is the obvious fix. The less obvious one was
that the field was being stepped **once per simulation step** rather than once
per frame — [§5.4](concept.md#54-the-gas--the-beautiful-part-and-the-honest-caveat) has said "advected each frame" since the concept was written,
and it means it: 200 kHz of physics against 60 Hz of picture. The first test
run simply never finished.

### The same wrap bug as M3's, in the opposite direction

`burn-elapsed` returns nearly 2π before a burn begins. That is deliberate: to a
*rate* it reads as "not yet", because anything past the window returns zero.

To a *fraction* it reads as "finished", and returns 1.0.

So throughout the ignition delay — the gap between the spark and appreciable
heat release — anything asking `wiebe` directly was told the charge had
entirely burned. The physics never noticed, because the first law uses the
rate. The flame noticed at once: it appeared at full size the instant the plug
fired, then collapsed to nothing when combustion actually started.

`burn-fraction` distinguishes the two cases. What is worth keeping from this is
narrower than "be careful with angles": **a wrapped coordinate encodes "before"
and "long after" as the same number, and whether that is safe depends entirely
on what you ask it.** The rate was safe. The fraction was not.

### The picture showed perfect scavenging, which the model does not claim

With the loop template running, no fresh charge ever reached the exhaust port.
The picture showed textbook displacement scavenging — and [§3.8](concept.md#38-scavenging--the-two-strokes-whole-problem-in-three-numbers) was
simultaneously reporting a trapping efficiency of 0.59, which is to say that
two fifths of everything delivered goes straight out of the pipe.

The picture and the model had parted company, which is precisely the failure
[§5.4](concept.md#54-the-gas--the-beautiful-part-and-the-honest-caveat) exists to prevent, and the renormalisation could not catch it: totals were
right, arrangement was wrong.

The fix follows [§5.4](concept.md#54-the-gas--the-beautiful-part-and-the-honest-caveat)'s own rule — the model owns the physics, the field
distributes it. `σ` of the incoming charge is injected on its way across to the
exhaust rather than at the transfer, so the ribbon is *placed* rather than
hoped for. Which is the honest way round: a template is not a solver, and
asking it to reproduce a coefficient it was never given is asking it to be one.

Then it was placed too well — hard against the port, making the gas there 99%
fresh while the cylinder was 13% fresh. Spread into a stream that mixes as it
crosses, it lands at 0.83 against the cylinder's 0.71 mid-scavenge, which is a
relationship rather than a coincidence. The test asserts the relationship.

### A sink that removed the right amount emptied the picture

The exhaust sink originally removed the full mass the model said had left,
concentrated in a blob a third of a bore across. That is up to a fifth of the
cylinder's contents per frame, in a small neighbourhood — so it emptied it
completely, and renormalisation then scaled the *remaining* cells back up to
the right total. The region around the exhaust port stayed permanently blank: a
hole in the picture exactly where the most interesting thing happens.

The sink's job is not mass balance. Renormalisation owns that. Its job is to
*bias* the field — to say that gas near the port is on its way out — so a
bounded fraction is the right amount and a full accounting is the wrong one.

Recorded because it is a general shape: when one mechanism guarantees a
quantity, a second mechanism enforcing the same quantity does not make it
doubly right, it makes it fight.

### Setting a uniform on a program that is not current

`glUniformMatrix4fv` failed with GL_INVALID_OPERATION on a matrix that was
perfectly valid. The uniforms for the gas program were being set before
`use-program` — so they went to whichever program happened to be bound, and the
error surfaced at the call that checked next rather than the one that caused
it.

### Gas that vanished at the liner, and a legend that fell off the window

Two things found by looking at it rather than by testing it.

The charge was drawn inside the cylinder and then simply ceased to exist at the
bore wall — nothing was ever seen to *leave*. The exhaust window and a little
of the stub beyond it now carry gas, which makes the blowdown pulse and the
short-circuit ribbon visibly go somewhere. Two details mattered: the duct is
excluded from [§5.4](concept.md#54-the-gas--the-beautiful-part-and-the-honest-caveat)'s renormalisation, because what is in it has already left
the cylinder and adding it back would count it twice; and it is normalised
against its own peak, because it holds about two per cent of what the cylinder
does and on a shared scale it was still invisible after being added.

That is still not the plume. [§6](concept.md#6-the-exhaust-plume--a-real-fluid-not-a-particle-trick) is what puts gas in the air outside the engine,
and it is M6.

And the key legend was stacked under the telemetry panel, which together are
taller than a default window — so the panel whose entire job is telling a
newcomer what the window responds to was the one falling off the bottom of it.
It is anchored to the right edge now.

### The head was thick because 8 mm looked about right

Every dimension in `params.lisp` earns its value from something. The head
thickness did not: it was 8 mm because a head is about that thick. The first
spark plug bolted into it put the electrode 4 mm *below* the crown at TDC —
inside the piston, at the one crank angle where the piston is closest.

Guessing a larger number replaced one arbitrary value with another, and buried
the electrode in the casting instead. The thickness is now computed from where
the electrode has to end up: crown at TDC, plus a fraction of the clearance
height, plus the plug's reach. The number that was being guessed was a
*consequence* all along, and the guess was standing where the derivation
belonged.

The general shape of this: a parameter that cannot be measured or cited is
usually not a parameter.

### A grain finer than the pixel it is drawn into

The procedural cast finish ran at 900 cycles per metre in object space, which
is about right for sand casting and completely wrong for a barrel forty pixels
wide on screen. Below one cycle per pixel it stopped being a texture and became
salt-and-pepper noise that crawled when the camera moved.

`fwidth` on the object-space position gives the size of a pixel's footprint in
the same units the grain is defined in, so the perturbation now fades to
nothing as the footprint approaches the grain period. This is mipmapping's
argument arriving at a shader that has no texture to mipmap.

### Rough metal that came out black

Metalness done by the book kills the diffuse term entirely, on the grounds that
a conductor absorbs everything that is not reflected. That is true of a
*polished* conductor. A sand-cast surface scatters between its own microfacets
several times before the light leaves, and each bounce sends it somewhere less
correlated with the specular lobe, so the surface has a diffuse-looking
component that single-scattering GGX does not model.

Without it the crankcase was nearly black wherever the specular lobe did not
point. Rough metals now keep a share of diffuse proportional to roughness — a
stand-in for multiple scattering, and honest about being one.

### Two frames that were byte-identical, which looked exactly like success

The ambient occlusion pass rendered, linked, ran, and produced frames that
matched the no-occlusion frames byte for byte. Nothing errored. Every test
passed, because every test was a test of the *scene*, and the scene was fine.

The depth prepass never received `u_viewproj`. With an all-zero matrix every
vertex went to the origin, nothing rasterised, the depth texture stayed at its
cleared 1.0, and the estimate correctly answered "nothing is occluding
anything" for every pixel on the screen. A pass that silently does nothing is
worse than one that crashes, and the thing that found it was forcing the
estimate to a constant zero to see whether the *sampling* worked, which
separated "is the texture read" from "is the texture right".

The test that now exists is not "AO looks correct" — that is not testable — but
**occlusion can only remove light**. Switching it on may darken any pixel and
must brighten none. That is a statement about what the quantity *is*, and it
happens to catch a large class of implementation errors, including the next
one.

### A halo, which is a shadow with its sign flipped

Taps that landed on the background were skipped, and the divisor stayed at the
full sample count. So a pixel near a silhouette — where several taps see empty
space — accumulated less occlusion than one in the middle of a flat face, came
out *brighter* than its surroundings, and wore a glowing outline.

Counting a background tap as an unoccluded sample rather than dropping it out
of the average is the fix. The bug is worth recording because the symptom is
attractive: a rim light is a real effect that a renderer might legitimately
want, so an outline glow does not read as an error the way a black frame does.
Only the invariant caught it.

### What a pair of samples knows that one does not

The first working version of the occlusion washed every flat surface a uniform
grey, and it took a moment to see why. On any face tilted away from the camera,
roughly half the neighbourhood is nearer than the centre — that is what a slope
*is*. A one-sided depth comparison cannot tell that from a crevice, so it reads
tilt as enclosure and darkens the whole face.

The published answer is to orient the sample hemisphere by the surface normal,
which means a G-buffer this scene did not otherwise need. Sampling in opposite
pairs gets there without one: on a plane the two sides cancel, since one is
nearer by exactly as much as the other is farther, and occlusion is only
counted where *both* sides come towards the camera. One extra texture fetch
buys what a normal buffer would have.

Eight fixed directions then streaked into visible spokes, because every pixel
on a surface samples the same eight angles and the pattern is coherent across
the whole surface. Rotating the set by one of four offsets on a 2×2 pixel grid
turns the spokes into a dither, and four bilinear taps when the main shader
reads the buffer average exactly those four rotations back out. No blur pass,
no second buffer — the dither and the filter were designed as one thing.

### A binary that dies before it reaches a line of your program

Everything up to here has been a library, and a library is loaded by somebody
who has already got SBCL working. A shipped binary is not, and the difference
turns out to be almost entirely about foreign libraries.

SBCL saves an image by writing out the memory of a running process. That memory
includes a list of every shared object the process opened, and on startup it
reopens each one **by the path it was opened with** — inside `REINIT`, before
the toplevel runs, before any hook of ours could have an opinion. The image
built here had recorded `/gnu/store/…-mesa-26.0.2/lib/libGL.so.1`, which no
user has.

The absolute paths are the obvious problem. The *soname* is the interesting
one. `libglfw.so.3` resolves through the loader, which sounds fine and is fine
right up until a machine has no GLFW — and then `cl-piston --version` dies in
`REINIT` with a backtrace about a shared object, having never reached a line of
cl-piston. Printing a version number should not require a window toolkit.

So the build closes all of them and the image reopens them by name on the
machine actually running. By name is also the only form that re-resolves
through the loader, which is what lets an AppImage's bundled copy win via
`LD_LIBRARY_PATH` — one mechanism doing two jobs. And a failure to reopen is
*recorded* rather than signalled, so `--version` and `--check` keep working on a
machine with no graphics at all, which is exactly the machine whose owner needs
them.

Verified rather than assumed: the bare binary on this box reports GLFW MISSING,
because there is no system GLFW here, and the same binary inside the AppImage
reports it ok. That difference is the whole mechanism, in two lines of output.

### The one thing no LD_LIBRARY_PATH can rescue

`make appimage` on this machine produces a file that runs here and nowhere
else, and it took a moment to see why, because everything about it looks right.

The ELF interpreter is named in the executable's header and the *kernel* reads
it, before the process exists. A binary built under a Guix profile names
`/gnu/store/…/ld-linux-x86-64.so.2`. There is no environment variable, no
`AppRun`, no packaging trick that can help: the machine either has that exact
path or the file does not start, and every Ubuntu desktop this is aimed at does
not.

It is an easy mistake and a silent one — the AppImage builds perfectly, and
fails on the first machine that is not this one. So the packaging script checks
it and says so loudly, via `ldd` rather than `readelf` because binutils is not
guaranteed to be installed and glibc's loader always is, and it prints its own
path.

### Two validators that wanted different filenames

A small one, recorded because the resolution is the sort of thing that looks
arbitrary six months later. `appstreamcli` rejects an AppStream metainfo file
whose filename and component id disagree. `appimagetool` looks for one named
after the `.desktop` file. Satisfying either broke the other.

Naming the `.desktop` file after the component id too — which is the modern
desktop convention anyway — makes all three agree. `Exec=` and `Icon=` stay the
short name, because those are what the user types and what the icon file is
called, and they are not the id.

### Shipping the sound to a platform that has neither backend

Windows has no PulseAudio and no ALSA, so the Windows package would have been a
silent build of a project whose stated premise is that the sound is the result
of a simulation. That is a gap large enough to misrepresent what the program
is, so waveOut went in — winmm, which is part of Windows and needs no bundling
and no installer.

waveOut rather than WASAPI, and the reason is proportion: WASAPI is a set of
COM interfaces, which through CFFI means hand-writing vtables, and what is
being played is one mono 16-bit stream at a fixed rate. That is the case the
older API handles without complaint.

The honest part is that it is **not verified on hardware** — there is no
Windows here. What made it worth writing anyway is that the failure mode most
likely to bite is also the one that *is* testable from Linux: both
`waveOutPrepareHeader` and `waveOutWrite` are handed `sizeof(WAVEHDR)` and both
reject a wrong one, and CFFI computes that size identically under the SysV and
Windows x86-64 ABIs because every field is naturally aligned in both. So
`WAVEFORMATEX` at 20 bytes and `WAVEHDR` at 48 are asserted here, and a field
added or reordered breaks a test on this machine rather than a release nobody
can debug.

The dispatch is a runtime `uiop:os-windows-p` test rather than a read-time
feature, for the same reason: code behind a reader conditional is never
compiled on the machine it is written on, and rots unseen.

### A cache that only breaks on the second run

Inherited from antsim, and worth restating because the *shape* of the bug is
the lesson. The CI step that installs Quicklisp was skipped on a cache hit. But
`ql:add-to-init-file` writes `~/.sbclrc`, and `~/.sbclrc` is not inside the
cached directory. So a cache miss installs Quicklisp and wires it up, and a
cache hit restores `~/quicklisp` while leaving SBCL with no idea it is there —
and every later step dies with "Package QL does not exist".

That failure cannot happen on the first run of a new cache key and is certain
on the second. A bug that is invisible exactly when you are looking at it, and
appears when you are not, is the worst shape available; antsim paid for this
one with a release build.

The fix is not a better condition. It is making the step idempotent and
unconditional, which demotes the cache to what it should always have been: an
optimisation for the download, and never something correctness depends on.

### The diagnostic was the bug

A Windows CI step could not find the systems, so the fix was to tell ASDF where
the checkout is. Along with it went what seemed like plain prudence: assert the
system is findable *before* asking Quicklisp for anything, so that the next
search-path problem would name itself instead of arriving as "system not found"
three lines into a backtrace.

The next run failed on that assertion, with a different error entirely:

```
Component "cffi" not found, required by #<SYSTEM "cl-piston-gl-preload">
```

`asdf:find-system` does not merely look for a file. It *loads* the `.asd`, and
`cl-piston.asd` declares `:defsystem-depends-on ("cl-piston-gl-preload")`,
which ASDF honours at read time — so the file cannot be read at all until
`cffi` is loadable. On a cold runner `cffi` is not on disk yet. Quicklisp
downloads a dist system when something asks for it *inside* `quickload`, and a
bare `find-system` is outside that extent. So the check intended to make
failures self-naming was the only thing failing, and it reported a missing
dependency for a problem that no longer existed.

`probe-file` answers the question actually being asked — is the checkout on the
search path — and reads nothing. The general lesson is narrower than "don't add
diagnostics": a probe must not be more powerful than the thing it is
guarding. `find-system` does strictly more work than `quickload` needed doing
first, and the extra work is where it broke.

It did not reproduce here, which is its own small lesson. Plain ASDF finds
`cffi` on this machine because the Guix profile puts it there, with or without
Quicklisp — so the local check that "the probe is harmless" was true locally and
meaningless. The CI backtrace was the evidence: the frame below the assertion
is the `.asd` being loaded, and the frame below that is the preload system
demanding `cffi`.

### Inheriting a style without inheriting its fix

Two of the three things that broke the Windows build were problems antsim had
already solved, and cl-piston had acquired the *shape* of both without the
remedy.

A `~` at the end of a line is a FORMAT directive whose meaning is the newline —
it swallows the newline and the indentation after it, which is how every
multi-line message here is written. There are thirty-three of them. Check the
file out with CRLF and the character after the `~` is a Return, the directive
stops existing, and the file does not compile. git's `core.autocrlf` defaults
to true on a Windows install. antsim paid for this with a release build and
answered it with a `.gitattributes`; this project copied the message style and
not the file.

Likewise the GL preload, which searched `/usr/lib` and friends on Windows and
then warned about a missing Linux driver on a machine that could not have one.
antsim guards both its functions with `#+windows nil`. There is nothing to
preload there: GL comes from `opengl32.dll` and everything past 1.1 through
`wglGetProcAddress`, so the process already has exactly one implementation and
the file has nothing to prevent.

Neither had been noticed, for the same reason: the Windows job had never got
far enough to compile a line of our own source. A build that fails early hides
everything behind the failure, and fixing one thing reveals the next rather
than finishing the job.

### The shortcut that was not second-order

[§6.1](concept.md#61-the-solver) specified a staggered MAC grid — each velocity component on the face it
crosses — and the first implementation put all three at the cell centre
instead. The reasoning was ordinary: collocated is simpler, three fields share
one texture and one index, and the difference between the two is second-order
in the cell size. Everyone's GPU smoke does it.

It is not second-order. It is structural, and it took measuring to see.

With velocity collocated, the natural divergence and the natural pressure
gradient are both central differences over 2h. Compose them and the operator
the projection actually applies is `(p[i+2] - 2p[i] + p[i-2]) / (2h)²` — a
Laplacian on a grid of every *other* cell, whose odd and even cells never
speak to each other. The Jacobi sweeps, meanwhile, solve the compact
six-neighbour Laplacian, because that is what everybody writes. Two different
equations. The pressure that comes out is a perfectly good solution to the
wrong one, and subtracting its gradient does not remove the divergence.

The signature was unmistakable once there was a number to look at: the
residual was the same after twenty sweeps and after five hundred. A solver
that is merely under-converged gets better when you iterate. One that is
converging to the answer to a different question does not.

And the whole time it looked like a plume. That is the part worth keeping:
there is no image of smoke that would have told me, because smoke is exactly
the thing whose correctness the eye cannot judge. The test that catches this
is not "does it look right" but "does the residual fall when you iterate",
which is a question about the solver rather than about the picture.

Staggered, the operators compose into the compact Laplacian by construction,
and forty sweeps cut the rms divergence by a factor of 82. The floor it
reaches after that is set by storing pressure in half floats, not by the
algorithm — which is a much better thing to be limited by.

### A field that was never initialised

Before any of that, the results were not merely wrong but *erratic* — the same
run gave different answers, and at 500 Jacobi iterations the entire velocity
field came back zero. That was a different bug wearing the same clothes.

The obstacle grid was allocated with `glTexStorage3D` and never written.
`glTexStorage3D` allocates without defining the contents, so `is_solid` was
reading whatever happened to be in that memory: random no-slip cells scattered
through the domain, different on every allocation. A fluid solver full of
invisible pebbles.

`fluid-reset` explicitly leaves the obstacle field alone, with a comment
saying that it is geometry rather than state — which is correct, and which is
exactly why nothing else was clearing it either. A justified exception in one
place and an assumption in another, and between them a field with no
initialiser at all.

### What the grid can and cannot see of a cooling fin

The acceptance criterion says the plume must wrap the cooling fins rather than
pass through them, and the arithmetic nearly makes that impossible: eight fins
2.2 mm thick at 7.9 mm pitch, against a cell 3.6 mm on a side. The grid cannot
resolve an individual fin, and resolving one costs 8 ms a frame instead of 3.

Point-sampling each cell centre — the usual thing — is the worst option
available here. It does not average the fin stack; it decides the whole stack
on which side of a fin each cell centre happens to land, so the answer is a
moiré pattern of the grid against the fin pitch, and it changes if the domain
moves by a millimetre.

Supersampling eight points per cell and thresholding at half gives something
defensible: the annulus is 28% metal by volume and comes out about 50%
blocked, in alternating bands. That is neither the smooth cylinder that
over-blocking would give nor the open air that under-blocking would, and it is
close to what a fin stack *is* aerodynamically at this scale, where the
boundary layers on a 5.7 mm gap block much of it anyway.

### The plume that was there and invisible

With everything working, the first rendered frame had no visible smoke. Not a
bug — a scale. The peak column optical depth was 0.106, which is a plume that
is present in the buffer and absent on the screen.

Two things were wrong and only one of them was the number. The extinction
needed to be about twenty times larger, because the plume is geometrically
thin: four centimetres through the thickest part, so an extinction that would
be reasonable for a room-sized cloud gives nothing here. But the colour was
wrong too. The shade tone was a dark blue-grey barely above the background,
and smoke is visible *because it scatters light towards you* — against a dark
scene it reads as a pale thing. A shade colour near the background is a plume
you have carefully computed and cannot see.

Both were found by printing the column density rather than by staring at the
frame, which is the same lesson as the divergence, one order of magnitude
further downstream.

### A plume that was rendered, tested, documented and not there

M6 was finished, merged, and reported as working. It was not: at the
resolution the live window runs at, the smoke density field was **exactly
zero**.

Not faint, not subtly wrong — zero, everywhere, always. And every one of the
things that should have caught it agreed the milestone was fine. The
projection tests passed. The obstacle tests passed. The coupling tests passed
— the exhaust jet really did produce 109 units of smoke at quarter throttle,
correctly, from the port flow. `THE-PLUME-IS-DRAWN` passed, having compared
two renders and found they differed. The gallery image showed a plume. The
acceptance criteria in the concept document were all met, and the one thing
nobody had is what the program does when you run it.

The cause is a grid lottery. The exhaust stub is voxelised solid *through*,
so the source disc — one cell deep, centred on the mouth plane — had half its
volume inside metal by construction, and that half is discarded by the
`is_solid` guard in the inject kernel. Whether the remaining half survived
depended on where the grid lines fell. `ENGINE-SOLID-FRACTION` supersamples
two points per axis, so a cell straddling the mouth scores exactly 0.5, and
`>=` sends the tie to solid. At cells-x 48 and 72 every cell the disc touched
came out solid; at 24, 40, 60, 84 and 96 half of them did not.

Every plume test ran at 24 or 40. `*FLUID-CELLS-X*` is 72.

That is the entry. Not the fix, which is obvious once stated — put the source
wholly on the open-air side of the mouth and make it two cells deep, so an
open cell is reached whatever the alignment — but the shape of the failure. A
test suite that pins its own resolution is testing a different program from
the one that ships, and it will do so silently and forever. The new test
sweeps 48, 60, 72, 84 and 96 and demands smoke at each, which is the check
that would have cost five minutes and saved the milestone.

### The pressure said open and the divergence said wall

With the source fixed, the plume piled against the downstream face of the
domain and stood there as a flat vertical slab — the one shape no plume has.

[§6.2](concept.md#62-boundaries-and-why-the-plume-curls-around-the-fins) says the domain edges are open. The Jacobi and projection kernels
implemented that faithfully: pressure outside the domain is zero, which is
the boundary condition for an outlet. The divergence kernel, twenty lines
above them, returned `0.0` for any face on the boundary — which is a wall.
Its own comment said the edge was open. The two kernels had been written to
different specifications and neither of them was wrong on its own.

What makes this worth an entry is that a sealed box is not merely an ugly
boundary condition, it is an unsatisfiable one. Incompressible flow in a
closed volume requires the net flux through its surface to be zero; a source
inside one makes that flux positive; the Poisson equation for the pressure
then has **no solution**, and the sweeps were grinding towards a residual
that did not exist. Opening the edge is what makes the problem well posed,
and the measurement agrees: at 400 sweeps the residual reduction went from
246× to 547×. A bug fix that improves convergence was a bug in the *problem*,
not in the solver.

### The boundary that painted itself across the grid

Then the plume held its shape for four seconds and dissolved. Peak density
fell from 33 to 0.12 while the total mass in the field went *up* — a field
turning into uniform haze.

Semi-Lagrangian advection traces backwards from each cell and reads the field
where the parcel came from. When that point lies outside the domain, the
kernel clamped it to the edge and read the boundary texel. That is a specific
and false claim: that whatever sits on the edge of the box is an infinite
reservoir of itself.

At small Courant numbers only a rim of cells can trace past the boundary and
the claim never matters. An exhaust jet does not offer small Courant numbers:
at 40 m/s of frame-averaged bulk velocity, a 4.8 mm cell and a 16.7 ms step,
the trace is over a hundred cells and most of the grid reaches the boundary.
Every one of those cells read the same handful of edge texels, and the plume
was not diffused away — it was *overwritten*.

Outside the box is still, clean, ambient air. Saying so is three lines, and
it is the difference between a plume that survives and one that becomes fog.
The general lesson is that a clamp is never neutral: it is an extrapolation,
and it deserves to be chosen rather than inherited from the texture sampler's
default.

### Half the frames had no exhaust in them

The last of them is not a bug in the fluid at all. [§6.3](concept.md#63-the-coupling--where-the-honesty-is)'s whole claim is that
the source is the engine rather than a timer, and the acceptance criterion is
that the plume pulses once per revolution. It was being sampled once per
frame.

A revolution at 7000 rpm is 8.6 ms. A frame at 60 Hz is 16.7 ms. So a frame
spans about two power strokes, and reading `EXHAUST-JET` at the end of it
lands wherever it happens to land: measured over forty frames, **nineteen saw
no exhaust whatsoever**, and the ones that caught a blowdown injected 212 m/s
and held it for the entire frame. The mean over many frames was right —
19.14 m/s point-sampled against 18.96 accumulated — which is exactly what
makes this kind of error survive review. It is an unbiased estimator of a
quantity that no single frame is allowed to get wrong.

`RUN-ENGINE!` already chooses substeps small enough to resolve the pressure
rise at TDC, and already exposes them through `:ON-STEP`, which [§7.4](concept.md#74-sample-rate--the-coupling-nobody-expects)'s sound
uses for the same reason. Accumulating the exhaust flux over those substeps
and handing the fluid the frame's *average* costs nothing and fixes it: zero
silent frames at 7000 rpm.

The half of this that needed a separate test is that the fix must not be a
low-pass filter. An accumulator that returned the long-run average would pass
every check above and quietly destroy the pulse the section exists to
produce. At 1200 rpm, where a frame is a third of a revolution and the port
genuinely is shut for most frames, 18 of 40 frames still come out quiet. That
is the pulse surviving, and it is asserted separately.

### What all four had in common

A missing source renders as a clear day. A sealed box renders as a wall of
smoke. An overwritten field renders as haze. An aliased source renders as a
jet. Every one of these failures produces a picture that a person looking at
the screen would accept, and three of the four were *more* plausible-looking
than some of the correct intermediate states.

Not one was found by looking at a frame. They were found by printing peak
density against resolution, residual against sweep count, and
frames-with-no-exhaust against rpm. The collocated-grid entry above says the
same thing about the solver; this says it about everything downstream of it.
Smoke is the part of this program whose correctness the eye is least equipped
to judge, and it is the part that looks most convincing when wrong.

### The less it burned, the more it smoked

Reported from the window, which is where this one had to come from: smoke
coming out of the pipe with the engine not running and nothing burning.

The smoke rate was `gain × ṁ × (unburned-fraction + oil)`, and the unburned
fraction is `1 − burned-fraction`. A cylinder full of the plain air the engine
starts with contains no combustion products at all, so it scores **1.0 — the
maximum**. Measured: motored with the spark cut, peak smoke 1087; pumping
plain air with the throttle shut, 371; running properly, 246. The model was
monotonic in the wrong direction, all the way down to an engine that had
never fired being the smokiest thing in the program.

The correction that mattered came from the user and is sharper than the bug
report: *a bad burn is smokier, but no burn makes no new smoke.* Those are
two different questions and one number was answering both. How dirty the
exhaust is, is composition — and the unburned fraction is right about that,
which is why it stays. Whether there is any smoke at all is a different
matter entirely, and the physics is that visible two-stroke haze is **oil
that has been cooked**. Raw mixture pumped through a cold engine leaves as
vapour: you can smell it and you cannot see it.

So the smoke gained a second factor, from the charge the last cycle's fire
actually converted — saturated at one for any real burn, zero for a motored
engine. Motored and air-only both went to exactly zero and a running engine
was left alone.

Two details were worth more than they looked. `BURN-MASS` is set at the spark
and holds its value until the next one, so reading it directly would let an
engine that fired once go on claiming that burn for as long as it coasted; it
is latched per cycle instead, and the misfire branches now clear it — they
previously left the last successful ignition's mass sitting there, which
nothing read, until something did. And the running engine's peak fell from
246 to 157 when the gate went in, which looked like collateral damage and was
not: the old 246 was the *startup air* scoring maximum smoke before the
engine had ever fired. The true running peak had always been 157.

The general shape is the same as the plume bugs above. A quantity that is
correct across the range you look at can be badly wrong at a limit you never
visit — and "the engine is not running" is a limit every user visits within
ten seconds of opening the window.

### A slider is two things that must not disagree

The throttle moved in ninths, which is the right size for choosing a working
point and far too coarse for finding the edge of one: an idle that holds and
an idle that dies are less than a ninth apart. So [§8.2](concept.md#82-the-controls)'s slider arrived
early, along with arrow keys worth a percent a press.

The only thing here worth recording is structural. A slider is a *picture*
and a *hit box*, and they are the same rectangle. Written as coordinates in
two files — the HUD drawing it at one place, the mouse handler testing
another — it stays looking exactly right while responding to clicks an inch
away, and no test and no crash reports it. So the rectangle comes from one
function that both call, and there is a round-trip test at four window sizes
asserting that pointing at the place a given throttle is drawn returns that
throttle.

That is the same rule as the mesh being generated from the engine parameters,
applied to the interface: the thing you see and the thing that responds have
to come from one description, or they will eventually disagree and the
disagreement will be invisible.

The other trap is real and was avoided rather than discovered: GLFW reports
the cursor in window coordinates and the HUD is laid out in framebuffer
pixels. On an ordinary display those are the same number, so a hit test
written against the raw cursor works perfectly on the machine it was written
on and misses by the scale factor on every HiDPI screen.

### The column that was pinned to the head

Reported from the window: the gas not expanding as the piston descends,
staying in the bounds it had when it was compressed. On screen, a slab of
hot charge hanging under the head with clear air beneath it.

The charge field does follow the piston, and the follow term was written
correctly — the gas is carried down at the crown's speed scaled by the
distance from the head, which is what a column pinned at one end and dragged
at the other does. It was written as a *velocity*, and that is where it fell
apart. The advection limits its trace-back to one cell per call, deliberately,
so that the scavenge loop does not turn to mush; and the field is stepped once
per **frame**, which at 60 Hz and 7000 rpm covers about two revolutions. The
piston sweeps the bore twice while the gas is permitted to move one cell.
Measured at mid-expansion the gas stopped 22.6 mm above the crown with 64% of
the cylinder empty below it.

The fix is not a smaller step, it is a different kind of operation. The gas
between crown and head occupies a column whose length the crank sets, so each
cell can simply ask where its gas was when the column had its previous length.
That is exact for any step size and costs one pass. The gap fell to 0.9 mm —
half a cell, which is as close as a cell-centred field can put it — and, more
to the point, the answer became *identical* at one step per frame and at
sixty-four.

`LAST-CROWN` had been in the struct since M4 with the docstring "where the
piston was last step, so the field can be told to follow it". It was written
every step and read by nothing. The remap is what it was for; it had simply
never been implemented, and a velocity that could not keep up had been put
there instead.

The user's own diagnosis — "too fast movements for our framerate", and
"pausing should show a correct image and not a clipped one" — was the right
one, and the second half is the better statement of the requirement. A picture
that depends on the rate it was drawn at is showing something the model did
not say, and freezing it freezes the discrepancy. So the test asserts
step-size *independence* rather than a tolerance on the gap. A remap has that
property by construction; a velocity fighting a limiter cannot have it at all.

### Three ways to make a plume depend on the clock

The plume was reported missing below about a quarter speed, and then, once it
was there, puffing on a rhythm of its own rather than when the port opened.
Three separate faults, and they are worth keeping together because they are
three different ways of confusing a *rate* with an *amount*.

**The decay was per frame.** `*FLUID-DISSIPATION*` was documented as "per-step
survival". Everything else in the solver — advection, buoyancy, confinement,
injection — scales with the step, as a rate must. Slowing the simulation down
therefore shrank what went in without shrinking what came out. Expressed per
second it agrees with itself again: 0.835 per second is 0.997 per frame at
60 Hz, so nothing at 1× changed.

**The smoke was injected as an amount per step.** This one was much larger,
and it hid behind the first. The mouth cell gained `dt × rate`, and the
advection then copied that value into however many cells downstream the flow
reached in the same `dt` — so what the domain ended up holding scaled with the
step. From an identical amount of exhaust, the field held **twenty-five times
more smoke** at a sixtieth of a second than at a thousandth. There is no step
size at which that is right.

What the gas leaving a pipe actually carries is a soot *loading*: so much
smoke per unit of gas, which does not depend on how long anyone looks at it.
Imposed as a concentration — exactly as the temperature beside it already was
— the amount delivered comes out of the jet's own volume flow, which is where
it belongs, and the picture stops depending on the step. Across 1× down to
0.05× the peak density went from a ratio of 190 to a ratio under 2.

**The step was on the wrong clock.** Fixing the first two bought a plume that
existed at every speed and pulsed on a fixed interval of simulated time. In
slow motion that interval lands every few frames wherever the crank happens to
be, so the exhaust appeared to leave at the wrong piston position — which is
precisely what was reported. The air now takes steps short against a
*revolution* rather than against a second, so a step is a fraction of the
exhaust event rather than a smear of several.

At 1× that cannot be honoured — a frame at 4000 rpm covers more than one
revolution, and eleven fluid steps a frame is not affordable — and it costs
nothing worth having, because at 1× a frame spans a whole exhaust event and
there are no individual puffs on the screen to see. Slow it down to look, and
the budget appears exactly when the detail becomes visible.

The through-line, again: every one of these produced a plausible plume. A
per-frame decay looks like a thin day, a per-step amount looks like a thick
one, and a source on the wrong clock looks like an engine with a slightly
erratic exhaust. None was visible as *wrong* without asking the question that
matters, which is whether the same simulated seconds give the same picture.

### A gigabyte a second of garbage, from two arithmetic functions

[§4.4](concept.md#44-state-and-why-it-is-small) says the integrator does not cons. It was consing **16 MB a frame** —
about a gigabyte a second at 60 Hz — and the profiler is the only reason
anybody found out.

The wall-clock breakdown said the engine was 56% of a frame and the plume 28%,
which is roughly what anyone would have guessed. The interesting number was
somewhere else: allocation per frame, 16.2 MB, against a documented claim of
none. Per substep that is 9.8 KB, and at [§7.4](concept.md#74-sample-rate--the-coupling-nobody-expects)'s 96 kHz floor there are about
sixteen hundred substeps in a frame.

The cause is one of SBCL's genuinely invisible traps. `(sqrt x)` on a
double-float derives the type `(or double-float (complex double-float))`,
because a negative argument really would give a complex result — and the same
for `(expt x y)`. That union then propagates into every expression built on
the result: the arithmetic downstream goes generic, and each intermediate
double is boxed on the heap. One `sqrt` in `%ROOT` — √(l² − r²sin²θ), which
the crank-slider evaluates constantly — was enough to box the whole of
`PIN-HEIGHT`.

None of these radicands or bases can be negative. They are pressure ratios,
absolute temperatures, areas, masses, and a rod longer than its crank throw.
Saying so — `(the (double-float 0.0d0) …)` at four `sqrt` sites, and a `POWD`
helper for the nine `expt` calls in [§3.5](concept.md#35-ignition-and-combustion), [§3.6](concept.md#36-heat-transfer--woschni) and [§3.7](concept.md#37-flow-through-the-ports--one-function-no-special-cases) — took the numbers
from:

|  | before | after |
|---|---|---|
| allocation per frame | 16.2 MB | 12.3 MB |
| `%DERIVATIVE` | 1840 B | 1344 B |
| `PIN-HEIGHT` | boxed | **0 B** |
| engine, per frame | 6.61 ms | 6.00 ms |
| whole frame | 11.92 ms | 11.04 ms |

Seven per cent of a frame, and a quarter of the garbage, for declarations that
change no arithmetic whatsoever. That last part was checked rather than
assumed: twenty thousand steps at `:fine` produce a state that is *identical
to the last printed digit* before and after, which is the only acceptable
result for a change that claims to be about compilation.

Two things worth keeping from this. The first is that a wall-clock profile
would never have found it — the time was spread thinly across every arithmetic
operation in the engine, and no single function stood out. It took asking a
different question: not "where is the time" but "why is there any garbage at
all in a loop documented as allocation-free".

The second is what the profile said about the rest. Sound is the single
largest cost in the program: the 96 kHz step floor takes the engine from
3.5 ms a frame to 6.6. That is not an oversight to be fixed — [§7.4](concept.md#74-sample-rate--the-coupling-nobody-expects) explains
that stepping at 48 kHz folds port-opening transients down into a whistle that
tracks engine speed and *sounds like an engine*, which is the dangerous kind
of wrong — but it is worth knowing that half the simulation budget is spent
on being audible, and that `make profile SOUND=0` shows what the picture alone
would cost.
