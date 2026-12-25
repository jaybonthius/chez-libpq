(import (chezscheme) (test) (libpq) (support))

(define c (connect))

(define (error-of thunk) (guard (x [(pg-error? x) x]) (thunk) (errorf 'error-of "nothing was raised")))
(define (report-of thunk) (pg-error-report (error-of thunk)))

(pg-execute-script c
  "create temp table parent(id int primary key);
   create temp table child(id int primary key, parent int constraint has_parent references parent,
                           name text not null, size int constraint small check (size < 10));
   create domain pg_temp.positive as int constraint above_zero check (value > 0);")

(test "an error's offset is an index into the SQL text"
  (for-each
    (lambda (sql)
      (let ([x (error-of (lambda () (pg-execute c sql)))])
        (check-equal? "42703" (pg-error-sqlstate x))
        (check-equal? "nosuch" (substring sql (pg-error-offset x) (+ 6 (pg-error-offset x))))))
    '("select nosuch" "select '東京 🚀 é', nosuch, 1" "\nselect\t1,\r\n nosuch"))
  (let ([x (error-of (lambda () (pg-execute c "select 1/0")))])
    (check-equal? "22012" (pg-error-sqlstate x))
    (check-equal? #f (pg-error-offset x))
    (check-equal? "division by zero" (condition-message x))
    (check-equal? 'pg-execute (condition-who x))
    (check (not (pg-connection-error? x)))))

(test "an error's offset is right where the server counts bytes"
  (with-connection-to (append local-settings '(("dbname" . "bytes")))
    (lambda (c)
      (for-each
        (lambda (sql)
          (check-raises
            (lambda (x) (string=? "nosuch" (substring sql (pg-error-offset x) (string-length sql))))
            (pg-execute c sql)))
        '("select 'éé', nosuch" "select '東京 🚀', nosuch" "select nosuch"))
      (check-raises
        (lambda (x) (= 13 (pg-report-internal-offset (pg-error-report x))))
        (pg-execute c "do $$ begin perform 'éé', nosuch; end $$")))))

(test "an error names the schema, table, column, type and constraint it is about"
  (let ([r (report-of (lambda () (pg-execute c "insert into child values (1, 5, 'x', 1)")))])
    (check-equal? "ERROR" (pg-report-severity r))
    (check-equal? "23503" (pg-report-sqlstate r))
    (check-equal? "Key (parent)=(5) is not present in table \"parent\"." (pg-report-detail r))
    (check-equal? "child" (pg-report-table r))
    (check-equal? "has_parent" (pg-report-constraint r))
    (check (string? (pg-report-schema r)))
    (check (string? (pg-report-source-file r)))
    (check (fixnum? (pg-report-source-line r)))
    (check (string? (pg-report-source-procedure r))))
  (let ([r (report-of (lambda () (pg-execute c "insert into child values (1, null, null, 1)")))])
    (check-equal? "name" (pg-report-column r))
    (check-equal? #f (pg-report-constraint r)))
  (let ([r (report-of (lambda () (pg-execute c "select (-1)::pg_temp.positive")))])
    (check-equal? "positive" (pg-report-data-type r))
    (check-equal? "above_zero" (pg-report-constraint r)))
  (check-raises pg-constraint-error? (pg-execute c "insert into child values (1, null, 'x', 11)")))

(test "an error raised by the server's own code has its hint, context and inner query"
  (let ([r (report-of
             (lambda ()
               (pg-execute c "do $$ begin raise exception 'no %', 7 using errcode = 'P0123', detail = 'more', hint = 'try'; end $$")))])
    (check-equal? '("P0123" "no 7" "more" "try")
      (list (pg-report-sqlstate r) (pg-report-text r) (pg-report-detail r) (pg-report-hint r)))
    (check (string? (pg-report-context r))))
  (let ([r (report-of (lambda () (pg-execute c "do $$ begin perform nosuch; end $$")))])
    (check-equal? "SELECT nosuch" (pg-report-internal-query r))
    (check-equal? 7 (pg-report-internal-offset r))
    (check-equal? #f (pg-report-offset r))))

(test "the rows before an error are delivered, and then the error is raised"
  (let ([n 0])
    (check-raises (pg-error-with-state? "22012")
      (pg-for-each (lambda (x) (set! n (+ n 1))) c "select 1 / (1000 - i) from generate_series(1, 2000) i"))
    (check (<= 800 n 999)))
  (check-equal? "1" (pg-value c "select 1")))

(test "a condition's text names the message and the statement"
  (check-equal? "Exception in pg-value: column \"nosuch\" does not exist with irritant \"select nosuch\""
    (call-with-string-output-port
      (lambda (p) (display-condition (error-of (lambda () (pg-value c "select nosuch"))) p)))))

(define notices '())
(define (keep notice) (set! notices (cons notice notices)))
(define (notice-texts) (let ([texts (map pg-report-text (reverse notices))]) (set! notices '()) texts))

(test "notices go to the connection's procedure, in order, with every field"
  (pg-execute c "do $$ begin raise notice 'unheard'; end $$")
  (pg-set-notice-procedure! c keep)
  (pg-execute c "do $$ begin for i in 1..300 loop raise notice 'n%', i; end loop; end $$")
  (check-equal? (map (lambda (i) (format "n~a" (+ i 1))) (iota 300)) (notice-texts))
  (pg-execute c "do $$ begin raise warning 'hello %', 42 using detail = 'more', hint = 'try'; end $$")
  (let ([r (car notices)])
    (check-equal? '("WARNING" "01000" "hello 42" "more" "try")
      (list (pg-report-severity r) (pg-report-sqlstate r) (pg-report-text r) (pg-report-detail r)
            (pg-report-hint r))))
  (set! notices '())
  (pg-execute-script c "drop table if exists nosuch1; drop table if exists nosuch2")
  (check-equal? 2 (length (notice-texts)))
  (pg-set-notice-procedure! c #f)
  (pg-execute c "drop table if exists nosuch1")
  (check-equal? '() notices))

(test "a notice arrives while its statement still runs"
  ;; The statement cannot end before the notice's procedure has run.
  (let ([holder (connect)] [arrived? #f])
    (pg-execute holder "select pg_advisory_lock(2)")
    (pg-execute c "set lock_timeout = '30s'")
    (pg-set-notice-procedure! c
      (lambda (r)
        (set! arrived? #t)
        (pg-execute holder "select pg_advisory_unlock(2)")))
    (pg-execute c "do $$ begin raise notice 'early'; perform pg_advisory_xact_lock(2); end $$")
    (check arrived?)
    (pg-set-notice-procedure! c #f)
    (pg-close holder)))

(test "a notice procedure that raises ends the statement, and the connection goes on"
  (pg-set-notice-procedure! c (lambda (r) (raise 'enough)))
  (pg-execute c "create temp table finished()")
  (check-equal? 'enough
    (guard (x [(symbol? x) x])
      (pg-execute c
        "do $$ begin raise notice 'early'; perform pg_sleep(20); insert into finished default values; end $$")))
  (pg-set-notice-procedure! c #f)
  (check-equal? "0" (pg-value c "select count(*) from finished")))

(pg-close c)
