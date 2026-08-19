# Shipping

How a release of cl-piston is built, what is in it, and why it is in it.

Two artefacts, one tag:

| | |
|---|---|
| **Linux** | `cl-piston-<version>-x86_64.AppImage` |
| **Windows** | `cl-piston-<version>-windows-x86_64.zip` |

Neither needs SBCL, Quicklisp, or a checkout. Both open the live window of
§8 and make the sound of §7.

---

## Making a release

The version in `cl-piston.asd` is the single source of truth. Everything
else reads it: the build script stamps it into the binary, both packaging
scripts name their output from it, and both release workflows refuse a tag
that disagrees with it.

```sh
# 1. bump :version in cl-piston.asd, and commit it
# 2. tag
git tag -a v1.0.0 -m 'cl-piston 1.0.0'
# 3. the canonical remote first — it builds and checks the Linux packaging
git push origin v1.0.0
# 4. then the release mirror, which is what publishes
git push github v1.0.0
```

Step 4 builds both platforms and creates a GitHub Release with the two
artefacts and a `SHA256SUMS` beside them. A tag with a suffix —
`v1.0.0-rc1` — is published as a prerelease.

Nothing about this fires on an ordinary push. A release is a deliberate
act, and there is no useful sense in which every commit on `main` is one.

To test a change to the release machinery *without* spending a tag, run
the GitHub workflow by hand (`workflow_dispatch`). It builds both
artefacts, stamps them `<version>+<sha>` so they cannot be mistaken for
the release, and publishes nothing.

### Why two remotes, and only one publisher

Day-to-day work lands on the self-hosted instance; the GitHub repository is
a mirror pushed by hand. Both have a `release` workflow, and they do
different jobs:

- The **mirror** builds both platforms and publishes. It is the only thing
  that publishes.
- The **canonical remote** builds the AppImage and proves it starts, and
  publishes nothing.

The reason is not that Forgejo cannot host a release — it can. It is that
two release pipelines produce two AppImages, and two AppImages built on
two base images have two different glibc floors, so "the 1.0.0 Linux
build" would name two files that are not the same file and only one of
which runs on Ubuntu 22.04. One publisher, one artefact.

What the canonical side is *for* is finding a broken packaging change
before a tag is spent on it, since that is the remote every commit
actually reaches.

---

## What is in the packages, and what is not

The interesting decisions are all about the boundary between what we ship
and what the user's machine provides.

**OpenGL is never bundled, on either platform.** It belongs to the
graphics driver, it has to match the kernel module actually loaded, and
putting a second GL implementation into the process is precisely the
failure `src/render/preload.lisp` exists to prevent — concept.md §5.8. On
Linux the driver's `libGL`/`libEGL` come from the system; on Windows,
`opengl32.dll` is a system library and everything past GL 1.1 is fetched
through `wglGetProcAddress` against the live context.

**GLFW is bundled, on both.** It is not installed by default on a stock
Ubuntu desktop and Windows has no package manager to lean on, and "install
libglfw3 first" is not a way to hand somebody an engine to look at.

**The audio libraries are not bundled, and are not in GLFW's category.**
`libpulse-simple` and `libasound` are clients of a daemon that is already
running on the user's machine, and shipping a client is a good way to meet
a protocol version we were not built for. They are found by absolute path
at the moment a sink is wanted (§7.5), and their absence costs the sound
and nothing else. On Windows the equivalent is `winmm.dll`, which is part
of the operating system — so there is nothing to bundle there either.

**glibc is not bundled and cannot be.** It is forward-compatible and not
backward-compatible: a binary runs on a newer glibc than it was built
against, never on an older one. So the release AppImage is built in an
`ubuntu:22.04` container — a container rather than a runner label, so the
pin does not expire the day GitHub retires an image — and therefore runs
on 22.04 and everything after it. Building on 24.04 would silently drop
22.04, and nothing would notice until a user did.

**There is no data directory, on either platform.** This is the one place
cl-piston's packaging is simpler than antsim's, where the design came
from. antsim ships a directory of scenario files and therefore needs a
search path with three answers and an environment override. cl-piston
generates its engine from `src/engine/params.lisp` and its meshes from the
engine, so the package is the executable and its one library, and there is
no search path to get wrong.

### Linux, the AppImage

```
AppRun                                     LD_LIBRARY_PATH, then exec
usr/bin/cl-piston                          the saved SBCL image
usr/lib/libglfw.so.3                       the only bundled library
usr/share/metainfo/…cl-piston.appdata.xml  what a software centre reads
usr/share/cl-piston/README.md
io.github.bonkzwonil.cl-piston.desktop, cl-piston.png
```

`AppRun` does exactly two things, and the second is the whole reason an
AppImage is the Linux format here rather than a bare binary in a tarball:
it puts `usr/lib` first on the loader path so the bundled GLFW wins, and it
leaves the driver's directories alone so libGL does not.

