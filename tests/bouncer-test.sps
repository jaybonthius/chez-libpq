(import (chezscheme) (test) (libpq) (support))

(define bouncer-folder (string-append folder "/bouncer"))
(define bouncer-port (port-after 3))
(define (file name) (string-append bouncer-folder "/" name))

(define (write-file name text)
  (call-with-output-file (file name) (lambda (p) (display text p)) 'truncate))

(mkdir bouncer-folder #o700)
(write-file "users" "\"tester\" \"pencil 7\"\n")
(write-file "pgbouncer.ini"
  (format "[databases]\npostgres = host=~a/socket port=~a user=tester password='pencil 7'\n[pgbouncer]\nlisten_addr = 127.0.0.1\nlisten_port = ~a\nunix_socket_dir = ~a\nauth_type = scram-sha-256\nauth_file = ~a\npool_mode = transaction\ndefault_pool_size = 2\nlogfile = ~a\npidfile = ~a\n"
    folder port bouncer-port bouncer-folder (file "users") (file "log") (file "pid")))
(shell "~a -q -d ~a" (getenv "PGBOUNCER") (file "pgbouncer.ini"))

(define settings
  (append (list (cons "host" bouncer-folder) (cons "port" bouncer-port)) (cddr local-settings)))
(define watcher (connect))

(define (connect-when-up tries)
  (guard (x [(and (pg-connection-error? x) (> tries 0))
             (sleep-milliseconds 50)
             (connect-when-up (- tries 1))])
    (pg-open settings)))

(define a (connect-when-up 100))
(define b (pg-open settings))

(test "statements, values, errors and streams work through a transaction pool"
  (check-equal? '("7" #f "naïve") (vector->list (pg-row a "select $1::int, $2::text, $3::text" 7 #f "naïve")))
  (check-raises (pg-error-with-state? "42703") (pg-value a "select nosuch"))
  (check-equal? 10000 (pg-fold (lambda (n i) (+ n 1)) 0 a "select generate_series(1, 10000)"))
  (check-equal? 'stop
    (guard (x [(symbol? x) x])
      (pg-for-each (lambda (i) (raise 'stop)) a "select generate_series(1, 100000000)")))
  (check-equal? "1" (pg-value a "select 1"))
  (check-equal? '("SELECT 1" "SELECT 1") (pg-execute-script a "select 1; select 2"))
  (let ([rows '()])
    (check-equal? "COPY 2"
      (pg-copy-out (lambda (row) (set! rows (cons (utf8->string row) rows))) a "copy (values (1), (2)) to stdout"))
    (check-equal? '("2\n" "1\n") rows)))

(test "the pool tells what it is, when it is new enough"
  (let ([mode (pg-server-setting a "pgbouncer.pool_mode")])
    (check (or (not mode) (equal? mode "transaction")))))

(test "a transaction keeps its server process, and commits or rolls back"
  (pg-execute watcher "create table bounced(a int)")
  (pg-call-with-transaction a
    (lambda ()
      (let ([process (pg-value a "select pg_backend_pid()")])
        (pg-execute a "insert into bounced values (1)")
        (pg-value b "select 1")
        (check-equal? process (pg-value a "select pg_backend_pid()")))))
  (guard (x [(symbol? x) x])
    (pg-call-with-transaction a (lambda () (pg-execute a "insert into bounced values (2)") (raise 'stop))))
  (check-equal? "1" (pg-value watcher "select count(*) from bounced"))
  (pg-execute watcher "drop table bounced"))

(test "an interrupt ends its own connection's statement and no other's"
  (do ([i 0 (+ i 1)]) ((= i 10))
    (let ([ended (spawn (lambda () (guard (x [(pg-interrupt-error? x) x]) (pg-execute a "select pg_sleep(20) as a_waits"))))]
          [left (spawn (lambda () (pg-value b "select 'done' from pg_sleep(0.3)")))])
      (wait-until-running watcher "%as a_waits")
      (check-equal? #t (pg-interrupt a))
      (check (pg-interrupt-error? (ended)))
      (check-equal? "1" (pg-value a "select 1"))
      (check-equal? "done" (left)))))

(pg-close a)
(pg-close b)
(pg-close watcher)
