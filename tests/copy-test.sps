(import (chezscheme) (test) (libpq) (support))

(define c (connect))
(define (source . texts)
  (lambda ()
    (if (null? texts)
        (eof-object)
        (let ([text (car texts)]) (set! texts (cdr texts)) (string->utf8 text)))))
(define (copied sql)
  (let ([rows '()])
    (let ([tag (pg-copy-out (lambda (bytes) (set! rows (cons (utf8->string bytes) rows))) c sql)])
      (values (reverse rows) tag))))

(pg-execute c "create temp table people(id int, name text)")

(test "copies data in, cut anywhere, and out by rows"
  (check-equal? "COPY 3" (pg-copy-in (source "1,\"Ann, B\"\n2" "" ",\n3,Zo" "é\n") c "copy people from stdin (format csv)"))
  (check-equal? '(#("1" "Ann, B") #("2" #f) #("3" "Zoé")) (pg-rows c "select * from people"))
  (let-values ([(rows tag) (copied "copy people to stdout (format csv, header)")])
    (check-equal? '("id,name\n" "1,\"Ann, B\"\n" "2,\n" "3,Zoé\n") rows)
    (check-equal? "COPY 3" tag))
  (check-equal? "COPY 0" (pg-copy-in (lambda () #f) c "copy people from stdin")))

(test "copies a port's bytes"
  (let ([port (open-bytevector-input-port (string->utf8 "7\tseven\n8\teight\n"))])
    (check-equal? "COPY 2" (pg-copy-in (lambda () (get-bytevector-some port)) c "copy people from stdin"))))

(test "much data goes both ways"
  (pg-execute c "create temp table many(i int, t text)")
  (let* ([piece (apply string-append (map (lambda (i) (format "~a\t~a\n" i (make-string 100 #\x))) (iota 1000)))]
         [left 200])
    (check-equal? "COPY 200000"
      (pg-copy-in (lambda () (and (> left 0) (begin (set! left (- left 1)) (string->utf8 piece)))) c
        "copy many from stdin")))
  (let ([n 0])
    (check-equal? "COPY 200000" (pg-copy-out (lambda (row) (set! n (+ n 1))) c "copy many to stdout"))
    (check-equal? 200000 n)))

(test "bad data raises with where it is, and copies nothing"
  (check-raises
    (lambda (x)
      (and ((pg-error-with-state? "22P02") x)
           (equal? "COPY people, line 2, column id: \"five\"" (pg-report-context (pg-error-report x)))))
    (pg-copy-in (source "4,x\nfive,y\n") c "copy people from stdin (format csv)"))
  (check-equal? "5" (pg-value c "select count(*) from people")))

(test "a procedure that raises ends the copy, copies nothing, and the connection goes on"
  (define (stopped thunk) (guard (x [(symbol? x) x]) (thunk)))
  (check-equal? 'stop
    (stopped
      (lambda ()
        (let ([next (source "9\tnine\n")])
          (pg-copy-in (lambda () (let ([v (next)]) (if (eof-object? v) (raise 'stop) v))) c "copy people from stdin")))))
  (check-raises assertion-violation? (pg-copy-in (lambda () "text") c "copy people from stdin"))
  (check-equal? "5" (pg-value c "select count(*) from people"))
  (check-equal? 'stop
    (stopped (lambda () (pg-copy-out (lambda (row) (raise 'stop)) c "copy (select generate_series(1, 100000000)) to stdout"))))
  (check-equal? "1" (pg-value c "select 1")))

(test "COPY is refused where it is not expected, and other statements where it is"
  (check-raises assertion-violation? (pg-execute c "copy people from stdin"))
  (check-raises assertion-violation? (pg-rows c "copy people to stdout"))
  (check-raises assertion-violation? (pg-execute-script c "select 1; copy people to stdout"))
  (check-raises assertion-violation? (pg-copy-out void c "copy people from stdin"))
  (check-raises assertion-violation? (pg-copy-in (lambda () #f) c "copy people to stdout"))
  (check-raises assertion-violation? (pg-copy-in (lambda () #f) c "select 1"))
  (check-raises (pg-error-with-state? "42P01") (pg-copy-out void c "copy nosuch to stdout"))
  (check-equal? "5" (pg-value c "select count(*) from people")))

(test "a refused copy is ended, not read to its end"
  (pg-execute c "create temp sequence copied")
  (check-raises assertion-violation?
    (pg-execute c "copy (select nextval('copied') from generate_series(1, 20000000)) to stdout"))
  (check (< (string->number (pg-value c "select last_value from copied")) 20000000)))

(test "a copy can be interrupted"
  (check-raises pg-interrupt-error?
    (let ([n 0])
      (pg-copy-out (lambda (row) (set! n (+ n 1)) (when (= n 1000) (pg-interrupt c))) c
        "copy (select generate_series(1, 1000000000)) to stdout")))
  (check-equal? "1" (pg-value c "select 1")))

(pg-close c)
