(import (chezscheme) (test) (libpq) (support))

(define c (connect))
(define other (connect))
(define relay-port (port-after 1))
(define relay (start-relay relay-port port))

;; A thread waiting in C that kept others from collecting would hold these up
;; until its wait was over.
(define (collect-some) (do ([i 0 (+ i 1)]) ((= i 5)) (collect-rendezvous)))

(test "other threads collect while one waits for a statement"
  (pg-execute other "select pg_advisory_lock(3)")
  (pg-execute c "set lock_timeout = '30s'")
  (let ([wait (spawn (lambda () (pg-value c "select 'done' from pg_advisory_lock(3) as locked")))])
    (wait-until-running other "%as locked")
    (collect-some)
    (pg-execute other "select pg_advisory_unlock(3)")
    (check-equal? "done" (wait))))

(test "other threads collect while one waits for a notification"
  (let ([wait (spawn (lambda () (pg-wait-notification c 30000)))])
    (wait-for-state c "in-use")
    (collect-some)
    (check-equal? #t (pg-interrupt c))
    (check-equal? #f (wait))))

(test "other threads collect while one connects"
  (relay "silent")
  (let* ([d (make-pg-connection (tcp-with (cons "port" relay-port) '("connect_timeout" . 30)))]
         [wait (spawn (lambda () (guard (x [(pg-connection-error? x) x]) (pg-connect! d))))])
    (wait-for-state d "connecting")
    (collect-some)
    (check-equal? "connecting" (state-of d))
    (pg-abandon! d)
    (check (pg-abandoned-error? (wait))))
  (relay "pass"))

(define (start-collecting)
  (let* ([stop? #f]
         [wait (spawn (lambda () (let loop () (unless stop? (make-vector 10000 0) (collect-rendezvous) (loop)))))])
    (lambda () (set! stop? #t) (wait))))

(test "connections in many threads work at once, over collections"
  (let ([stop (start-collecting)])
    (for-each (lambda (wait) (wait))
      (map (lambda (i)
             (spawn
               (lambda ()
                 (let ([c (pg-open (if (even? i) local-settings tcp-settings))])
                   (do ([k 0 (+ k 1)]) ((= k 20))
                     (check-equal? 5000
                       (pg-fold
                         (lambda (n a b)
                           (check-equal? a (substring b 1 (string-length b)))
                           (+ n 1))
                         0 c "select i, 'r' || i from generate_series(1, $1::int) i" 5000)))
                   (pg-close c)))))
           (iota 8)))
    (stop)))

(test "many threads lose connections at once"
  (for-each (lambda (wait) (wait))
    (map (lambda (i)
           (spawn
             (lambda ()
               (do ([k 0 (+ k 1)]) ((= k 3000))
                 (make-pg-connection local-settings)
                 (when (= 0 (modulo k 20)) (collect-rendezvous))))))
         (iota 8)))
  (check-equal? "1" (pg-value c "select 1")))

(relay #f)
(pg-close other)
(pg-close c)
