(import (chezscheme) (test) (libpq) (support))

(define c (connect))
(define (value sql . arguments) (apply pg-value c sql arguments))

(test "a value is the server's text for it"
  (for-each
    (lambda (sql expected) (check-equal? expected (value sql)))
    '("select 12345678901234567890.123456789012345678901234567890" "select 1.10::numeric"
      "select 'NaN'::numeric" "select 0.1::float8 + 0.2" "select '4713-01-01 BC'::date"
      "select '294276-12-31 23:59:59.999999+00'::timestamptz" "select 'infinity'::timestamptz"
      "select true" "select false" "select ''" "select array['a b', null, 'NULL', '']"
      "select int4range(1, 5)" "select '{\"b\":1,  \"a\":[1.10]}'::json" "select '\\xdeadbeef'::bytea")
    '("12345678901234567890.123456789012345678901234567890" "1.10"
      "NaN" "0.30000000000000004" "4713-01-01 BC"
      "294276-12-31 23:59:59.999999+00" "infinity"
      "t" "f" "" "{\"a b\",NULL,\"NULL\",\"\"}"
      "[1,5)" "{\"b\":1,  \"a\":[1.10]}" "\\xdeadbeef")))

(test "NULL is #f, told from empty text and the word"
  (check-equal? '#(#f "" "NULL" #f) (pg-row c "select null, '', 'NULL', null::int")))

(test "text crosses unchanged in both directions"
  (for-each
    (lambda (text) (check-equal? text (value "select $1::text" text)))
    (list "" "o'hara \\ \"quoted\"" "naïve 東京 🚀" "\xFEFF;starts with a mark" "\xFFFD;" "a\xFFFD;b東"
      "\x7f;\x80;\x7ff;\x800;\xffff;\x10000;\x10ffff;" "tab\tnewline\nreturn\r"
      (make-string 100000 #\x) (make-string 100000 #\東))))

(test "every character PostgreSQL's text can hold crosses unchanged"
  (let ([text (call-with-string-output-port
                (lambda (p)
                  (do ([i 1 (+ i 37)]) ((> i #x10FFFF))
                    (unless (<= #xD800 i #xDFFF) (write-char (integer->char i) p)))))])
    (check-equal? text (value "select $1::text" text))))

(test "values to send are strings, exact integers, bytevectors and #f"
  (check-equal? '#("42" "123456789012345678901234567890" "o'hara" "t" "\\x0001ff" "\\x")
    (pg-row c "select $1::int + 1, $2::numeric, $3::text, $4::text is null, $5::bytea, $6::bytea"
      41 123456789012345678901234567890 "o'hara" #f #vu8(0 1 255) #vu8()))
  (check-equal? '#("bytea" "4") (pg-row c "select pg_typeof($1), length($1)" #vu8(0 1 2 3)))
  (for-each
    (lambda (v) (check-raises assertion-violation? (value "select $1::text" v)))
    (list #t 1.5 1/2 'symbol #\a '(1) "nul\x0;inside"))
  (check-raises assertion-violation? (value "select 1\x0;"))
  (check-raises assertion-violation? (value 'select)))

(test "the number of values must be what the statement takes"
  (check-raises (pg-error-with-state? "08P01") (value "select $1::int"))
  (check-raises (pg-error-with-state? "42P18") (value "select $1::int" 1 2))
  (check-equal? "65535"
    (apply value (call-with-string-output-port
             (lambda (p)
               (put-string p "select cardinality(array[$1::int")
               (do ([i 2 (+ i 1)]) ((> i 65535)) (fprintf p ",$~a" i))
               (put-string p "])")))
      (iota 65535)))
  (check-raises pg-error? (apply value "select 1" (iota 65536)))
  (check-equal? "1" (value "select 1")))

(test "bytea's text becomes bytes, in both its forms"
  (let ([all (u8-list->bytevector (iota 256))])
    (for-each
      (lambda (form)
        (pg-execute c (string-append "set bytea_output = " form))
        (check-equal? all (pg-bytea->bytevector (value "select $1::bytea" all)))
        (check-equal? #vu8() (pg-bytea->bytevector (value "select ''::bytea"))))
      '("hex" "escape")))
  (for-each
    (lambda (text) (check-raises assertion-violation? (pg-bytea->bytevector text)))
    '("\\x0" "\\x0g" "\\9" "\\777" "\\" "é" #f)))

(define columns-sql
  "select id, amount, name, 1 + 1, 'x' as \"naïve 東\" from priced")

(pg-execute-script c "create temp table priced(id bigint, amount numeric(12,2), name varchar(9))")

(test "columns have a name, a type, a modifier and the column of a table they come from"
  (let* ([columns (pg-result-columns (pg-query c columns-sql))]
         [table (string->number (value "select 'priced'::regclass::oid"))])
    (define (all read) (vector->list (vector-map read columns)))
    (check-equal? '("id" "amount" "name" "?column?" "naïve 東") (all pg-column-name))
    (check-equal? '(20 1700 1043 23 25) (all pg-column-type))
    (check-equal? '(-1 786438 13 -1 -1) (all pg-column-modifier))
    (check-equal? (list table table table #f #f) (all pg-column-table))
    (check-equal? '(1 2 3 #f #f) (all pg-column-table-column))
    (check-equal? "numeric(12,2)" (value "select format_type($1::oid, $2::int)" 1700 786438))))

(test "text that is not UTF-8 raises where it is read, and its bytes can be read"
  (with-connection-to (append local-settings '(("dbname" . "bytes")))
    (lambda (c)
      (define sql "select 'é', convert_from('\\x61ff62', 'SQL_ASCII') as broken")
      (check-raises (pg-error-with-state? "22021") (pg-query c sql))
      (pg-execute c "set client_encoding = 'SQL_ASCII'")
      (let ([r (pg-query c sql)])
        (check-equal? "é" (pg-result-ref r 0 0))
        (check-raises pg-decoding-error? (pg-result-ref r 0 1))
        (check-raises pg-decoding-error? (pg-result-row r 0))
        (check-equal? #vu8(#x61 #xff #x62) (pg-result-bytes r 0 1)))
      (check-raises pg-decoding-error? (pg-rows c "select convert_from('\\xff', 'SQL_ASCII')"))
      (check-equal? "1" (pg-value c "select 1")))))

(test "under another client_encoding only ASCII crosses, and nothing is misread"
  (pg-execute c "create temp table t(a text)")
  (pg-execute c "insert into t values ('é')")
  (pg-execute c "set client_encoding = 'LATIN1'")
  (check-equal? "ascii" (value "select $1::text" "ascii"))
  (check-raises pg-decoding-error? (value "select a from t"))
  (check-raises assertion-violation? (value "select 'é'"))
  (check-raises assertion-violation? (value "select $1::text" "é"))
  (pg-execute c "set client_encoding = 'UTF8'")
  (check-equal? "é" (value "select a from t")))

(pg-close c)
