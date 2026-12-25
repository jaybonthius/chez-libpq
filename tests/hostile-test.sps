(import (chezscheme) (test) (libpq) (support))

(define watcher (connect))

(define (terminate! process) (pg-execute watcher "select pg_terminate_backend($1::int)" process))
(define (process-of c) (pg-value c "select pg_backend_pid()"))

(define (lost? x) (and (pg-connection-error? x) (not (pg-abandoned-error? x))))

(test "a server process that ends during a result raises a lost connection"
  (let* ([c (connect)] [process (process-of c)] [n 0])
    (check-raises lost?
      (pg-for-each
        (lambda (i) (set! n (+ n 1)) (when (= n 1000) (terminate! process)))
        c "select generate_series(1, 1000000000)"))
    (check (>= n 1000))
    (check-raises lost? (pg-value c "select 1"))
    (check-equal? 'unknown (pg-transaction-status c))
    (check-equal? #f (pg-interrupt c))
    (pg-close c)))

(test "a server process that ends while its connection is idle is noticed at the next statement"
  (let* ([c (connect)] [process (process-of c)])
    (pg-begin c)
    (terminate! process)
    (sleep-milliseconds 100)
    (check-raises lost? (pg-value c "select 1"))
    (check-raises lost? (pg-value c "select 1"))
    (pg-close c)))

(define relay-port (port-after 1))
(define relay (start-relay relay-port port))
(define relayed (tcp-with (cons "port" relay-port) '("sslmode" . "disable")))

(test "a connection cut anywhere in a result raises, with no wrong row"
  (do ([limit 1 (+ limit 997)]) ((> limit 60000))
    (let ([c (pg-open relayed)] [n 0])
      (relay (format "limit ~a" limit))
      (check-raises lost?
        (pg-for-each
          (lambda (i text)
            (set! n (+ n 1))
            (unless (and (equal? i (number->string n)) (equal? text (make-string 50 #\x)))
              (errorf 'test "wrong row ~a" i)))
          c "select i, repeat('x', 50) from generate_series(1, 100000) i"))
      (pg-close c))))

(test "a connection cut while the statement runs, or in a transaction, raises"
  (let* ([c (pg-open relayed)]
         [wait (spawn (lambda ()
                        (guard (x [(lost? x) x])
                          (pg-call-with-transaction c
                            (lambda () (pg-execute c "select pg_sleep(20) as to_cut"))))))])
    (wait-until-running watcher "%as to_cut")
    (relay "cut")
    (check (lost? (wait)))
    (pg-close c)))

(test "a connection cut during a copy raises"
  (let ([c (pg-open relayed)] [n 0])
    (pg-execute c "create temp table t(a text)")
    (check-raises lost?
      (pg-copy-in
        (lambda ()
          (set! n (+ n 1))
          (when (= n 100) (relay "cut"))
          (and (< n 100000) (string->utf8 (string-append (make-string 1000 #\x) "\n"))))
        c "copy t from stdin"))
    (pg-close c))
  (let ([c (pg-open relayed)] [n 0])
    (check-raises lost?
      (pg-copy-out (lambda (row) (set! n (+ n 1)) (when (= n 100) (relay "cut"))) c
        "copy (select generate_series(1, 100000000)) to stdout"))
    (pg-close c)))

(relay #f)

(test "a server that is killed raises, and none is there to connect to"
  (let* ([own (string-append folder "/own")] [own-port (port-after 2)]
         [settings (append (list (cons "host" (string-append own "/socket")) (cons "port" own-port)) (cddr local-settings))])
    (shell "tests/server.sh init ~a ~a && tests/server.sh start ~a ~a" own own-port own own-port)
    (let ([c (pg-open settings)] [n 0])
      (check-raises lost?
        (pg-for-each
          (lambda (i)
            (set! n (+ n 1))
            (when (= n 1000) (shell "tests/server.sh kill ~a ~a" own own-port)))
          c "select generate_series(1, 1000000000)"))
      (pg-close c)
      (check-raises pg-connection-error? (pg-open settings)))))

(test "a procedure that raises ends a long statement at once, and the connection goes on"
  (let ([c (connect)] [start (now)])
    (do ([i 0 (+ i 1)]) ((= i 20))
      (check-equal? i
        (guard (x [(number? x) x])
          (pg-for-each (lambda (row) (raise i)) c "select generate_series(1, 1000000000)")))
      (check-equal? "1" (pg-value c "select 1")))
    (check (< (milliseconds-since start) 5000))
    (pg-close c)))

(test "a handler that returns to the row's procedure lets the rows go on"
  (let ([c (connect)])
    (check-equal? 1500
      (with-exception-handler
        (lambda (x) 1)
        (lambda ()
          (pg-fold (lambda (n i) (+ n (raise-continuable (make-message-condition "one")))) 0 c
            "select generate_series(1, 1500)"))))
    (pg-close c)))

(test "a very large cell"
  (let* ([c (connect)] [n (* 200 1024 1024)] [r (pg-query c "select repeat('x', $1::int), 'after'" n)])
    (check-equal? n (bytevector-length (pg-result-bytes r 0 0)))
    (check-equal? "after" (pg-result-ref r 0 1))
    (pg-close c)))

(test "one connection used by many threads at once is refused to all but one"
  (let ([c (connect)] [refused 0] [answered 0] [m (make-mutex)])
    (for-each (lambda (wait) (wait))
      (map (lambda (i)
             (spawn
               (lambda ()
                 (do ([k 0 (+ k 1)]) ((= k 200))
                   (guard (x [(assertion-violation? x) (with-mutex m (set! refused (+ refused 1)))])
                     (check-equal? (number->string k) (pg-value c "select $1::int" k))
                     (with-mutex m (set! answered (+ answered 1))))))))
           (iota 8)))
    (check-equal? 1600 (+ refused answered))
    (check (> answered 0))
    (check-equal? "1" (pg-value c "select 1"))
    (pg-close c)))

(test "giving up, interrupting and closing race with statements without harm"
  (do ([i 0 (+ i 1)]) ((= i 150))
    (let* ([c (connect)]
           [wait (spawn (lambda ()
                          (guard (x [(or (pg-error? x) (assertion-violation? x)) #t])
                            (let loop () (pg-execute c "select generate_series(1, 2000)") (loop)))))]
           [interrupt (spawn (lambda () (guard (x [(pg-error? x) #t]) (pg-interrupt c))))])
      (sleep-milliseconds (modulo i 5))
      (pg-abandon! c)
      (wait)
      (interrupt)
      (pg-close c))))

(pg-close watcher)
