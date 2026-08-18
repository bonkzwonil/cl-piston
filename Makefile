# HEAP is overridable so a smaller machine can still build:
#   make test HEAP=3072
HEAP ?= 4096
SBCL := sbcl --dynamic-space-size $(HEAP) --noinform --disable-debugger

# GPU work needs the driver from a guix shell.  If a render comes back
# black, verify with `nvidia-smi` *inside* this shell before suspecting
# the renderer — see src/render/preload.lisp and docs/concept.md §5.8.
GPU := guix shell nvda@580 --

# Software rendering, for machines with no GPU.  Mesa's llvmpipe gives a
# real 4.5 core context, so the render suite runs in full rather than
# skipping.  It is slow, which does not matter for a handful of small
# frames.
#
# The preload searches $GUIX_ENVIRONMENT/lib first, so entering a mesa
# profile is by itself enough to win over an NVIDIA system profile;
# LIBGL_ALWAYS_SOFTWARE then keeps Mesa off any hardware path.
MESA := guix shell mesa -- env LIBGL_ALWAYS_SOFTWARE=1

# Audio needs no wrapper on this box: libpulse-simple.so.0 is in the
# system profile.  If that ever stops being true, the recipe is the same
# trap as the GL one — LD_LIBRARY_PATH must be set *inside* the shell,
# because $GUIX_ENVIRONMENT does not exist until it has been entered:
#   guix shell pulseaudio -- sh -c 'LD_LIBRARY_PATH=$$GUIX_ENVIRONMENT/lib ...'

SMOKE_PNG ?= out/m0-smoke.png
TONE_WAV  ?= out/m0-tone.wav

# Make the systems findable without symlinking into
# ~/quicklisp/local-projects: a checkout anywhere builds with no setup.
# The trailing ':' tells ASDF to append its default configuration, so
# Quicklisp's own dists still resolve.
export CL_SOURCE_REGISTRY := $(CURDIR):

.PHONY: all test test-audio test-render test-render-mesa test-render-ci \
        test-render-bare test-all smoke smoke-mesa tone sound-gallery \
        repl clean

all: test

## test — the core suite: util and the maths of §4.2.  No GPU, no sound.
test:
	$(SBCL) --non-interactive \
	  --eval '(ql:quickload :cl-piston/test :silent t)' \
	  --eval '(uiop:quit (if (fiveam:run! (quote cl-piston/test::cl-piston)) 0 1))'

## test-audio — WAV round trip and spectra (§7.7).  Renders sound to
## files and measures them; no sound card is opened, so this runs in CI.
test-audio:
	$(SBCL) --non-interactive \
	  --eval '(ql:quickload :cl-piston/audio-test :silent t)' \
	  --eval '(uiop:quit (if (fiveam:run! (quote cl-piston/audio-test::audio)) 0 1))'

## test-render — renderer suite under the GPU shell.  This is the one
## that actually verifies rendering on the hardware.
test-render:
	$(GPU) $(SBCL) --non-interactive \
	  --eval '(ql:quickload :cl-piston/render-test :silent t)' \
	  --eval '(uiop:quit (if (fiveam:run! (quote cl-piston/render-test::render)) 0 1))'

## test-render-mesa — the same suite in software on llvmpipe.  Needs no
## GPU and skips nothing, so this is what a test environment should run.
test-render-mesa:
	$(MESA) $(SBCL) --non-interactive \
	  --eval '(ql:quickload :cl-piston/render-test :silent t)' \
	  --eval '(uiop:quit (if (fiveam:run! (quote cl-piston/render-test::render)) 0 1))'

## test-render-ci — the software path *inside a container*, where Mesa is
## installed by the image's package manager and there is no guix at all.
## Deliberately not an alias for test-render-mesa: that target wraps itself
## in `guix shell`, which does not exist on a CI runner, so the alias would
## fail before it ever reached a shader.
##
## CL_PISTON_REQUIRE_GL turns "no GL context" from a skip into a failure.
## Without it a container missing its Mesa EGL driver produces a green run
## that verified no rendering whatsoever — and a suite that silently skips
## its GL tests is worse than one that is slow.
##
## EGL_PLATFORM=surfaceless is what lets eglGetDisplay succeed with no
## display server of any kind; GALLIUM_DRIVER pins llvmpipe so the result
## does not depend on what else the image happens to ship.
test-render-ci:
	env LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless \
	    GALLIUM_DRIVER=llvmpipe CL_PISTON_REQUIRE_GL=1 \
	  $(SBCL) --non-interactive \
	  --eval '(ql:quickload :cl-piston/render-test :silent t)' \
	  --eval '(uiop:quit (if (fiveam:run! (quote cl-piston/render-test::render)) 0 1))'

## test-render-bare — no wrapper at all: whatever GL the host happens to
## have.  GL tests SKIP if it has none, so a green run here proves only
## the PNG writer and the crank-slider.  The suite prints the backend it
## used; read that line before reading the result.
test-render-bare:
	$(SBCL) --non-interactive \
	  --eval '(ql:quickload :cl-piston/render-test :silent t)' \
	  --eval '(uiop:quit (if (fiveam:run! (quote cl-piston/render-test::render)) 0 1))'

## test-all — everything that does not need a human: core, audio, and
## the renderer in software.
test-all: test test-audio test-render-mesa

## smoke — M0's graphics half end to end: headless context, a real drawn
## frame, PNG on disk.
smoke:
	$(GPU) $(SBCL) --non-interactive \
	  --eval '(ql:quickload :cl-piston/render :silent t)' \
	  --eval '(pist:m0-smoke :path #p"$(SMOKE_PNG)")'

## smoke-mesa — the same frame in software, for comparing the two stacks.
smoke-mesa:
	$(MESA) $(SBCL) --non-interactive \
	  --eval '(ql:quickload :cl-piston/render :silent t)' \
	  --eval '(pist:m0-smoke :path #p"out/m0-smoke-mesa.png")'

## tone — M0's audio half end to end: synthesise, write a WAV, and play
## it.  **This one makes a noise**, which is the point: it is the only
## target that needs a human, and everything else about the audio path is
## checked by `make test-audio` against files.
tone:
	$(SBCL) --non-interactive \
	  --eval '(ql:quickload :cl-piston/audio :silent t)' \
	  --eval '(pist:m0-tone :path #p"$(TONE_WAV)")'

## sound-gallery — write the audio files without playing anything, the
## way `make gallery` will write images.  At M0 that is one tone; from M5
## it is the engine at a range of speeds and throttle openings (§7.7).
sound-gallery:
	$(SBCL) --non-interactive \
	  --eval '(ql:quickload :cl-piston/audio :silent t)' \
	  --eval '(pist:m0-tone :path #p"$(TONE_WAV)" :play nil)'

repl:
	sbcl --dynamic-space-size $(HEAP) \
	  --eval '(ql:quickload :cl-piston/render)' \
	  --eval '(ql:quickload :cl-piston/audio)' \
	  --eval '(in-package :cl-piston)'

clean:
	find . -name '*.fasl' -delete
	rm -rf out
