(import (chezscheme) (test) (libpq) (support))

(define slow-settings
  (cons* '("host" . "slow.test") (cons "port" port)
    (remp (lambda (s) (member (car s) '("host" "hostaddr" "port"))) tcp-settings)))

(test "a slow name lookup is waited for"
  (let ([start (now)])
    (with-connection-to slow-settings (lambda (c) (check-equal? "1" (pg-value c "select 1"))))
    (check (< 2900 (milliseconds-since start) 6000))))

(test "giving up during a name lookup is at once, and other threads collect meanwhile"
  (let* ([c (make-pg-connection slow-settings)] [start (now)]
         [wait (spawn (lambda () (guard (x [(pg-abandoned-error? x) x]) (pg-connect! c))))])
    (sleep-milliseconds 200)
    (full-collect)
    (pg-abandon! c)
    (check (pg-abandoned-error? (wait)))
    (check (< (milliseconds-since start) 1000))
    (sleep-milliseconds 3200)
    (check-equal? "#<pg-connection closed>" (format "~s" c))))

(test "connect_timeout ends a name lookup too, wherever it is set"
  (define (times-out settings)
    (let ([start (now)])
      (check-raises pg-connection-error? (pg-open settings))
      (check (< 900 (milliseconds-since start) 2500))))
  (times-out (cons '("connect_timeout" . 1) slow-settings))
  (times-out (format "postgresql://tester@slow.test:~a/postgres?connect_timeout=1" port))
  (with-variables '(("PGCONNECT_TIMEOUT" . "1")) (lambda () (times-out slow-settings))))
