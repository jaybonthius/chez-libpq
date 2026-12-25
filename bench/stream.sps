(import (chezscheme) (libpq))

(define c (pg-open (car (command-line-arguments))))
(define rounds 5)

(define (now) (current-time 'time-monotonic))
(define (milliseconds-since start)
  (let ([d (time-difference (now) start)])
    (+ (* (time-second d) 1000.0) (/ (time-nanosecond d) 1e6))))

(define (measure label thunk)
  (let ([times (sort < (let loop ([i 0] [times '()])
                         (if (= i rounds)
                             times
                             (let ([start (now)])
                               (thunk)
                               (loop (+ i 1) (cons (milliseconds-since start) times))))))])
    (printf "~42a ~8,1f ms (least ~,1f)\n" label (list-ref times (quotient rounds 2)) (car times))))

(define (measure-held label make)
  (collect (collect-maximum-generation))
  (let* ([before (bytes-allocated)] [held (make)])
    (collect (collect-maximum-generation))
    (printf "~42a ~8,1f MB\n" label (/ (- (bytes-allocated) before) 1e6))
    (keep-live held)))

(define all "select * from measured")

(measure "a million rows, every cell a string"
  (lambda () (pg-for-each (lambda (id name amount at note) (void)) c all)))
(measure "a million rows in pages, no strings"
  (lambda () (pg-query-pages (lambda (page) #t) c all)))
(measure "a thousand statements with a value"
  (lambda () (do ([i 0 (+ i 1)]) ((= i 1000)) (pg-value c "select $1::int" i))))
(let ([page (pg-query c (string-append all " limit 200"))])
  (measure "the strings of 200 rows, a hundred times"
    (lambda ()
      (do ([k 0 (+ k 1)]) ((= k 100))
        (do ([i 0 (+ i 1)]) ((= i 200)) (pg-result-row page i))))))
(measure-held "100,000 rows held by pg-query"
  (lambda () (pg-query c (string-append all " limit 100000"))))
(measure-held "100,000 rows held by pg-rows"
  (lambda () (pg-rows c (string-append all " limit 100000"))))
(pg-close c)
