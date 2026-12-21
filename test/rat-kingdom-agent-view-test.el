;;; rat-kingdom-agent-view-test.el --- Tests for the agent view -*- lexical-binding: t; -*-

;;; Commentary:

;; Batch tests for the agent view, the dashboard built on vui.  vui is
;; a dependency of rat-kingdom, and Eldev gets it from MELPA, so these
;; tests always run.  For now the file has one test, which shows that
;; vui loads and renders under Eldev.

;;; Code:

(require 'ert)
(require 'rat-kingdom-test-helper)
(require 'vui)

(vui-defcomponent rat-kingdom-agent-view-test--greeting (name)
  "A component that greets NAME."
  :render (vui-text (format "Hello, %s" name)))

(ert-deftest rat-kingdom-agent-view-test-vui-renders ()
  (with-temp-buffer
    (vui-render (vui-component 'rat-kingdom-agent-view-test--greeting
                               :name "rat")
                (current-buffer))
    (should (equal (buffer-substring-no-properties (point-min) (point-max))
                   "Hello, rat"))))

(provide 'rat-kingdom-agent-view-test)
;;; rat-kingdom-agent-view-test.el ends here
