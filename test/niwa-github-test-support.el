;;; niwa-github-test-support.el --- Disposable loopback GitHub REST fixture -*- lexical-binding: t -*-

;;; Commentary:
;; A loopback HTTP server speaking the small REST subset the GitHub adapter
;; uses: list and get issue comments, post a comment, get a pull request.  It
;; runs inside the test Emacs on 127.0.0.1, accepts only the dummy bearer
;; token, never follows or issues redirects unless a test asks, and exposes
;; every received request so a test can prove what did or did not reach it.

;;; Code:

(require 'cl-lib)
(require 'json)

(defconst niwa-github-test-token "dummy-token-not-a-credential")

(cl-defstruct niwa-github-fixture
  "State of one loopback GitHub server.
COMMENTS are plists (:id :repo :issue :login :body).  POSTS are the bodies
accepted, newest first.  REQUESTS are (METHOD PATH AUTHORIZATION), newest
first.  POST-MODE is nil, `drop-ack' (accept then close with no response),
or an HTTP status to answer.  GET-MODE, when an integer, is the status every
GET answers.  PRS maps number to its merged flag."
  process port comments posts requests post-mode prs redirect get-mode)

(defun niwa-github-test--api (fixture)
  "Return FIXTURE's base URL."
  (format "http://127.0.0.1:%d" (niwa-github-fixture-port fixture)))

(defun niwa-github-test--comment-json (fixture comment)
  "Return the REST object of COMMENT in FIXTURE."
  (list :id (plist-get comment :id)
        :user (list :login (plist-get comment :login))
        :body (plist-get comment :body)
        :issue_url (format "%s/repos/%s/issues/%d" (niwa-github-test--api fixture)
                           (plist-get comment :repo) (plist-get comment :issue))))

(defun niwa-github-test--reply (proc status object)
  "Answer PROC with STATUS and the JSON OBJECT, then close."
  (let ((body (if object (json-serialize object) "")))
    (process-send-string
     proc (format "HTTP/1.1 %d X\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
                  status (string-bytes body) body))
    (process-send-eof proc)))

(defun niwa-github-test--route (fixture proc method target body)
  "Serve METHOD TARGET (path and query) with BODY from FIXTURE on PROC."
  (let* ((comments (niwa-github-fixture-comments fixture))
         (path (car (split-string target "?")))
         (query (cadr (split-string target "?")))
         (per-page (if (and query (string-match "per_page=\\([0-9]+\\)" query))
                       (string-to-number (match-string 1 query)) 30))
         (page (if (and query (string-match "\\(?:\\`\\|&\\)page=\\([0-9]+\\)" query))
                   (string-to-number (match-string 1 query)) 1)))
    (cond
     ((and (equal method "GET") (integerp (niwa-github-fixture-get-mode fixture)))
      (niwa-github-test--reply proc (niwa-github-fixture-get-mode fixture) '(:message "down")))
     ((niwa-github-fixture-redirect fixture)
      (process-send-string
       proc (format "HTTP/1.1 302 Found\r\nLocation: %s\r\nContent-Length: 0\r\n\r\n"
                    (niwa-github-fixture-redirect fixture)))
      (delete-process proc))
     ((and (equal method "GET") (string-match "\\`/repos/\\([^/]+/[^/]+\\)/issues/\\([0-9]+\\)/comments\\'" path))
      (let ((repo (match-string 1 path)) (issue (string-to-number (match-string 2 path))))
        (niwa-github-test--reply
         proc 200
         (vconcat (mapcar (lambda (c) (niwa-github-test--comment-json fixture c))
                          (seq-take (seq-drop (reverse (cl-remove-if-not
                                                        (lambda (c) (and (equal repo (plist-get c :repo))
                                                                         (= issue (plist-get c :issue))))
                                                        comments))
                                              (* per-page (1- page)))
                                    per-page))))))
     ((and (equal method "GET") (string-match "\\`/repos/\\([^/]+/[^/]+\\)/issues/comments/\\([0-9]+\\)\\'" path))
      (let ((c (cl-find-if (lambda (c) (and (equal (match-string 1 path) (plist-get c :repo))
                                            (= (string-to-number (match-string 2 path))
                                               (plist-get c :id))))
                           comments)))
        (if c (niwa-github-test--reply proc 200 (niwa-github-test--comment-json fixture c))
          (niwa-github-test--reply proc 404 '(:message "Not Found")))))
     ((and (equal method "GET") (string-match "\\`/repos/[^/]+/[^/]+/pulls/\\([0-9]+\\)\\'" path))
      (let ((pr (assoc (string-to-number (match-string 1 path))
                       (niwa-github-fixture-prs fixture))))
        (niwa-github-test--reply
         proc (if pr 200 404) (if pr (list :merged (if (cdr pr) t :false)) '(:message "Not Found")))))
     ((and (equal method "POST") (string-match "\\`/repos/[^/]+/[^/]+/issues/[0-9]+/comments\\'" path))
      (let ((mode (niwa-github-fixture-post-mode fixture)))
        (cond
         ((integerp mode) (niwa-github-test--reply proc mode '(:message "refused")))
         (t (push (plist-get (json-parse-string body :object-type 'plist) :body)
                  (niwa-github-fixture-posts fixture))
            (if (eq mode 'drop-ack) (delete-process proc)
              (niwa-github-test--reply proc 201 '(:id 9000)))))))
     (t (niwa-github-test--reply proc 404 '(:message "Not Found"))))))

(defun niwa-github-test--filter (fixture proc chunk)
  "Accumulate CHUNK on PROC; serve FIXTURE once the request is complete."
  (let* ((buf (concat (process-get proc :buf) chunk))
         (end (string-match "\r\n\r\n" buf)))
    (process-put proc :buf buf)
    (when end
      (let* ((head (substring buf 0 end))
             (len (if (string-match "Content-Length: \\([0-9]+\\)" head)
                      (string-to-number (match-string 1 head)) 0))
             (start (+ end 4)))
        (when (>= (length buf) (+ start len))
          (process-put proc :buf nil)
          (string-match "\\`\\([A-Z]+\\) \\([^ ]+\\)" head)
          (let ((method (match-string 1 head)) (path (match-string 2 head))
                (auth (and (string-match "^Authorization: \\(.*?\\)\r?$" head)
                           (match-string 1 head))))
            (push (list method path auth) (niwa-github-fixture-requests fixture))
            (if (equal auth (concat "Bearer " niwa-github-test-token))
                (niwa-github-test--route fixture proc method path
                                         (substring buf start (+ start len)))
              (niwa-github-test--reply proc 401 '(:message "Bad credentials")))))))))

(defmacro niwa-github-test--with-fixture (&rest body)
  "Run BODY with `fixture' bound to a running loopback GitHub server."
  (declare (indent 0) (debug t))
  `(let* ((fixture (make-niwa-github-fixture))
          (server (make-network-process
                   :name "niwa-github-fixture" :server t :host "127.0.0.1"
                   :service t :family 'ipv4 :noquery t :coding 'utf-8-unix
                   :filter (lambda (proc chunk)
                             (niwa-github-test--filter fixture proc chunk)))))
     (setf (niwa-github-fixture-process fixture) server
           (niwa-github-fixture-port fixture) (process-contact server :service))
     (unwind-protect (progn ,@body)
       (delete-process server)
       (dolist (p (process-list))
         (when (or (string-prefix-p "niwa-github-fixture" (process-name p))
                   (equal "127.0.0.1" (process-name p)))
           (delete-process p))))))

(defun niwa-github-test--add-comment (fixture id login body &optional issue repo)
  "Add comment ID by LOGIN with BODY to ISSUE (default 7) of REPO in FIXTURE."
  (push (list :id id :repo (or repo "acme/editor") :issue (or issue 7)
              :login login :body body)
        (niwa-github-fixture-comments fixture)))

(provide 'niwa-github-test-support)
;;; niwa-github-test-support.el ends here
