;;;; tests/suite.lisp — FiveAM suite for the cl-piston core.
;;;;
;;;; No GPU, no graphics stack, no sound card, no dependencies beyond
;;;; FiveAM: this suite must run anywhere, because §2.5 says the core
;;;; builds and is tested on a machine with none of those things, and a
;;;; suite that quietly needs one of them makes that claim untrue.

;;; `pist:` below is cl-piston's own global nickname, so no local nickname
;;; is declared — declaring one that shadows an existing global nickname
;;; is asking an implementation-defined question for no benefit.
(defpackage #:cl-piston/test
  (:use #:cl #:fiveam)
  (:export #:cl-piston))

(in-package #:cl-piston/test)

(def-suite cl-piston)
(in-suite cl-piston)

;;; The suite runs at the reference resolution regardless of what the
;;; default happens to be.  §3.12's bands are what this project publishes,
;;; and a published number produced at a step nobody would publish is not
;;; a result — it is a coincidence that happened to be inside the band.
(pist:set-simulation-quality :fine)

(defun about= (a b &optional (eps 1.0d-5))
  "Float comparison with an absolute tolerance.  Absolute rather than
relative because every quantity compared in this suite is O(1) — matrix
elements, unit vectors, normalised coordinates — and a relative test on a
value that is legitimately zero has no meaning."
  (< (abs (- (float a 1.0d0) (float b 1.0d0))) eps))

(defmacro is-about (a b &optional (eps 1.0d-5))
  `(is (about= ,a ,b ,eps) "~a is not ~a (within ~a)" ,a ,b ,eps))

;;; ------------------------------------------------------------- util

(test array-constructors-are-specialized
  "Unspecialised arrays box every float, which is both slower and a
garbage source in the one loop that must not allocate (§4.4)."
  (is (typep (pist:mkf32 4) 'pist:f32v))
  (is (typep (pist:mkf64 4) 'pist:f64v))
  (is (typep (pist:mku32 4) 'pist:u32v))
  (is (typep (pist:mku16 4) 'pist:u16v))
  (is (typep (pist:mku8 4) 'pist:u8v))
  (is (typep (pist:mks16 4) 'pist:s16v))
  (is (typep (pist:mkfix 4) 'pist:fixv))
  (is (= 4 (length (pist:mkf64 4))))
  (is (every (lambda (x) (= x 2.5d0)) (pist:mkf64 3 2.5d0))))

(test s16-vector-holds-the-full-sample-range
  "The audio path is 16-bit signed and the extremes are exactly where a
wrong element type shows up: an (unsigned-byte 16) array would take
32767 and refuse -32768."
  (let ((v (pist:mks16 2)))
    (setf (aref v 0) 32767 (aref v 1) -32768)
    (is (= 32767 (aref v 0)))
    (is (= -32768 (aref v 1)))))

(test scalar-helpers
  (is (= 1.0f0 (pist:clampf 5.0f0 0.0f0 1.0f0)))
  (is (= 0.0f0 (pist:clampf -5.0f0 0.0f0 1.0f0)))
  (is (= 0.5f0 (pist:clampf 0.5f0 0.0f0 1.0f0)))
  (is (= 2.0f0 (pist:lerpf 0.0f0 4.0f0 0.5f0)))
  (is (= 9.0f0 (pist:sqf -3.0f0)))
  (is (= 1.0d0 (pist:clampd 5.0d0 0.0d0 1.0d0)))
  (is (= 2.0d0 (pist:lerpd 0.0d0 4.0d0 0.5d0)))
  (is (= 9.0d0 (pist:sqd -3.0d0))))
