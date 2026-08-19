;;;; scripts/build-icon.lisp — the desktop icon, generated from the model.
;;;;
;;;; Run it as:  make icon
;;;;
;;;; The icon is §5's flat poster at icon size rather than a drawing of an
;;;; engine, and that is the same argument the rest of the project makes:
;;;; the picture comes from `engine/params.lisp`, so changing the stroke
;;;; changes the icon.  A hand-drawn one would be the first thing in the
;;;; package that stopped being true.
;;;;
;;;; The poster is portrait and an icon is square, so it is rendered at
;;;; the poster's own aspect and letterboxed into the square rather than
;;;; squashed into it — a squashed engine is a wrong engine.

(require :asdf)
(let ((setup (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname))))
  (when (probe-file setup) (load setup)))
(let ((here (uiop:pathname-parent-directory-pathname
             (uiop:pathname-directory-pathname *load-truename*))))
  (push here asdf:*central-registry*)
  (setf (uiop:getenv "CL_SOURCE_REGISTRY")
        (concatenate 'string (namestring here) ":")))

(funcall (or (find-symbol (string '#:quickload) '#:ql)
             (lambda (s) (asdf:load-system s)))
         :cl-piston/render)

(in-package #:cl-piston)

(defparameter *icon-size* 256)

(let* ((n *icon-size*)
       ;; The poster's own proportions, scaled to fit inside the square
       ;; with a margin.  4:5 portrait, so the height is the binding
       ;; dimension.
       (h (round (* n 0.92)))
       (w (round (* h 0.76))))
  (with-headless-gl (c :width w :height h)
    (unless (getf (gl-info) :version)
      (error "GL reports no version string — the libGL trap (§5.8)."))
    (with-offscreen (o w h)
      (draw-poster o :engine *engine* :theta 0.9d0)
      (resolve-offscreen o)
      (let* ((src (read-offscreen o :channels 3))
             (dst (make-array (* n n 3) :element-type '(unsigned-byte 8)
                                        :initial-element 0))
             (x0 (floor (- n w) 2))
             (y0 (floor (- n h) 2)))
        ;; Letterbox.  The poster's own background is a near-black that
        ;; matches the zero fill closely enough that the seam is invisible
        ;; on any desktop, which is why the margin needs no colour of its
        ;; own.
        (dotimes (y h)
          (dotimes (x w)
            (dotimes (ch 3)
              (setf (aref dst (+ (* (+ y y0) n 3) (* (+ x x0) 3) ch))
                    (aref src (+ (* y w 3) (* x 3) ch))))))
        (ensure-directories-exist #p"packaging/")
        (write-png #p"packaging/cl-piston.png" dst n n :channels 3)
        (format t "~&;; build-icon: packaging/cl-piston.png ~dx~d~%" n n)))))
