(import (chezscheme) (test) (libpq) (support))

(define c #f)

(define-syntax ignoring
  (syntax-rules ()
    [(_ e) (guard (x [#t (void)]) e)]))

(define rounds
  (vector
    (lambda () (pg-close (connect)))
    (lambda () (pg-close (pg-open tcp-settings)))
    (lambda () (ignoring (pg-open (tcp-with '("password" . "wrong")))))
    (lambda () (ignoring (pg-open (tcp-with '("port" . 1)))))
    (lambda () (make-pg-connection local-settings))
    (lambda () (connect))
    (lambda () (pg-rows c "select i, repeat('x', 100) from generate_series(1, 500) i"))
    (lambda () (pg-query c "select $1::text, $2::bytea" "x" #vu8(1 2 3)))
    (lambda () (ignoring (pg-execute c "select nosuch")))
    (lambda () (pg-execute c "do $$ begin raise notice 'x'; end $$"))
    (lambda () (ignoring (pg-for-each (lambda (i) (raise 'stop)) c "select generate_series(1, 100000)")))
    (lambda () (pg-query-pages (lambda (page) #f) c "select generate_series(1, 100000)"))
    (lambda () (pg-copy-out (lambda (row) (void)) c "copy (select generate_series(1, 100)) to stdout"))
    (lambda () (ignoring (pg-copy-in (lambda () (raise 'stop)) c "copy t from stdin")))
    (lambda ()
      (pg-execute c "listen here")
      (pg-execute c "notify here")
      (pg-wait-notification c 1000))
    (lambda ()
      (let ([d (connect)])
        (ignoring
          (pg-for-each (lambda (i) (pg-interrupt d) (raise 'stop)) d "select generate_series(1, 100000)"))
        (pg-abandon! d)))
    (lambda ()
      (let ([d (connect)])
        (call/cc (lambda (leave) (pg-for-each leave d "select generate_series(1, 1000)")))))))

;; libpq keeps a buffer as large as a connection has needed, so the shared
;; connection is closed before memory is measured.
(define (run! times)
  (set! c (connect))
  (pg-execute c "create temp table t(a int, b text)")
  (pg-set-notice-procedure! c (lambda (r) (void)))
  (do ([i 0 (+ i 1)]) ((= i times))
    (vector-for-each (lambda (round) (round)) rounds))
  (pg-close c))

(define (settle!)
  (do ([i 0 (+ i 1)]) ((= i 3))
    (full-collect)
    (pg-close (make-pg-connection local-settings))))

(define (descriptors)
  (if (file-directory? "/proc/self/fd") (length (directory-list "/proc/self/fd")) 0))

(test "memory and descriptors stay flat over many connections, statements and failures"
  (run! 60)
  (settle!)
  (let-values ([(c-before scheme-before) (memory-in-use)])
    (let ([descriptors-before (descriptors)])
      (run! 240)
      (settle!)
      (check-equal? descriptors-before (descriptors))
      (let-values ([(c-after scheme-after) (memory-in-use)])
        (unless (and (< (- c-after c-before) (* 512 1024)) (< (- scheme-after scheme-before) (* 1024 1024)))
          (printf "C heap ~a to ~a bytes, Scheme heap ~a to ~a bytes\n" c-before c-after scheme-before scheme-after))
        (check (< (- c-after c-before) (* 512 1024)))
        (check (< (- scheme-after scheme-before) (* 1024 1024)))))))

(test "streaming a long result keeps memory flat"
  (set! c (connect))
  (let-values ([(c-before scheme-before) (memory-in-use)])
    (let ([n 0] [most 0])
      (pg-for-each
        (lambda (i text)
          (set! n (+ n 1))
          (when (= 0 (modulo n 100000))
            (let-values ([(c scheme) (memory-in-use)])
              (set! most (max most (- (+ c scheme) c-before scheme-before))))))
        c "select i, repeat('x', 100) from generate_series(1, 1000000) i")
      (check-equal? 1000000 n)
      (check (< most (* 2 1024 1024)))))
  (pg-close c))
