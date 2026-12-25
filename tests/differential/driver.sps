(import (chezscheme) (libpq))

(define cases-file (car (command-line-arguments)))
(define out-file (cadr (command-line-arguments)))
(define settings (caddr (command-line-arguments)))

(define (split s c)
  (let loop ([i 0] [start 0] [fields '()])
    (cond
      [(= i (string-length s)) (reverse (cons (substring s start i) fields))]
      [(char=? (string-ref s i) c) (loop (+ i 1) (+ i 1) (cons (substring s start i) fields))]
      [else (loop (+ i 1) start fields)])))

;; utf8->string drops a leading U+FEFF as a byte order mark.
(define (hex->string h)
  (let ([s (utf8->string (pg-bytea->bytevector (string-append "\\x20" h)))])
    (substring s 1 (string-length s))))

(define (hex s)
  (if s
      (apply string-append
        (map (lambda (b) (string-append (if (< b 16) "0" "") (string-downcase (number->string b 16))))
             (bytevector->u8-list (string->utf8 s))))
      "~"))

(define (argument field) (if (string=? field "~") #f (hex->string field)))

(define (column-field column)
  (format "~a:~a:~a:~a:~a" (hex (pg-column-name column)) (pg-column-type column) (pg-column-modifier column)
    (or (pg-column-table column) 0) (or (pg-column-table-column column) 0)))

(define (offset->position offset) (and offset (number->string (+ offset 1))))

(define (error-fields r)
  (map hex
    (list (pg-report-severity r) (pg-report-sqlstate r) (pg-report-text r) (pg-report-detail r)
      (pg-report-hint r) (offset->position (pg-report-offset r))
      (offset->position (pg-report-internal-offset r)) (pg-report-internal-query r)
      (pg-report-context r) (pg-report-schema r) (pg-report-table r) (pg-report-column r)
      (pg-report-data-type r) (pg-report-constraint r) (pg-report-source-file r)
      (let ([line (pg-report-source-line r)]) (and line (number->string line)))
      (pg-report-source-procedure r))))

(define c (pg-open settings))

(define (run-case out sql arguments)
  (define (line kind fields) (fprintf out "~a~{\t~a~}\n" kind fields))
  (guard (x [(pg-error? x) (line "error" (error-fields (pg-error-report x)))])
    (let ([r (apply pg-query c sql arguments)])
      (line "columns" (map column-field (vector->list (pg-result-columns r))))
      (do ([i 0 (+ i 1)]) ((= i (pg-result-row-count r)))
        (line "row" (map hex (vector->list (pg-result-row r i)))))
      (line "tag" (list (hex (pg-result-tag r)))))))

(call-with-port (open-input-file cases-file)
  (lambda (in)
    (call-with-output-file out-file
      (lambda (out)
        (let loop ()
          (let ([line (get-line in)])
            (unless (eof-object? line)
              (let ([fields (split line #\tab)])
                (pg-execute c "begin")
                (run-case out (hex->string (car fields)) (map argument (cdr fields)))
                (pg-execute c "rollback")
                (fprintf out "end\n"))
              (loop)))))
      'truncate)))
(pg-close c)
