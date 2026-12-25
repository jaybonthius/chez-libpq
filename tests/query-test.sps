(import (chezscheme) (test) (libpq) (support))

(define c (connect))
(define series "select i, case when i % 3 = 0 then null else 'r' || i end from generate_series(1, $1::int) i")

(define (expected-row i) (vector (number->string i) (and (not (= 0 (modulo i 3))) (format "r~a" i))))
(define (expected-rows n) (map (lambda (i) (expected-row (+ i 1))) (iota n)))

(test "rows of every count around the size of a chunk"
  (for-each
    (lambda (n)
      (let ([expected (expected-rows n)] [r (pg-query c series n)])
        (check-equal? expected (pg-rows c series n))
        (check-equal? n (pg-result-row-count r))
        (check-equal? (format "SELECT ~a" n) (pg-result-tag r))
        (check-equal? expected (map (lambda (i) (pg-result-row r i)) (iota n)))
        (check-equal? expected
          (map (lambda (i) (vector (pg-result-ref r i 0) (pg-result-ref r i 1))) (iota n)))
        (check-equal? expected
          (reverse (pg-fold (lambda (rows a b) (cons (vector a b) rows)) '() c series n)))
        (let ([rows '()])
          (pg-for-each (lambda (a b) (set! rows (cons (vector a b) rows))) c series n)
          (check-equal? expected (reverse rows)))))
    '(0 1 2 199 200 201 400 401 1000)))

(test "a page has as many rows as was asked for"
  (define (sizes n)
    (let ([sizes '()])
      (pg-set-rows-per-page! c n)
      (pg-query-pages (lambda (page) (set! sizes (cons (pg-result-row-count page) sizes)) #t) c series 25)
      (reverse sizes)))
  (check-equal? '(10 10 5) (sizes 10))
  (check-equal? 25 (length (sizes 1)))
  (check-equal? 25 (pg-result-row-count (pg-query c series 25)))
  (check-equal? '(25) (sizes 200))
  (check-raises assertion-violation? (pg-set-rows-per-page! c 0))
  (check-raises assertion-violation? (pg-set-rows-per-page! c #x80000000)))

(test "pages come as they arrive, each a result, and #f ends the statement"
  (let ([sizes '()])
    (check-equal? "SELECT 450"
      (pg-query-pages (lambda (page) (set! sizes (cons (pg-result-row-count page) sizes)) #t) c series 450))
    (check-equal? '(50 200 200) sizes))
  (let ([pages '()])
    (check-equal? #f
      (pg-query-pages
        (lambda (page) (set! pages (cons page pages)) #f)
        c "select generate_series(1, 100000000)"))
    (check-equal? 1 (length pages))
    (check-equal? "200" (pg-result-ref (car pages) 199 0)))
  (check-equal? "1" (pg-value c "select 1")))

(test "a query with no rows has one empty page with its columns, and another statement none"
  (let ([pages '()])
    (define (keep page) (set! pages (cons page pages)) #t)
    (check-equal? "SELECT 0" (pg-query-pages keep c "select 1 as one where false"))
    (check-equal? 1 (length pages))
    (check-equal? 0 (pg-result-row-count (car pages)))
    (check-equal? "one" (pg-column-name (vector-ref (pg-result-columns (car pages)) 0)))
    (check-equal? "SET" (pg-query-pages keep c "set work_mem = '5MB'"))
    (check-equal? 1 (length pages))))

(test "a row and a value are the first, and whether there is one is told from NULL"
  (check-equal? '#("1" "r1") (pg-row c series 5))
  (check-equal? #f (pg-row c series 0))
  (check-equal? "1" (pg-value c series 5))
  (check-equal? #f (pg-value c "select null"))
  (check-raises pg-no-row-error? (pg-value c series 0))
  (check-raises pg-no-row-error? (pg-value c "set work_mem = '5MB'"))
  (check-raises pg-no-row-error? (pg-value c "select from generate_series(1, 2)")))

(test "rows without columns are counted"
  (let ([r (pg-query c "select from generate_series(1, 300)")])
    (check-equal? 300 (pg-result-row-count r))
    (check-equal? '#() (pg-result-columns r))
    (check-equal? '#() (pg-result-row r 299))))

(test "a result refuses a row or column it does not have"
  (let ([r (pg-query c series 3)])
    (for-each
      (lambda (row column)
        (check-raises assertion-violation? (pg-result-ref r row column))
        (check-raises assertion-violation? (pg-result-bytes r row column)))
      '(3 -1 0 0 0.0 #f) '(0 0 2 -1 0 0))
    (check-raises assertion-violation? (pg-result-row r 3))
    (check-equal? #vu8(114 49) (pg-result-bytes r 0 1))
    (check-equal? #f (pg-result-bytes r 2 1))))

(test "a statement answers its tag, whose last word counts rows"
  (check-equal? "CREATE TABLE" (pg-execute c "create temp table t(a int, b text)"))
  (check-equal? "INSERT 0 3" (pg-execute c "insert into t values (1, 'x'), (2, 'y'), (3, null)"))
  (check-equal? "UPDATE 2" (pg-execute c "update t set b = $1 where a > $2" "z" 1))
  (check-equal? "SELECT 3" (pg-execute c "select * from t"))
  (check-equal? '(#("2" "z") #("3" "z")) (pg-rows c "delete from t where a > 1 returning a, b"))
  (check-equal? '(#f 3 2 0) (map pg-tag-row-count '("CREATE TABLE" "INSERT 0 3" "UPDATE 2" "SELECT 0")))
  (check-raises assertion-violation? (pg-tag-row-count #f)))

(test "reading one row of a statement that writes does not cut its writing short"
  (pg-execute c "create temp table written(a int)")
  (check-equal? "1" (pg-value c "insert into written select generate_series(1, 1000) returning a"))
  (check-equal? "1000" (pg-value c "select count(*) from written")))

(test "one statement at a time, and at least one"
  (check-raises (pg-error-with-state? "42601") (pg-execute c "select 1; select 2"))
  (for-each
    (lambda (sql) (check-raises assertion-violation? (pg-execute c sql)))
    '("" " " "-- a comment" ";"))
  (check-equal? "1" (pg-value c "select 1;")))

(test "a script runs every statement as one, and answers their tags"
  (check-equal? '("CREATE TABLE" "INSERT 0 2" "SELECT 2" "SELECT 500")
    (pg-execute-script c
      "create temp table s(a int); insert into s values (1), (2); select * from s; select generate_series(1,500)"))
  (check-equal? '() (pg-execute-script c " -- nothing\n"))
  (check-raises
    (lambda (x) (and ((pg-error-with-state? "42703") x) (= 41 (pg-error-offset x))))
    (pg-execute-script c "insert into s values (3); select a, '東', nosuch from s; insert into s values (4)"))
  (check-equal? "2" (pg-value c "select count(*) from s")))

(test "a connection in use takes no other statement"
  (define (in-use? x) (and (assertion-violation? x) (string=? (condition-message x) "connection is in use")))
  (let ([seen '()])
    (pg-for-each
      (lambda (i)
        (check-raises in-use? (pg-value c "select 1"))
        (check-raises in-use? (pg-close c))
        (check-raises in-use? (pg-server-setting c "TimeZone"))
        (set! seen (cons (pg-transaction-status c) seen)))
      c "select generate_series(1, 2)")
    (check-equal? '(active active) seen))
  (check-equal? "1" (pg-value c "select 1")))

(test "arguments of the wrong kind are refused before anything is sent"
  (for-each
    (lambda (thunk) (check-raises assertion-violation? (thunk)))
    (list
      (lambda () (pg-execute 'c "select 1"))
      (lambda () (pg-fold 'proc 0 c "select 1"))
      (lambda () (pg-for-each c (lambda (x) x) "select 1"))
      (lambda () (pg-query-pages #f c "select 1"))
      (lambda () (pg-execute-script c #f))
      (lambda () (pg-result-ref c 0 0))
      (lambda () (pg-copy-in #f c "copy t from stdin"))
      (lambda () (pg-wait-notification c -1))
      (lambda () (pg-set-notice-procedure! c 'proc)))))

(pg-close c)
