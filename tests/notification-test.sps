(import (chezscheme) (test) (libpq) (support))

(define c (connect))
(define other (connect))
(pg-execute c "listen orders")

(define (contents n) (and n (list (pg-notification-channel n) (pg-notification-payload n))))

(test "a notification has its channel, payload and sender"
  (pg-execute other "notify orders, 'shipped 7 東'")
  (let ([n (pg-wait-notification c)])
    (check-equal? '("orders" "shipped 7 東") (contents n))
    (check-equal? (pg-value other "select pg_backend_pid()") (number->string (pg-notification-process n)))))

(test "those that came during other statements are kept, in order"
  (do ([i 0 (+ i 1)]) ((= i 5)) (pg-execute other "select pg_notify('orders', $1)" i))
  (pg-value c "select 1")
  (do ([i 0 (+ i 1)]) ((= i 5))
    (check-equal? (number->string i) (pg-notification-payload (pg-wait-notification c 1000))))
  (check-equal? #f (pg-wait-notification c 0)))

(test "a wait ends when a notification comes, when its time is up, or on an interrupt"
  (let ([wait (spawn (lambda () (pg-wait-notification c)))])
    (sleep-milliseconds 100)
    (pg-execute other "notify orders")
    (check-equal? '("orders" "") (contents (wait))))
  (let ([start (now)])
    (check-equal? #f (pg-wait-notification c 200))
    (check (<= 200 (milliseconds-since start))))
  (do ([i 0 (+ i 1)]) ((= i 100))
    (let ([wait (spawn (lambda () (pg-wait-notification c)))])
      (wait-for-state c "in-use")
      (check-equal? #t (pg-interrupt c))
      (check-equal? #f (wait))))
  (check-equal? #f (pg-interrupt c))
  (check-equal? #f (pg-wait-notification c 10))
  (check-equal? "1" (pg-value c "select 1")))

(test "a wait on a connection given up or lost raises"
  (let ([wait (spawn (lambda () (guard (x [(pg-abandoned-error? x) x]) (pg-wait-notification c))))])
    (wait-for-state c "in-use")
    (pg-abandon! c)
    (check (pg-abandoned-error? (wait))))
  (let* ([d (connect)] [process (pg-value d "select pg_backend_pid()")]
         [wait (spawn (lambda () (guard (x [(pg-connection-error? x) x]) (pg-wait-notification d))))])
    (wait-for-state d "in-use")
    (pg-execute other "select pg_terminate_backend($1::int)" process)
    (check (pg-connection-error? (wait)))
    (check-raises pg-connection-error? (pg-value d "select 1"))
    (pg-close d)))

(pg-close other)
