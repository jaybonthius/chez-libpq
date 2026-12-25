(import (chezscheme) (test) (libpq) (support))

(define c (connect))
(define other (connect))
(pg-execute-script c "drop table if exists tx; create table tx(a int primary key, b int unique deferrable initially deferred)")

(define (rows) (map (lambda (row) (vector-ref row 0)) (pg-rows other "select a from tx order by a")))
(define (insert! a) (pg-execute c "insert into tx values ($1, $1)" a))

(test "the status follows the transaction"
  (check-equal? 'idle (pg-transaction-status c))
  (pg-begin c)
  (check-equal? 'open (pg-transaction-status c))
  (check-raises pg-error? (pg-execute c "select 1/0"))
  (check-equal? 'failed (pg-transaction-status c))
  (check-raises (pg-error-with-state? "25P02") (pg-execute c "select 1"))
  (pg-rollback c)
  (check-equal? 'idle (pg-transaction-status c)))

(test "a transaction commits when its procedure returns, with every value"
  (check-equal? '(1 2)
    (call-with-values
      (lambda () (pg-call-with-transaction c (lambda () (insert! 1) (check-equal? '() (rows)) (values 1 2))))
      list))
  (check-equal? '("1") (rows)))

(test "a raise rolls back, whatever is raised, and the same object goes on"
  (check-equal? 'stop
    (guard (x [(symbol? x) x])
      (pg-call-with-transaction c (lambda () (insert! 2) (raise 'stop)))))
  (check-raises pg-constraint-error?
    (pg-call-with-transaction c (lambda () (insert! 2) (insert! 2))))
  (check-raises pg-constraint-error?
    (pg-call-with-transaction c (lambda () (pg-execute c "insert into tx values (2, 1)"))))
  (check-equal? 'idle (pg-transaction-status c))
  (check-equal? '("1") (rows)))

(test "a raise from a row's procedure ends the statement and rolls back"
  (check-equal? 'stop
    (guard (x [(symbol? x) x])
      (pg-call-with-transaction c
        (lambda ()
          (insert! 2)
          (pg-for-each (lambda (i) (raise 'stop)) c "select generate_series(1, 100000000)")))))
  (check-equal? 'idle (pg-transaction-status c))
  (check-equal? '("1") (rows)))

(test "ending rows early leaves a transaction open only when the statement was already done"
  (define (end-early how rows)
    (pg-begin c)
    (how (format "select generate_series(1, ~a)" rows))
    (let ([status (pg-transaction-status c)])
      (pg-rollback c)
      status))
  (define (by-page sql) (check-equal? #f (pg-query-pages (lambda (page) #f) c sql)))
  (define (by-raise sql)
    (guard (x [(symbol? x) (void)]) (pg-for-each (lambda (i) (raise 'stop)) c sql)))
  (for-each
    (lambda (how)
      (check-equal? 'open (end-early how 300))
      (check-equal? 'failed (end-early how 10000000)))
    (list by-page by-raise)))

(test "a warning that reaches the transaction rolls it back, and one handled inside does not"
  (check-raises warning? (pg-call-with-transaction c (lambda () (insert! 2) (raise-continuable (make-warning)))))
  (check-equal? '("1") (rows))
  (pg-call-with-transaction c
    (lambda ()
      (with-exception-handler (lambda (x) 'on) (lambda () (raise-continuable (make-warning)) (insert! 2)))))
  (check-equal? '("1" "2") (rows)))

(test "a transaction inside another is undone alone"
  (pg-call-with-transaction c
    (lambda ()
      (insert! 3)
      (guard (x [(pg-constraint-error? x) (void)])
        (pg-call-with-transaction c (lambda () (insert! 4) (insert! 4))))
      (check-equal? 'open (pg-transaction-status c))
      (pg-call-with-transaction c (lambda () (insert! 5)))))
  (check-equal? '("1" "2" "3" "5") (rows)))

(test "a failure the procedure hides is not taken for a commit"
  (check-raises (pg-error-with-state? "25P02")
    (pg-call-with-transaction c
      (lambda ()
        (insert! 6)
        (guard (x [(pg-error? x) (void)]) (insert! 6)))))
  (check-equal? 'idle (pg-transaction-status c))
  (pg-begin c)
  (check-raises pg-error? (pg-execute c "select 1/0"))
  (check-raises (pg-error-with-state? "25P02") (pg-commit c))
  (check-equal? '("1" "2" "3" "5") (rows)))

(test "options choose the isolation and the access, and only for an outermost transaction"
  (define (settings)
    (map (lambda (name) (pg-value c "select current_setting($1)" name))
         '("transaction_isolation" "transaction_read_only" "transaction_deferrable")))
  (check-equal? '("serializable" "on" "on")
    (pg-call-with-transaction c settings (pg-transaction-options serializable read-only deferrable)))
  (check-equal? '("repeatable read" "off" "off")
    (pg-call-with-transaction c settings (pg-transaction-options repeatable-read read-write)))
  (check-raises (pg-error-with-state? "25006")
    (pg-call-with-transaction c (lambda () (insert! 9)) (pg-transaction-options read-only)))
  (check-raises assertion-violation?
    (pg-begin c (pg-transaction-options serializable read-committed)))
  (check-raises assertion-violation? (pg-begin c '(read-only)))
  (check-raises assertion-violation?
    (pg-call-with-transaction c
      (lambda () (pg-call-with-transaction c void (pg-transaction-options read-only)))))
  (check-equal? 'idle (pg-transaction-status c)))

(test "a transaction whose connection is given up raises what gave it up"
  (let* ([d (connect)] [process (pg-value d "select pg_backend_pid()")])
    (check-raises pg-abandoned-error?
      (pg-call-with-transaction d
        (lambda ()
          (pg-execute d "insert into tx values (10, 10)")
          (fork-thread (lambda () (wait-until-running other "%as unfinished") (pg-abandon! d)))
          (pg-execute d "select pg_sleep(60) as unfinished"))))
    ;; It holds a lock on the table until it notices.
    (pg-execute other "select pg_terminate_backend($1::int)" process)
    (wait-until-gone other process)
    (check-equal? '("1" "2" "3" "5") (rows))))

(pg-execute c "drop table tx")
(pg-close other)
(pg-close c)
