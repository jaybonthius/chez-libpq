(import (chezscheme) (test) (libpq) (support))

(define watcher (connect))

(define (interrupts settings)
  (let* ([c (pg-open settings)]
         [wait (spawn (lambda ()
                        (guard (x [(pg-interrupt-error? x) x])
                          (pg-execute c "select pg_sleep(20) as interrupted"))))])
    (wait-until-running watcher "%as interrupted")
    (let ([start (now)])
      (check-equal? #t (pg-interrupt c))
      (check (pg-interrupt-error? (wait)))
      (check (< (milliseconds-since start) 1000)))
    (check-equal? "1" (pg-value c "select 1"))
    (pg-close c)))

(test "an interrupt ends a running statement from another thread, and the connection goes on"
  (interrupts local-settings)
  (interrupts (tcp-with '("sslmode" . "require")))
  (interrupts (tcp-with '("sslmode" . "disable"))))

(test "an interrupt with nothing running does nothing"
  (let ([c (connect)])
    (check-equal? #f (pg-interrupt c))
    (check-equal? "1" (pg-value c "select 1"))
    (pg-close c)
    (check-equal? #f (pg-interrupt c))))

(test "a statement started right after an interrupt returned is left alone"
  (let ([c (connect)])
    (do ([i 0 (+ i 1)]) ((= i 100))
      (let ([wait (spawn (lambda ()
                           (guard (x [(pg-interrupt-error? x) x])
                             (pg-value c "select pg_sleep(0.002)"))))])
        (sleep-milliseconds (modulo i 4))
        (pg-interrupt c)
        (wait)
        (check-equal? "1" (pg-value c "select 1"))))
    (pg-close c)))

(test "an interrupt ends rows on their way"
  (let ([c (connect)] [n 0])
    (check-raises pg-interrupt-error?
      (pg-for-each
        (lambda (i)
          (set! n (+ n 1))
          (when (= n 1000) (check-equal? #t (pg-interrupt c))))
        c "select generate_series(1, 1000000000)"))
    (check-equal? "1" (pg-value c "select 1"))
    (pg-close c)))

(test "an interrupted statement in a transaction fails it"
  (let ([c (connect)])
    (pg-begin c)
    (let ([wait (spawn (lambda () (guard (x [(pg-interrupt-error? x) x]) (pg-execute c "select pg_sleep(20) as inside"))))])
      (wait-until-running watcher "%as inside")
      (pg-interrupt c)
      (check (pg-interrupt-error? (wait))))
    (check-equal? 'failed (pg-transaction-status c))
    (pg-rollback c)
    (pg-close c)))

(define (gone? process)
  (let loop ([tries 0])
    (cond
      [(equal? "0" (pg-value watcher "select count(*) from pg_stat_activity where pid = $1::int" process)) #t]
      [(= tries 300) #f]
      [else (sleep-milliseconds 10) (loop (+ tries 1))])))

(define (process-of c) (pg-value c "select pg_backend_pid()"))

(test "giving a connection up ends a wait at once"
  (let* ([c (connect)]
         [wait (spawn (lambda () (guard (x [(pg-abandoned-error? x) x]) (pg-execute c "select pg_sleep(1) as given_up"))))])
    (wait-until-running watcher "%as given_up")
    (let ([start (now)])
      (pg-abandon! c)
      (check (pg-abandoned-error? (wait)))
      (check (< (milliseconds-since start) 100)))
    (check-raises pg-abandoned-error? (pg-value c "select 1"))
    (check-raises pg-abandoned-error? (pg-transaction-status c))
    (check-raises pg-abandoned-error? (pg-call-with-transaction c void))
    (check-raises pg-abandoned-error? (pg-connect! c))
    (check-equal? #f (pg-interrupt c))
    (pg-abandon! c)
    (pg-close c)))

(test "giving a connection up raises the same condition between statements as during one"
  (do ([i 0 (+ i 1)]) ((= i 200))
    (let* ([c (connect)]
           [wait (spawn (lambda ()
                          (guard (x [#t x])
                            (let loop () (pg-value c "select 1") (loop)))))])
      (sleep (make-time 'time-duration (* 37000 (modulo i 50)) 0))
      (pg-abandon! c)
      (check (pg-abandoned-error? (wait)))))
  (let ([c (make-pg-connection local-settings)])
    (pg-abandon! c)
    (check-raises pg-abandoned-error? (pg-connect! c)))
  (let ([c (connect)])
    (pg-close c)
    (pg-abandon! c)
    (check-raises assertion-violation? (pg-value c "select 1"))))

(test "a row's procedure may give the connection up"
  (let ([c (connect)] [n 0])
    (check-raises pg-abandoned-error?
      (pg-for-each (lambda (i) (set! n (+ n 1)) (pg-abandon! c)) c "select generate_series(1, 100000000)"))
    (check (<= 1 n 200))))

(test "a connection given up while idle is closed at once"
  (let* ([c (connect)] [process (process-of c)])
    (pg-begin c)
    (pg-abandon! c)
    (check (gone? process))))

(test "a connection whose user a continuation took away is ended for the server when given up"
  (let* ([c (connect)] [process (process-of c)])
    (call/cc
      (lambda (leave)
        (pg-for-each (lambda (i) (leave i)) c "select generate_series(1, 100000000)")))
    (check-raises assertion-violation? (pg-value c "select 1"))
    (pg-abandon! c)
    (check (gone? process))))

(define relay-port (port-after 1))
(define relay (start-relay relay-port port))

(test "an interrupt that comes late does not reach the next statement, which waits for it"
  (let* ([c (pg-open (tcp-with (cons "port" relay-port)))]
         [first (spawn (lambda () (pg-value c "select 'first' from pg_sleep(0.5) as going")))])
    (wait-until-running watcher "%as going")
    (relay "hold")
    (let ([interrupt (spawn (lambda () (pg-interrupt c)))])
      (check-equal? "first" (first))
      (let ([second (spawn (lambda () (pg-value c "select 'second' from pg_sleep(0.5)")))])
        (sleep-milliseconds 200)
        (check-equal? "0" (pg-value watcher "select count(*) from pg_stat_activity where query like '%second%' and pid <> pg_backend_pid()"))
        (relay "pass")
        (check-equal? "second" (second))
        (check-equal? #t (interrupt))))
    (pg-close c)))

(test "with the network gone an interrupt waits, and giving up ends both"
  (let* ([c (pg-open (tcp-with (cons "port" relay-port)))]
         [wait (spawn (lambda () (guard (x [(pg-abandoned-error? x) x]) (pg-execute c "select pg_sleep(20) as cut_off"))))])
    (wait-until-running watcher "%as cut_off")
    (relay "silent")
    (let ([interrupt (spawn (lambda () (pg-interrupt c)))] [start (now)])
      (sleep-milliseconds 200)
      (pg-abandon! c)
      (check (pg-abandoned-error? (wait)))
      (check-equal? #f (interrupt))
      (check (< (milliseconds-since start) 600)))
    (relay "cut")
    (relay "pass")))

(test "connect_timeout ends an interrupt that gets no answer, which raises"
  (let* ([c (pg-open (tcp-with (cons "port" relay-port) '("connect_timeout" . 1)))]
         [wait (spawn (lambda () (guard (x [(pg-connection-error? x) x]) (pg-execute c "select pg_sleep(20) as late"))))])
    (wait-until-running watcher "%as late")
    (relay "silent")
    (let ([start (now)])
      (check-raises pg-error? (pg-interrupt c))
      (check (< 900 (milliseconds-since start) 3000)))
    (pg-abandon! c)
    (wait)
    (relay "cut")
    (relay "pass")))

(relay #f)
(pg-close watcher)
