(import (chezscheme) (test) (libpq) (support))

(define (start-allocating)
  (let* ([stop? #f]
         [wait (spawn
                 (lambda ()
                   (let loop ([longest 0] [last (now)])
                     (if stop?
                         longest
                         (begin
                           (make-vector 10000 0)
                           (collect-rendezvous)
                           (let ([step (milliseconds-since last)]) (loop (max longest step) (now))))))))])
    (lambda () (set! stop? #t) (wait))))

(define (pause-during thunk)
  (let ([stop (start-allocating)])
    (thunk)
    (stop)))

(define c (connect))
(define relay-port (port-after 1))
(define relay (start-relay relay-port port))

(test "other threads collect while one waits for the server"
  (check (< (pause-during (lambda () (pg-execute c "select pg_sleep(1)"))) 500))
  (check (< (pause-during (lambda () (pg-wait-notification c 1000))) 500))
  (relay "silent")
  (check
    (< (pause-during
         (lambda ()
           (check-raises pg-connection-error?
             (pg-open (tcp-with (cons "port" relay-port) '("connect_timeout" . 1))))))
       500))
  (relay "pass"))

(test "connections in many threads work at once, over collections"
  (let ([stop (start-allocating)])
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
(pg-close c)
