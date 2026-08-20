;;;; app/main.lisp — the command line of the shipped binary.
;;;;
;;;; Everything above this file is a library: you load a system into a
;;;; REPL and call a function.  That is the right shape for the work and
;;;; the wrong shape for handing somebody an engine to look at.  This file
;;;; is the only place that knows a *program* exists — argv, exit codes, a
;;;; usage message, and the small amount of care a saved image needs that
;;;; a fresh SBCL does not.
;;;;
;;;; Scope, deliberately: the binary opens the live window (§8).  It is not
;;;; a headless renderer and not the gallery.  The headless path goes
;;;; through EGL, which is a driver library on Linux and simply absent on
;;;; Windows, so making it part of the shipped surface would mean shipping
;;;; two different programs under one name.  `make gallery`, `make smoke`
;;;; and `make listen` stay developer targets, run from a checkout.
;;;;
;;;; One thing is easier here than it was in antsim, where this design came
;;;; from: cl-piston has no data files.  The engine is generated from
;;;; `engine/params.lisp` and the meshes from the engine, so there is
;;;; nothing to find beside the executable and no search path to get wrong.
;;;; The package is the binary and its libraries, and that is all.

(in-package #:cl-piston)

(defparameter *version* "0.0.0-dev"
  "Set at build time by scripts/build-binary.lisp from cl-piston.asd's
:version, so the binary cannot claim a version the system does not.  A
checkout that calls MAIN from a REPL sees the placeholder, which is
honest: a REPL is not a release.")

(defparameter *program-name* "cl-piston")

;;; --------------------------------------------------------------------
;;; What a saved image has to undo
;;; --------------------------------------------------------------------
;;;
;;; SBCL records every shared object it has opened and reopens each one on
;;; startup — inside REINIT, before the toplevel runs.  It reopens them by
;;; the path they were opened with, which is a path on the *build*
;;; machine.  So the image has to be unhooked at save time (see
;;; scripts/build-binary.lisp) and rehooked here, by name, on the machine
;;; that is actually running.
;;;
;;; By name is also the only form that re-resolves through the loader,
;;; which is what lets the AppImage's bundled GLFW win via
;;; LD_LIBRARY_PATH.
;;;
;;; None of this is needed when MAIN is called from a REPL, and none of it
;;; does any harm there either — which is what makes it testable without
;;; building an image.

(defparameter *reopen-libraries* '()
  "Names of CFFI foreign libraries the build closed, to be opened again on
startup.  Filled in by scripts/build-binary.lisp; empty in a REPL, where
nothing was closed and there is nothing to reopen.")

(defparameter *missing-libraries* '()
  "(name . reason) for each of *REOPEN-LIBRARIES* that would not open.

Recorded rather than signalled.  A missing GLFW means no window and
nothing else — `--version` and `--check` have no business failing because
a graphics library is absent, and a user working out why the window will
not open is exactly the user who needs `--check` to work.")

(defun image-restart-init ()
  "Undo the parts of image state that do not survive a change of machine.
Installed as an SBCL init hook by scripts/build-binary.lisp."
  (setf *default-pathname-defaults* (uiop:getcwd))
  (setf cl-piston-gl:*preloaded* nil
        *egl-loaded* nil)
  ;; The audio libraries are found by absolute path at open time (§7.5),
  ;; so a build machine's answer is exactly the wrong one to keep.  These
  ;; flags are the only memory of that search; clearing them makes the
  ;; first sink on the user's machine look again.
  (setf *pulse-loaded* nil
        *alsa-loaded* nil)
  ;; The driver first, then everything else: the whole point of the
  ;; preload is to be the GL that is already in the process by the time
  ;; cl-opengl's library is opened (§5.8).  A machine with no libEGL runs
  ;; the shipped binary perfectly well — the window's GL comes from GLFW
  ;; and never touches EGL — so a failure here is not worth a word.
  (ignore-errors (cl-piston-gl:preload-driver-gl :quiet t))
  (setf *missing-libraries* '())
  (dolist (name *reopen-libraries*)
    (handler-case (cffi:load-foreign-library name)
      (error (c)
        (push (cons name (princ-to-string c)) *missing-libraries*))))
  (setf *missing-libraries* (nreverse *missing-libraries*))
  (let ((reset (find-symbol (string '#:reset-gl-pointers) '#:cl-opengl-bindings)))
    (when (and reset (fboundp reset))
      (ignore-errors (funcall reset))))
  (values))

;;; --------------------------------------------------------------------
;;; argv
;;; --------------------------------------------------------------------

(define-condition usage-error (error)
  ((text :initarg :text :reader usage-error-text))
  (:report (lambda (c s) (write-string (usage-error-text c) s))))

(defstruct (cli (:constructor %make-cli))
  (action :run)
  (width 1100)
  (height 820)
  (rpm nil)
  (throttle nil)
  (quality :normal)
  (muted nil)
  (sound t))

(defun %number-arg (flag value &key (kind :integer) (min nil) (max nil))
  (let ((n (and value
                (ignore-errors
                 (if (eq kind :integer)
                     (parse-integer value)
                     (let ((*read-eval* nil))
                       (let ((v (read-from-string value)))
                         (and (realp v) (float v 1.0d0)))))))))
    (unless n
      (error 'usage-error
             :text (format nil "~a wants a number, got ~:[nothing~;~:*~s~]"
                           flag value)))
    (when (or (and min (< n min)) (and max (> n max)))
      (error 'usage-error
             :text (format nil "~a must be between ~a and ~a, got ~a"
                           flag min max n)))
    n))

(defun parse-command-line (args)
  "ARGS without the program name.  Returns a CLI, or signals USAGE-ERROR."
  (let ((cli (%make-cli))
        (rest args))
    (flet ((next (flag)
             (let ((v (pop rest)))
               (unless v
                 (error 'usage-error :text (format nil "~a wants a value" flag)))
               v)))
      (loop while rest
            for arg = (pop rest)
            do (cond
                 ((or (string= arg "-h") (string= arg "--help"))
                  (setf (cli-action cli) :help))
                 ((string= arg "--version") (setf (cli-action cli) :version))
                 ((string= arg "--check")   (setf (cli-action cli) :check))
                 ((string= arg "--width")
                  (setf (cli-width cli)
                        (%number-arg "--width" (next "--width") :min 320 :max 16384)))
                 ((string= arg "--height")
                  (setf (cli-height cli)
                        (%number-arg "--height" (next "--height") :min 240 :max 16384)))
                 ((string= arg "--rpm")
                  (setf (cli-rpm cli)
                        (%number-arg "--rpm" (next "--rpm") :min 0 :max 30000)))
                 ((string= arg "--throttle")
                  (setf (cli-throttle cli)
                        (/ (%number-arg "--throttle" (next "--throttle")
                                        :kind :real :min 0 :max 100)
                           100.0d0)))
                 ((string= arg "--quality")
                  (let ((v (string-downcase (next "--quality"))))
                    (setf (cli-quality cli)
                          (cond ((string= v "fine") :fine)
                                ((string= v "normal") :normal)
                                ((string= v "fast") :fast)
                                (t (error 'usage-error
                                          :text (format nil "--quality wants ~
                                                 fine, normal or fast, got ~s"
                                                        v)))))))
                 ((string= arg "--mute") (setf (cli-muted cli) t))
                 ((string= arg "--no-sound") (setf (cli-sound cli) nil))
                 ((and (plusp (length arg)) (char= (char arg 0) #\-))
                  (error 'usage-error :text (format nil "unknown option ~s" arg)))
                 (t
                  ;; There is nothing for a positional argument to name.
                  ;; Saying so beats ignoring it.
                  (error 'usage-error
                         :text (format nil "~s is not an option, and there is ~
                                nothing else to name — this binary has no ~
                                files to open" arg))))))
    cli))

(defun usage ()
  (format nil "~
cl-piston ~a — a simulated two-stroke engine you can watch, start and rev.

usage: ~a [options]

options:
  --width N         window width in pixels (default 1100)
  --height N        window height in pixels (default 820)
  --rpm N           start it already turning at N rpm, instead of stopped.
                    A shortcut: the honest way in is to hold UP until it
                    fires, which is what a kick-start is.
  --throttle P      throttle at startup, 0 to 100 percent (default 25)
  --quality Q       fine, normal or fast (default normal).  The
                    integrator's step bound: fine is the reference every
                    published number uses, fast buys the headroom that
                    keeps audio real time on a slower machine.
  --mute            start silent.  The engine is still synthesised, so M
                    unmutes it instantly.
  --no-sound        do not open an audio device at all.
  --check           what this machine offers — graphics, audio, version
  --version         print the version and exit
  -h, --help        this text

in the window:
  left-drag         orbit          right-drag    pan
  wheel             zoom           HOME          frame it
  drag the bar      throttle       LEFT / RIGHT  throttle, 1% a press
  0-9               throttle steps UP / DOWN     kick / brake
  I                 ignition       L             load
  G                 gas picture    M             mute
  K                 step resolution              SPACE  pause
  S                 section        , / .         move the cut
  + / -             time compression
  R                 reset          H  hide the legend    Q / ESC  quit

The engine starts stopped, as an engine does.  Hold UP with the throttle
cracked and it fires; too little throttle and friction wins.
" *version* *program-name*))

;;; --------------------------------------------------------------------
;;; What this machine offers
;;; --------------------------------------------------------------------

(defun report-missing-libraries (stream)
  "Explain a failed startup reopen in the terms of the thing the user is
holding.  Named libraries only, so the message can name the package to
install rather than a path we guessed."
  (format stream "~&~a: the graphics libraries this needs are not on this ~
                  machine.~%~%~{  ~a~%      ~a~%~}~%"
          *program-name*
          (loop for (name . reason) in *missing-libraries*
                collect name collect reason))
  (format stream "~
On Ubuntu and Debian:      sudo apt install libglfw3 libgl1~%~
On Fedora:                 sudo dnf install glfw mesa-libGL~%~
On Guix:                   guix shell glfw mesa -- ~a~%~%~
The AppImage bundles GLFW, so a plain binary showing this is usually a~%~
binary that was unpacked out of one.~%"
          *program-name*))

(defun print-check (stream)
  "Everything the program can tell about this machine without opening
anything.  This is the subcommand a smoke test runs: it exercises
startup and the foreign-library reopen, which are the parts that break
when an image changes machines, and it needs no display and no sound
card to do it."
  (format stream "~&~a ~a~%~%" *program-name* *version*)
  (format stream "graphics:~%")
  (if *missing-libraries*
      (dolist (m *missing-libraries*)
        (format stream "  ~a  MISSING — ~a~%" (car m) (cdr m)))
      (format stream "  ~:[nothing was reopened (running from a checkout)~;~:*~{~a~^, ~} ok~]~%"
              *reopen-libraries*))
  (format stream "  driver GL preload: ~:[not found~;~:*~a~]~%"
          cl-piston-gl:*preloaded*)
  (format stream "~%audio:~%  ~:[no backend — it will run silent~;~:*~(~a~)~]~%"
          (audio-backend-available-p))
  (format stream "~%A window needs OpenGL 4.5, which is any GPU driver of the~%~
                  last decade.  Sound is optional: with no backend the~%~
                  engine runs exactly as it would, unheard.~%")
  (values))

;;; --------------------------------------------------------------------
;;; The program
;;; --------------------------------------------------------------------

(defun run-cli (cli)
  "Do what CLI says.  Returns a process exit code."
  (ecase (cli-action cli)
    (:help    (write-string (usage) *standard-output*) 0)
    (:version (format t "~&cl-piston ~a~%" *version*) 0)
    (:check   (print-check *standard-output*) 0)
    (:run
     ;; Checked here and not at startup: a window is the only thing that
     ;; needs these, and a program that complains about graphics while
     ;; being asked for its version number is a program nobody trusts.
     (when *missing-libraries*
       (report-missing-libraries *error-output*)
       (return-from run-cli 3))
     (set-simulation-quality (cli-quality cli))
     (live-demo :width (cli-width cli) :height (cli-height cli)
                :rpm (cli-rpm cli) :throttle (cli-throttle cli)
                :muted (cli-muted cli) :sound (cli-sound cli))
     0)))

(defun main (&optional (args (uiop:command-line-arguments)))
  "Entry point of the shipped binary.  Returns a process exit code.

Every error becomes a printed line and a non-zero code rather than a
debugger prompt: a saved image has no REPL to drop into, and a windowed
program that dies into an SBCL backtrace produces a bug report nobody can
read.  The backtrace is still there — CL_PISTON_DEBUG=1 lets the
condition through, so a developer running the shipped binary gets the
real thing rather than our summary of it."
  (flet ((go! () (run-cli (parse-command-line args))))
    (if (uiop:getenv "CL_PISTON_DEBUG")
        (go!)
        (handler-case (go!)
          (usage-error (c)
            (format *error-output* "~&~a: ~a~%try --help~%" *program-name* c)
            2)
          ;; ^C is a way to quit a window that will not close, not a crash.
          (sb-sys:interactive-interrupt ()
            (format *error-output* "~&~%interrupted~%")
            130)
          ;; `cl-piston --help | head` closes the pipe before we have
          ;; finished writing, which is not an error on anybody's part.
          ;; Complaining about it would make the program the only thing on
          ;; the machine that objects to being piped into head.
          (stream-error (c)
            (if (member (stream-error-stream c)
                        (list *standard-output* *error-output*))
                0
                (progn (format *error-output* "~&~a: ~a~%" *program-name* c)
                       1)))
          (error (c)
            (format *error-output* "~&~a: ~a~%~
                                    (set CL_PISTON_DEBUG=1 for a backtrace)~%"
                    *program-name* c)
            1)))))
