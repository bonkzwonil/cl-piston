;;;; cl-piston.asd
;;;;
;;;; Six systems, and the split is docs/concept.md §4.1's: the numeric
;;;; core has no dependencies at all, so the engine can be built and
;;;; tested on a machine with no GPU, no graphics stack and no sound
;;;; server.  Only cl-piston/render knows that OpenGL exists, and only
;;;; cl-piston/audio knows that PulseAudio does.

;;; Make our own directory findable before anything below needs it.
;;;
;;; cl-piston/render and cl-piston/live pull in cl-piston-gl-preload with
;;; :defsystem-depends-on, and that is resolved while *this file is being
;;; read*, by searching ASDF's registry.  Whether this directory is in that
;;; registry depends entirely on who is doing the reading, and there is one
;;; important reader for whom it is not: a Quicklisp distribution's metadata
;;; collector loads every .asd it finds inside a freshly built Quicklisp,
;;; whose registry knows nothing about the checkout it is standing in.
;;; There the lookup misses, falls through to ql:quickload — which only
;;; searches distributions — and dies with
;;;
;;;     System "cl-piston-gl-preload" not found
;;;
;;; on a system that was sitting in the same directory the whole time.  The
;;; check fails, and the project is disabled for a reason that has nothing
;;; to do with the code.
;;;
;;; *LOAD-TRUENAME* is where this file actually is, so registering it costs
;;; nothing and makes the pair work however the file is reached.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (pushnew (uiop:pathname-directory-pathname
            (or *load-truename* *compile-file-truename*
                *default-pathname-defaults*))
           asdf:*central-registry*
           :test #'equal))

(defsystem "cl-piston"
  :description "A two-stroke piston engine, simulated — numeric core."
  :license "GPL-3.0-or-later"
  :author "Mathias Menzel-Nielsen"
  ;; The single source of truth for the version.  The build script stamps
  ;; it into the binary, both packaging scripts name their output from it,
  ;; and both release workflows refuse a tag that disagrees with it — so
  ;; this line is the one place it is written down.  See docs/shipping.md.
  ;;
  ;; 0.8.2: three things you could see from the outside.  The window says
  ;; KICKSTART WITH UP-KEY until the up arrow is first pressed, because
  ;; nothing about a dead engine suggested which key woke it.  The exhaust
  ;; stub has a bore again — the flange was built without :cap nil, so the
  ;; engine's one opening to the outside was a disc of solid metal.  And
  ;; the section plane is bounded by the engine, so `,` and `.` can no
  ;; longer walk the cut, and §5.4's gas painted on it, off into the dark.
  ;; Nothing about the simulation changed — M0-M6 and M4.1 as in 0.8.0,
  ;; and M7's instruments are still next.
  :version "0.8.2"
  :depends-on ()                        ; the core stays dependency-free
  :serial t
  :pathname "src"
  :components
  ((:file "package")
   (:file "util")
   ;; The vector maths is core rather than render, because the geometry
   ;; the *engine* owns — where a port window is, where the crankpin is —
   ;; is expressed in it long before anything is drawn (§4.2).
   (:file "math/vec")
   (:file "math/mat")
   ;; The engine proper.  Order is forced and worth stating: params owns
   ;; the numbers, geom turns them into positions, areas and volumes, and
   ;; cycle integrates.  Nothing earlier may refer to anything later.
   (:file "engine/params")
   (:file "engine/geom")
   (:file "engine/gas")
   (:file "engine/ignition")
   (:file "engine/scavenge")
   (:file "engine/cycle"))
  :in-order-to ((test-op (test-op "cl-piston/test"))))

(defsystem "cl-piston/render"
  :description "Headless GL 4.5 via EGL, offscreen targets, PNG capture."
  :license "GPL-3.0-or-later"
  ;; cl-piston-gl-preload lives in its own .asd and is pulled in here, not
  ;; in :depends-on, because it must load *before* cl-opengl — see
  ;; src/render/preload.lisp.
  :defsystem-depends-on ("cl-piston-gl-preload")
  :depends-on ("cl-piston" "cffi" "cl-opengl")
  :serial t
  :pathname "src/render"
  :components ((:file "png")
               (:file "egl")
               (:file "offscreen")
               ;; §5.2 — the engine as geometry, generated from
               ;; engine/params and from nothing else.
               (:file "mesh")
               (:file "camera")
               (:file "shaders")
               (:file "ao")
               (:file "scene")
               ;; The flat section on the front of the README (§5.1).
               (:file "obstacle")
               (:file "fluid-glsl")
               (:file "fluid")
               (:file "charge")
               (:file "hud")
               (:file "poster"))
  :in-order-to ((test-op (test-op "cl-piston/render-test"))))

(defsystem "cl-piston/audio"
  :description "WAV capture, and playback through PulseAudio or ALSA (§7.5)."
  :license "GPL-3.0-or-later"
  ;; Its own system for the same reason /render is: a headless run must be
  ;; able to produce and check sound with no server anywhere, and the core
  ;; must not acquire a foreign dependency for the sake of it.
  ;; sb-thread for the writer of §7.6: the simulation must never block on
  ;; the sound card, and the sound card must never wait on the simulation.
  :depends-on ("cl-piston" "cffi")
  :serial t
  :pathname "src/audio"
  :components ((:file "wav")
               (:file "backend")
               ;; §7.3 the structure, §7.1 what shakes it.  The M0
               ;; placeholder tone is gone, as §9 said it would be.
               (:file "body")
               (:file "source")
               (:file "analysis"))
  :in-order-to ((test-op (test-op "cl-piston/audio-test"))))

(defsystem "cl-piston/live"
  :description "Interactive window: GLFW, orbit camera, the section plane (§8)."
  :license "GPL-3.0-or-later"
  ;; The same preload as the headless path, and for the same reason: the
  ;; window's GL and the process's GL have to be one implementation (§5.8).
  :defsystem-depends-on ("cl-piston-gl-preload")
  :depends-on ("cl-piston/render" "cl-piston/audio" "cl-glfw3")
  :serial t
  :pathname "src/live"
  :components ((:file "window")))

(defsystem "cl-piston/app"
  :description "The shipped program: argv, usage, exit codes (see docs/shipping.md)."
  :license "GPL-3.0-or-later"
  ;; The only system that knows a *program* exists.  Everything below it
  ;; is a library and stays one: nothing in cl-piston/live may depend on
  ;; this, or the window could no longer be opened from a REPL without
  ;; dragging a command-line parser in with it.
  :depends-on ("cl-piston/live")
  :serial t
  :pathname "src/app"
  :components ((:file "main")))

(defsystem "cl-piston/app-test"
  :description "The shipped binary's command line.  Needs GLFW to load, no GPU."
  :license "GPL-3.0-or-later"
  ;; Its own system rather than part of cl-piston/test, because
  ;; cl-piston/app reaches cl-piston/live and cl-glfw3 opens libglfw when
  ;; it is *loaded*.  The core suite must stay runnable on a machine with
  ;; no graphics stack at all, and a test file that quietly imposed one
  ;; would take that away from it.
  :depends-on ("cl-piston/app" "fiveam")
  :serial t
  :pathname "tests"
  :components ((:file "app"))
  :perform (test-op (o c)
             (symbol-call :fiveam :run!
                          (find-symbol (string :app) :cl-piston/app-test))))

(defsystem "cl-piston/test"
  :description "Test suite for the cl-piston core.  No GPU, no sound card."
  :license "GPL-3.0-or-later"
  :depends-on ("cl-piston" "fiveam")
  :serial t
  :pathname "tests"
  :components ((:file "suite")
               (:file "math")
               ;; M1's acceptance list (§9), and the structural half of
               ;; §3.12.  No GPU is involved in any of it.
               (:file "engine"))
  :perform (test-op (o c)
             (symbol-call :fiveam :run!
                          (find-symbol (string :cl-piston) :cl-piston/test))))

(defsystem "cl-piston/render-test"
  :description "Renderer tests.  GL tests skip when no context is available."
  :license "GPL-3.0-or-later"
  :depends-on ("cl-piston/render" "fiveam")
  :serial t
  :pathname "tests"
  :components ((:file "render"))
  :perform (test-op (o c)
             (symbol-call :fiveam :run!
                          (find-symbol (string :render) :cl-piston/render-test))))

(defsystem "cl-piston/audio-test"
  :description "Audio tests: WAV round-trip and spectra.  No sound card."
  :license "GPL-3.0-or-later"
  :depends-on ("cl-piston/audio" "fiveam")
  :serial t
  :pathname "tests"
  :components ((:file "audio"))
  :perform (test-op (o c)
             (symbol-call :fiveam :run!
                          (find-symbol (string :audio) :cl-piston/audio-test))))