The three filenames carrying the full reverse-DNS id are not decoration.
`appstreamcli` rejects a metainfo file whose name and component id
disagree; `appimagetool` looks for one named after the `.desktop` file. So
the desktop file carries the id too, and all three agree. `Exec=` and
`Icon=` stay the short name, because those are what the user types and
what the icon file is called.

### Windows, the zip

```
cl-piston.exe        the saved SBCL image, runtime and all
glfw3.dll            lib-static-ucrt, so no VC++ redistributable is needed
README.md
README-windows.txt   what to run, and what to check if it will not start
```

A zip and not an installer, deliberately. An installer for a program that
is one executable and one DLL buys the user a Start Menu entry and costs
them a trust prompt about an unsigned binary from an unknown publisher —
a worse first impression than unpacking a folder.

Windows must be *built* on Windows. SBCL saves an image by writing out the
memory of a running process with the runtime glued to the front, so there
is no cross-compilation to be had.

---

## What a saved image has to be told

This is the part that has nothing to do with either package format and
breaks every time it is forgotten.

SBCL records every shared object it has opened and reopens each one on
startup, **by the path it was opened with**, inside `REINIT` — before the
toplevel runs and before any hook of ours could have an opinion. Measured
on a build machine here, the image had recorded:

```
libglfw.so.3
/gnu/store/…-mesa-26.0.2/lib/libGL.so.1
/gnu/store/…-profile/lib/libEGL.so.1
```

The absolute two are obviously wrong to ship: a user has no `/gnu/store`,
an Ubuntu path is wrong on Fedora, and even here the build profile is
garbage-collected eventually. The soname is subtler and is the one that
actually bites: it resolves through the loader, which is fine right up
until a machine has no GLFW, and then `cl-piston --version` dies in
`REINIT` with a backtrace about a shared object, having never reached a
line of cl-piston. Printing a version number should not require a window
toolkit.

So `scripts/build-binary.lisp` closes all of them before saving, and
`image-restart-init` opens them again **by name** on the machine that is
actually running. By name is also the only form that re-resolves through
the loader, which is what lets the AppImage's bundled copy win via
`LD_LIBRARY_PATH`. A failure to reopen is *recorded* rather than signalled,
so `--version` and `--check` keep working and only the window says why it
cannot open.

The audio libraries are not in that list, because §7.5 opens them lazily
and a build that never made a sound never opened one. `image-restart-init`
clears the flags that remember the search anyway — "never" is a property of
the current build script, not a property of the design.

---

## The heap is frozen at build time

`:save-runtime-options t` means the user's argv reaches the program whole,
instead of the runtime eating `--dynamic-space-size` out of the middle of
it. The cost is that the heap size is fixed at build time, forever. The
release workflow builds with 4096 MB — of *reserved address space*, not
memory; this engine runs in a small fraction of it — rather than the
Makefile's development default, which has no business being what a user's
process reserves.

---

## Testing it

```sh
make test-app        # argv, usage, exit codes — no window, no GPU
make binary          # out/cl-piston
make appimage        # dist/cl-piston-<version>-x86_64.AppImage
```

`make appimage` on a developer machine produces something that runs *here*
and very likely nowhere else, and the script says so: it checks the ELF
interpreter and warns when it is not a standard path. That check exists
because the kernel reads the interpreter out of the header before the
process exists, so no `LD_LIBRARY_PATH` can rescue it — a Guix-built binary
names a `/gnu/store` loader and will not start on any machine without that
exact directory. Release builds come from CI.

The smoke test both workflows run is `--version`, `--check` and `--help`,
against the *packaged* artefact. It cannot open a window — there is no
display on a runner — and that is exactly why `--check` is the right
subcommand: it exercises startup, the foreign-library reopen and the AppDir
search path, which are the parts that break when an image changes machines,
and it reports what it found rather than opening anything.

The command-line suite runs *before* the packaging in both workflows, and
that ordering is deliberate. A smoke test proves the binary starts; it says
nothing about what `--throttle banana` does, and `--throttle banana` is the
kind of thing a user types.

### What is not tested anywhere

**The Windows audio path.** `src/audio/backend.lisp`'s waveOut backend is
written and unverified on hardware: there is no Windows here. What *is*
checked, from Linux, is the foreign struct layout — `waveOutPrepareHeader`
and `waveOutWrite` are both handed `sizeof(WAVEHDR)` and both reject a
wrong one, and CFFI computes these sizes identically under the SysV and
Windows x86-64 ABIs because every field is naturally aligned in both. The
Windows job's `--check` step reports which backend answered, which is the
only signal available short of somebody running it.

**The window itself, on either platform.** No CI runner has a display. The
renderer is checked against Mesa's software rasteriser in `tests.yml`,
which is a real GL 4.5 core implementation and is a genuine result about
the shaders — but it is not a statement that a window opens on anyone's
desktop.
