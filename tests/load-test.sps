(import (chezscheme) (test) (libpq) (support))

(define darwin? (memq (machine-type) '(ta6osx tarm64osx a6osx arm64osx)))
(define servers-libpq
  (string-append (getenv "PG_BIN") "/../lib/libpq" (if darwin? ".5.dylib" ".so.5")))

(test "another libpq in the process answers for itself alone"
  (load-shared-object servers-libpq)
  (let ([version (foreign-procedure "PQlibVersion" () int)]
        [exec (foreign-procedure "PQexec" (uptr string) uptr)])
    (check-equal? server-major (quotient (version) 10000)))
  (check-equal? "19.0" (pg-library-version))
  (with-connection-to (tcp-with '("sslmode" . "require"))
    (lambda (c) (check-equal? "1" (pg-value c "select $1::int" 1)))))

(test "nothing in the library ends the process, as running out of memory would in PostgreSQL's programs"
  (check
    (not (= 0 (system (format "nm -u build/libpq/libpq.~a | grep -qw '_*exit'" (if darwin? "dylib" "so")))))))
