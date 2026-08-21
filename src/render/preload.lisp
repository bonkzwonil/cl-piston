;;;; render/preload.lisp — load the GPU driver's GL before anything else.
;;;;
;;;; Carried over verbatim from antsim (~/coden/antsim/src/render/preload.lisp),
;;;; which carried it from waldameisen.  It is unchanged apart from the
;;;; package name, and it should stay that way: this file is the fix for a
;;;; failure that costs an afternoon to rediscover.
;;;;
;;;; This file exists because of a real, and initially baffling, failure —
;;;; §5.8 calls it the libGL trap.
;;;;
;;;; cl-opengl's foreign-library definition asks the loader for
;;;; "libGL.so.1", and on a machine that ships both Mesa and NVIDIA the
;;;; loader may hand it Mesa's.  The EGL context, meanwhile, comes up on
;;;; the NVIDIA vendor.  Nothing errors: GL entry points resolve, buffers
;;;; and framebuffer names are handed out — but they are handed out by a
;;;; dispatch layer that has no current context, so `glGetString` returns
;;;; NULL, `glCheckFramebufferStatus` returns 0, and every rendered pixel
;;;; comes back black.  The symptom looks like a broken renderer; the
;;;; cause is two GL implementations in one process.
;;;;
;;;; Loading the driver's libEGL/libGL *first* fixes it: by the time
;;;; cl-opengl asks, the process already has GL resolved against the
;;;; vendor our context belongs to.  This must therefore happen before
;;;; cl-opengl is loaded, which is why cl-piston/render pulls this in through
;;;; :defsystem-depends-on rather than :depends-on — the latter would not
;;;; be ordered against cl-opengl.
;;;;
;;;; On Guix, run under `guix shell nvda@580 -- ...`; $GUIX_ENVIRONMENT
;;;; then points at a profile whose lib/ holds the matching driver.  The
;;;; Makefile's GPU targets already do this.
;;;;
;;;; The test suite guards the trap directly: a null GL version string is
;;;; an explicit assertion failure in tests/render.lisp, not a mystery.

(defpackage #:cl-piston-gl
  (:use #:cl)
  (:export #:driver-library-directory #:preload-driver-gl #:*preloaded*))

(in-package #:cl-piston-gl)

(defparameter *fallback-directories*
  '("/run/current-system/profile/lib/" "/usr/lib/" "/usr/lib64/"
    "/usr/lib/x86_64-linux-gnu/")
  "Searched after $GUIX_ENVIRONMENT/lib.")

(defun driver-library-directory ()
  "Directory holding the libEGL/libGL we intend to use, or NIL.

Both must come from the *same* directory: the failure this file prevents
is precisely a mismatched pair, so finding one here and one elsewhere is
not good enough.

NIL on Windows, always.  There is no libEGL and no libGL there: GL comes
from opengl32.dll, which is a system library belonging to the graphics
driver, and everything past GL 1.1 is fetched through wglGetProcAddress
against the live context.  So there is exactly one implementation in the
process already and nothing for this file to prevent."
  #+windows nil
  #-windows
  (let* ((env (uiop:getenv "GUIX_ENVIRONMENT"))
         (dirs (append (when env (list (concatenate 'string env "/lib/")))
                       *fallback-directories*)))
    (loop for d in dirs
          when (and (ignore-errors (probe-file (merge-pathnames "libEGL.so.1" d)))
                    (ignore-errors (probe-file (merge-pathnames "libGL.so.1" d))))
            do (return d))))

(defvar *preloaded* nil
  "The directory the driver libraries were loaded from, once done.")

(defun preload-driver-gl (&key quiet)
  "Load libEGL/libGL from the driver directory.  Idempotent.

QUIET suppresses the missing-driver warning.  The shipped binary calls it
that way on startup: the *live* window gets its GL from GLFW and never
touches EGL, so a machine with no libEGL is a perfectly good machine to
watch an engine on and has no business being warned at.  The headless
paths still fail loudly, in LOAD-GL-LIBRARIES, where the failure is real."
  (or *preloaded*
      ;; Nothing to do on Windows, and nothing to warn about — see
      ;; DRIVER-LIBRARY-DIRECTORY.  Without this the Windows build runs a
      ;; search through /usr/lib and friends at load time and reports a
      ;; missing Linux driver on a machine that could not have one.
      #+windows nil
      #-windows
      (let ((dir (driver-library-directory)))
        (unless dir
          (unless quiet
            (warn "cl-piston: no libEGL.so.1 + libGL.so.1 found. ~
                   On Guix run under: guix shell nvda@580 -- ...~@
                   Rendering will probably produce black frames."))
          (return-from preload-driver-gl nil))
        ;; A dlopen that fails here must not take the caller down with it.
        ;; The form at the bottom of this file runs whenever the system is
        ;; *loaded*, and :defsystem-depends-on means that includes being
        ;; loaded by something that only wants to read the system
        ;; definition — a Quicklisp distribution's metadata extractor
        ;; pulls this file in and never asks for a frame.  Finding the
        ;; pair and then failing to open it is what a half-installed
        ;; driver looks like, and there an unguarded error would fail a
        ;; check that had nothing to do with rendering.  The loud failure
        ;; still belongs in LOAD-GL-LIBRARIES, which runs when a context
        ;; is actually wanted; here the warning says the same thing and
        ;; predicts the same black frames.
        (handler-case
            (progn
              (cffi:load-foreign-library
               (namestring (merge-pathnames "libEGL.so.1" dir)))
              (cffi:load-foreign-library
               (namestring (merge-pathnames "libGL.so.1" dir)))
              (setf *preloaded* dir))
          (error (e)
            (unless quiet
              (warn "cl-piston: found libEGL.so.1 + libGL.so.1 in ~A, but ~
                     could not load them: ~A~@
                     Rendering will probably produce black frames."
                    dir e))
            nil)))))

(preload-driver-gl)
