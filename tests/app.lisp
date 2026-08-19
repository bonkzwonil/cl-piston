;;;; tests/app.lisp — the shipped binary's command line.
;;;;
;;;; The part of a release a smoke test cannot reach.  Running the
;;;; packaged artefact and watching it print its version proves that it
;;;; *starts*; it says nothing whatsoever about what `--throttle banana`
;;;; does, and `--throttle banana` is the kind of thing a user types.
;;;;
;;;; So the command line is tested here, from a checkout, as ordinary
;;;; functions: MAIN takes its argument list rather than reading argv, and
;;;; every action but :RUN is a value returned and a string printed.  No
;;;; window is opened by anything in this file.
;;;;
;;;; This needs its own system because cl-piston/app reaches
;;;; cl-piston/live, and cl-glfw3 opens libglfw when it is *loaded* — the
;;;; core suite must stay runnable on a machine with no graphics stack at
;;;; all, and folding these tests into it would take that away.

(defpackage #:cl-piston/app-test
  (:use #:cl #:fiveam)
  (:local-nicknames (#:pist #:cl-piston))
  (:export #:app))

(in-package #:cl-piston/app-test)

(def-suite app)
(in-suite app)

(defmacro with-output-captured ((out err) &body body)
  "Run BODY with both streams captured.  Returns (values result out err)."
  `(let* ((,out (make-string-output-stream))
          (,err (make-string-output-stream))
          (result (let ((*standard-output* ,out) (*error-output* ,err))
                    ,@body)))
     (values result (get-output-stream-string ,out)
             (get-output-stream-string ,err))))

;;; --- defaults ---------------------------------------------------------

(test the-defaults-are-the-documented-ones
  "Every default in the usage text is a promise, and the usage text is the
only place most people will read it."
  (let ((c (pist:parse-command-line '())))
    (is (eq :run (pist:cli-action c)))
    (is (= 1100 (pist:cli-width c)))
    (is (= 820 (pist:cli-height c)))
    (is (eq :normal (pist:cli-quality c)))
    (is-false (pist:cli-muted c))
    (is-true (pist:cli-sound c))
    ;; NIL rather than a number: "leave it as the library has it" is not
    ;; the same statement as "set it to the value the library happens to
    ;; use", and only the first one survives the library changing.
    (is-false (pist:cli-rpm c))
    (is-false (pist:cli-throttle c))))

(test the-flags-do-what-they-say
  (let ((c (pist:parse-command-line
            '("--width" "800" "--height" "600" "--rpm" "4000"
              "--throttle" "40" "--quality" "fast" "--mute" "--no-sound"))))
    (is (= 800 (pist:cli-width c)))
    (is (= 600 (pist:cli-height c)))
    (is (= 4000 (pist:cli-rpm c)))
    ;; percent in, fraction out — the window speaks fractions
    (is (< (abs (- 0.4d0 (pist:cli-throttle c))) 1d-9))
    (is (eq :fast (pist:cli-quality c)))
    (is-true (pist:cli-muted c))
    (is-false (pist:cli-sound c)))
  (dolist (spec '(("fine" . :fine) ("normal" . :normal) ("fast" . :fast)
                  ("FAST" . :fast)))
    (is (eq (cdr spec)
            (pist:cli-quality
             (pist:parse-command-line (list "--quality" (car spec))))))))

(test the-actions-are-reachable
  (dolist (spec '(("--help" . :help) ("-h" . :help)
                  ("--version" . :version) ("--check" . :check)))
    (is (eq (cdr spec)
            (pist:cli-action (pist:parse-command-line (list (car spec))))))))

;;; --- what a user actually types ---------------------------------------

(test nonsense-is-refused-rather-than-guessed
  "Each of these is a plausible typo, and each has to produce a sentence
rather than a default silently substituted for it.  A window that opens
at the wrong size because a flag was ignored is worse than one that does
not open."
  (dolist (args '(("--width")                 ; no value
                  ("--width" "banana")
                  ("--width" "10")            ; below the floor
                  ("--height" "-4")
                  ("--rpm" "99999")           ; above the ceiling
                  ("--throttle" "150")
                  ("--throttle" "banana")
                  ("--quality" "medium")
                  ("--colour" "red")          ; no such option
                  ("scenario.json")))         ; nothing to name
    (signals pist:usage-error (pist:parse-command-line args))))

(test a-usage-error-is-an-exit-code-and-not-a-backtrace
  "MAIN's whole job in the failure case: a line a person can read, and a
non-zero status a script can test.  A saved image has no REPL to drop
into."
  (multiple-value-bind (code out err)
      (with-output-captured (o e) (pist:main '("--quality" "medium")))
    (declare (ignore out))
    (is (= 2 code))
    (is-true (search "cl-piston:" err) "the error does not name the program")
    (is-true (search "medium" err) "the error does not quote what was wrong")
    (is-true (search "--help" err) "the error does not say where to look")))

;;; --- the subcommands that a smoke test runs ---------------------------

(test version-prints-the-version-and-nothing-else
  "The one command that must work on a machine with no graphics stack, no
sound card and no display.  CI runs it against the packaged artefact."
  (multiple-value-bind (code out) (with-output-captured (o e) (pist:main '("--version")))
    (is (= 0 code))
    (is-true (search "cl-piston" out))
    (is-true (search pist:*version* out)
             "the printed version is not *VERSION*")))

(test help-lists-every-option-it-accepts
  "The usage text drifting from the parser is a documentation bug that
looks exactly like a program bug from the outside, so it is checked
rather than proofread."
  (multiple-value-bind (code out) (with-output-captured (o e) (pist:main '("--help")))
    (is (= 0 code))
    (dolist (flag '("--width" "--height" "--rpm" "--throttle" "--quality"
                    "--mute" "--no-sound" "--check" "--version" "--help"))
      (is-true (search flag out) "--help does not mention ~a" flag))))

(test check-reports-the-machine-without-opening-anything
  "`--check` is the smoke test's subcommand: it exercises startup and the
foreign-library reopen — the parts that break when an image changes
machines — and needs no display and no sound card to do it.  So it must
not open either."
  (multiple-value-bind (code out) (with-output-captured (o e) (pist:main '("--check")))
    (is (= 0 code))
    (is-true (search "graphics" out))
    (is-true (search "audio" out))
    (is-true (search pist:*version* out))))

;;; --- the image hook ---------------------------------------------------

(test the-restart-hook-is-harmless-in-a-repl
  "IMAGE-RESTART-INIT runs before the toplevel in a saved image.  It is
called here, in a process where nothing was ever unhooked, precisely
because that is the case it must not damage — otherwise the only way to
test it would be to build a binary."
  (finishes (pist:image-restart-init))
  (is-false pist:*missing-libraries*
            "a checkout reported missing libraries: ~s" pist:*missing-libraries*)
  ;; and again: it is an init hook, and an init hook that is not
  ;; idempotent is one bad reload away from a mystery
  (finishes (pist:image-restart-init)))
