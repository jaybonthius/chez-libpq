(import (chezscheme) (test) (libpq) (support))

(define gate (string-append folder "/lookup-gate"))
(define (open-gate!) (call-with-output-file gate (lambda (p) (void))))
(define (shut-gate!) (when (file-exists? gate) (delete-file gate)))
(putenv "LOOKUP_GATE" gate)

(define slow-settings
  (cons* '("host" . "slow.test") (cons "port" port)
    (remp (lambda (s) (member (car s) '("host" "hostaddr" "port"))) tcp-settings)))

(test "a slow name lookup is waited for"
  (let* ([c (make-pg-connection slow-settings)] [wait (spawn (lambda () (pg-connect! c)))])
    (wait-for-state c "connecting")
    (sleep-milliseconds 100)
    (check-equal? "connecting" (state-of c))
    (open-gate!)
    (wait)
    (check-equal? "1" (pg-value c "select 1"))
    (pg-close c)
    (shut-gate!)))

(test "giving up ends the wait for a name lookup that goes on, and other threads collect meanwhile"
  (let* ([c (make-pg-connection slow-settings)]
         [wait (spawn (lambda () (guard (x [(pg-abandoned-error? x) x]) (pg-connect! c))))])
    (wait-for-state c "connecting")
    (full-collect)
    (pg-abandon! c)
    (check (pg-abandoned-error? (wait)))
    (check-equal? "connecting" (state-of c))
    (open-gate!)
    (wait-for-state c "closed")
    (shut-gate!)))

(test "connect_timeout ends a name lookup too, wherever it is set"
  (define (times-out settings)
    (let ([start (now)])
      (check-raises (lambda (x) (and (pg-connection-error? x) (timed-out? x))) (pg-open settings))
      (check (<= 900 (milliseconds-since start)))))
  (times-out (cons '("connect_timeout" . 1) slow-settings))
  (times-out (format "postgresql://tester@slow.test:~a/postgres?connect_timeout=1" port))
  (with-variables '(("PGCONNECT_TIMEOUT" . "1")) (lambda () (times-out slow-settings))))

(open-gate!)
