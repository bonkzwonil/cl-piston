;;;; cl-piston-gl-preload.asd
;;;;
;;;; Deliberately a separate primary system in its own file.  The renderer
;;;; pulls this in with :defsystem-depends-on, which is the only ASDF hook
;;;; that runs before ordinary dependencies — and it has to, because the
;;;; whole point is to load the GPU driver's libGL before cl-opengl can
;;;; bind a different one (see src/render/preload.lisp, and docs/concept.md
;;;; §5.8).  Defining it inside cl-piston.asd would make that a circular
;;;; dependency on the very file being loaded.

(defsystem "cl-piston-gl-preload"
  :description "Load the GPU driver's libEGL/libGL before cl-opengl binds Mesa's."
  :license "GPL-3.0-or-later"
  :depends-on ("cffi")
  :pathname "src/render"
  :components ((:file "preload")))
