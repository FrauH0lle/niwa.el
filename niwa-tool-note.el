;;; niwa-tool-note.el -- Note tool registration -*- lexical-binding: t -*-

;;; Commentary:

;; Register the workspace note writer without loading source presentation.

;;; Code:

(require 'niwa-tool-registry)
(autoload 'niwa-tool-note-write "niwa-note-write")

(defun niwa-tool-note--target (args)
  "Summarize the target in ARGS without showing note text or suggestions."
  (let* ((operations (plist-get args :operations))
         (op (and (sequencep operations) (length> operations 0) (elt operations 0))))
    (when (consp op)
      (cond ((length> operations 1) (format "%d operations" (length operations)))
            ((equal (plist-get op :action) "create")
             (when-let* ((file (plist-get op :file_path)) ((stringp file)))
               (format "create %s:%s" (file-name-nondirectory file) (plist-get op :start_line))))
            ((plist-get op :note) (format "%s %s" (plist-get op :action) (plist-get op :note)))))))

(defun niwa-tool-note--render (name args result _data)
  "Summarize NAME's recorded creates, or show the operation in ARGS and RESULT."
  (let ((count (length (plist-get args :operations))))
    (if (and (> count 1) (stringp result)
             (string-match-p "\\`create Note #[^\n]+\\(?:\ncreate Note #[^\n]+\\)*\\'" result)
             (= count (1+ (cl-count ?\n result))))
        (niwa-tool-render-receipt name (format "%d notes created" count) result)
      (niwa-tool-render-text name args result nil))))

(defun niwa-tool-note-register ()
  "Register the model's workspace note tool."
  (niwa-define-tool
    :name "note-write"
    :description "Create or change workspace notes in one batch, without editing source code."
    :summary "Create, edit, tag, close, delete or send workspace notes."
    :prompt "Create or manage workspace notes on code without editing source.
Inspect open notes at workspace://notes/.
Read-only callers can only create notes.
Creating a note does not send it; a prepared change waits for the user to apply it.
Hard path denials still apply, but preparation needs no approval.
Do not close or send notes unless the user asks.
Close marks a note complete; send starts or reuses a note conversation without opening a view.
A batch failure reports completed effects; do not repeat them on retry."
    :handler #'niwa-tool-note-write
    :renderer '((success . niwa-tool-note--render))
    :display-arg #'niwa-tool-note--target
    :args ((operations array :required "One or more operations in order, with sends dispatched together last."
                       :items (:type object
                               :required ["action"]
                               :properties
                               (:action (:type string :enum ["create" "edit" "close" "delete" "send"])
                                :note (:type string :description "For existing notes only: workspace://notes/UUID from a receipt or inspection.")
                                :file_path (:type string :description "Required on create: source file to annotate.")
                                :start_line (:type integer :description "Required on create: first line, starting at 1.")
                                :end_line (:type integer :description "Inclusive last line, defaulting to start_line.")
                                :match (:type string :description "Create only: exact case-sensitive text to anchor instead of whole lines; may span lines.")
                                :occurrence (:type integer :description "Create only: required for repeated matches, counting from 1 within the line range.")
                                :text (:type string :description "Defaults to empty on create.")
                                :tags (:type array :items (:type string) :description "Replace all tags; [] clears them.")
                                :prepared_change
                                (:type string :description "Create only: an apply-patch-format suggestion, using ordinary source paths in this workspace. It waits for the user to apply; source is unchanged.")))))
    :groups (notes)))

(provide 'niwa-tool-note)
;;; niwa-tool-note.el ends here
