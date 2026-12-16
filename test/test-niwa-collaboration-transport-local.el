;;; test-niwa-collaboration-transport-local.el --- Local browser transport -*- lexical-binding: t; -*-

;;; Commentary:

;; Exercise sealed traffic through real loopback sockets and force a close
;; inside challenge delivery at the server callback boundary.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'cl-lib)
(require 'websocket)
(require 'niwa-browser-server)
(require 'niwa-collaboration-transport)
(require 'niwa-collaboration-relay-test-support
         (file-name-concat
          (file-name-directory (or load-file-name buffer-file-name))
          "niwa-collaboration-relay-test-support"))


(niwa-deftest niwa-collaboration--transport-set-primary
  (:doc "detaching and replacing the relay preserves other subs and never stops it")
  (let* ((primary (list :state 'open))
         (mux (niwa-collaboration--transport-multiplex nil))
         (sub (list 1 :transport (list :state 'down))))
    (should-not (plist-get mux :subs))
    (should-not (niwa-collaboration--transport-primary mux))
    (should (eq primary (niwa-collaboration--transport-primary primary)))
    (plist-put mux :subs (list sub))
    (niwa-collaboration--transport-set-primary mux primary)
    (should (eq primary (niwa-collaboration--transport-primary mux)))
    (should (equal '(0 1) (mapcar #'car (plist-get mux :subs))))
    (niwa-collaboration--transport-set-primary mux nil)
    (should-not (niwa-collaboration--transport-primary mux))
    (should (equal (list sub) (plist-get mux :subs)))
    (should (eq 'open (plist-get primary :state)))))

(niwa-deftest niwa-collaboration--transport-local ()
  ,test
  (test)
  :doc "tabs authenticate separately and only receive their own replies plus broadcasts"
  (let* ((mux (niwa-collaboration--transport-multiplex nil))
         (key (make-string 32 ?k))
         (id "local-room-1")
         (a (1+ (ash 1 32))) (b (1+ a))
         origin first second one two controls frames)
    (cl-labels
        ((decode (frame)
           (niwa-collaboration--frame-decode
            (niwa-collaboration--unseal
             key (cdr (niwa-collaboration--envelope-unpack (websocket-frame-payload frame))))))
         (connect (callback)
           (websocket-open (concat "ws" (substring origin 4) "/r/" id "?role=guest")
                           :custom-header-alist (list (cons "Origin" origin))
                           :on-message (lambda (_ws frame) (funcall callback (decode frame)))))
         (hello (challenge nonce)
           (make-websocket-frame
            :opcode 'binary :completep t
            :payload (niwa-collaboration--envelope-pack
                      2 (niwa-collaboration--seal
                         key (json-encode (list :t "hello" :nonce nonce :seq 1
                                                :challenge challenge))))))
         (receive (peer frame)
           (push (cons peer (plist-get frame :nonce)) frames)
           (niwa-collaboration--transport-send mux peer '(:t "welcome"))))
      (unwind-protect
          (progn
            (setq origin (niwa-collaboration--transport-local
                          mux id key '(:local t :tier owner) #'receive
                          (lambda (event peer) (push (cons event peer) controls))))
            (should (niwa-collaboration--transport-open-p mux))
            (should-error (niwa-collaboration--transport-local mux id key nil nil nil))
            (should (= 1 (length (plist-get mux :subs))))
            (should (eq 'owner (plist-get (niwa-collaboration--transport-sub mux a) :tier)))
            (setq first (connect (lambda (frame) (push frame one))))
            (should (niwa-relay-test--pump (lambda () one)))
            (setq second (connect (lambda (frame) (push frame two))))
            (should (niwa-relay-test--pump (lambda () two)))
            (should (equal controls `((peer-joined . ,b) (peer-joined . ,a))))
            (should (eq t (plist-get (car one) :local)))
            (let* ((ca (plist-get (pop one) :challenge))
                   (cb (plist-get (pop two) :challenge))
                   (message (hello ca "first")))
              (should-not (equal ca cb))
              ;; Both envelopes claim peer 2.  Socket identity wins.
              (websocket-send first message)
              (should (niwa-relay-test--pump (lambda () one)))
              (websocket-send second (hello cb "second"))
              (should (niwa-relay-test--pump (lambda () two)))
              (websocket-send first message)
              (should (niwa-relay-test--pump (lambda () (cdr one))))
              (should (equal "notice" (plist-get (pop one) :t))))
            (should (equal frames `((,b . "second") (,a . "first"))))
            (should (equal one '((:t "welcome" :nonce "first"))))
            (should (equal two '((:t "welcome" :nonce "second"))))
            (should-not (niwa-collaboration--transport-control mux '(:t "push")))
            (should-error (niwa-collaboration--transport-send mux 0 '(:t "welcome")))
            (should (niwa-collaboration--transport-send mux 0 '(:t "status")))
            (should (niwa-relay-test--pump (lambda () (and (cdr one) (cdr two)))))
            (should (equal '(:t "status") (pop one)))
            (should (equal '(:t "status") (pop two)))
            (websocket-close first)
            (should (niwa-relay-test--pump (lambda () (assq 'peer-left controls))))
            (should-not (niwa-collaboration--transport-send mux a '(:t "notice")))
            (should (niwa-collaboration--transport-remove-sub mux 1 '(:t "bye")))
            (should (niwa-relay-test--pump (lambda () (cdr two))))
            (should (equal '(:t "bye") (pop two)))
            (should (equal controls `((peer-left . ,b) (peer-left . ,a)
                                      (peer-joined . ,b) (peer-joined . ,a))))
            (should-not (niwa-collaboration--transport-open-p mux)))
        (niwa-collaboration--transport-stop mux)
        (dolist (ws (list first second))
          (when (websocket-openp ws) (delete-process (websocket-conn ws)))))))

  :doc "a close during challenge cannot overtake join, leak controls or revive a stopped sub"
  (let* ((primary (list :state 'open :ws 'relay))
         (mux (niwa-collaboration--transport-multiplex primary))
         (ws (websocket-inner-create :url "/local" :conn 'tab :server-p t))
         (peer (1+ (ash 1 32)))
         open close receive events sent unregistered)
    (cl-letf (((symbol-function 'niwa-browser-server-register)
               (lambda (_id join message leave)
                 (setq open join receive message close leave) "http://127.0.0.1:1234"))
              ((symbol-function 'niwa-browser-server-unregister)
               (lambda (id) (push id unregistered)))
              ((symbol-function 'websocket-openp) #'always)
              ((symbol-function 'websocket-send-text) (lambda (socket _) (push socket sent)))
              ((symbol-function 'process-send-string)
               (lambda (conn bytes)
                 (push (list conn (logand #x80 (aref bytes 1))) sent)
                 (funcall close ws))))
      (niwa-collaboration--transport-local
       mux "local-room-2" (make-string 32 ?k) nil #'ignore
       (lambda (event p) (push (cons event p) events)))
      (funcall open ws)
      (funcall close ws)
      (funcall receive ws (make-websocket-frame :opcode 'text :payload "{}" :completep t))
      (should (equal events `((peer-left . ,peer) (peer-joined . ,peer))))
      (should-not (niwa-collaboration--transport-control mux (list :t "push-state" :peer peer)))
      (should (niwa-collaboration--transport-control mux '(:t "push")))
      (should (equal sent '(relay (tab 0))))
      (niwa-collaboration--transport-set-primary mux nil)
      (niwa-collaboration--transport-stop mux)
      (niwa-collaboration--transport-stop mux)
      (funcall open ws)
      (should (equal '("local-room-2") unregistered))
      (should (= 2 (length events)))))

  :doc "an unauthenticated first message releases the tab without dispatch"
  (let ((mux (niwa-collaboration--transport-multiplex nil))
        frames controls ws)
    (unwind-protect
        (let ((origin (niwa-collaboration--transport-local
                       mux "local-room-3" (make-string 32 ?k) nil
                       (lambda (_peer frame) (push frame frames))
                       (lambda (event _peer) (push event controls)))))
          (setq ws (websocket-open
                    (concat "ws" (substring origin 4) "/r/local-room-3?role=guest")
                    :custom-header-alist (list (cons "Origin" origin))
                    :on-message (lambda (socket _challenge)
                                  (websocket-send socket (make-websocket-frame
                                                          :opcode 'binary :completep t
                                                          :payload "not sealed")))))
          (should (niwa-relay-test--pump (lambda () (memq 'peer-left controls))))
          (should (equal '(peer-left peer-joined) controls))
          (should-not frames))
      (niwa-collaboration--transport-stop mux)
      (when (websocket-openp ws) (delete-process (websocket-conn ws))))))

(niwa-deftest niwa-collaboration--transport-peer-event
  (:doc "relay controls can release a relay peer but not one on another sub")
  (let* (seen
         (relay (list :state 'open :peers (make-hash-table :test #'eql)
                      :on-control (lambda (_event peer) (push peer seen)))))
    (dolist (peer (list 1 (1+ (ash 1 32))))
      (niwa-collaboration--transport-receive
       relay (make-websocket-frame :opcode 'text :completep t
                                   :payload (json-encode (list :t "peer-left" :peer peer)))))
    (should (equal '(1) seen))))

(provide 'test-niwa-collaboration-transport-local)
;;; test-niwa-collaboration-transport-local.el ends here
