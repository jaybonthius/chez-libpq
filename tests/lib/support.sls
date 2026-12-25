(library (support)
  (export folder port port-after local-settings tcp-settings server-major tcp-with
          connect with-connection-to
          state-of wait-for-state wait-until-gone
          spawn milliseconds-since now sleep-milliseconds
          full-collect memory-in-use pg-error-with-state? timed-out?
          wait-until-running shell start-relay with-variables)
  (import (chezscheme) (libpq))

  (define folder (getenv "PGTEST_FOLDER"))
  (define port (string->number (getenv "PGTEST_PORT")))
  (define (port-after n) (+ port n))

  (define login '(("user" . "tester") ("password" . "pencil 7") ("dbname" . "postgres")))

  (define local-settings
    (append (list (cons "host" (string-append folder "/socket")) (cons "port" port)) login))

  (define tcp-settings
    (append (list '("host" . "localhost") '("hostaddr" . "127.0.0.1") (cons "port" port)) login))

  (define (tcp-with . settings) (append tcp-settings settings))

  (define (connect) (pg-open local-settings))

  (define (with-connection-to settings proc)
    (let* ([c (pg-open settings)] [v (proc c)])
      (pg-close c)
      v))

  (define (split separator s)
    (let loop ([i 0])
      (cond
        [(= i (string-length s)) (list s)]
        [(char=? (string-ref s i) separator)
         (list (substring s 0 i) (substring s (+ i 1) (string-length s)))]
        [else (loop (+ i 1))])))

  (define server-major
    (string->number (car (split #\. (with-connection-to local-settings
                                      (lambda (c) (pg-server-setting c "server_version")))))))

  (define (shell format-string . arguments)
    (let ([command (apply format format-string arguments)])
      (unless (= 0 (system command)) (errorf 'shell "failed: ~a" command))))

  ;; Answers a procedure that sends the relay a line and waits until it has
  ;; obeyed; #f ends it.
  (define (start-relay listen target)
    (let-values ([(from to id)
                  (apply values (process (format "exec ~a tests/peer.py ~a ~a" (or (getenv "PYTHON") "python3") listen target)))])
      (define (obeyed) (unless (equal? (get-line from) "ok") (errorf 'relay "is gone")))
      (define (relay line)
        (cond
          [line (put-string to line) (newline to) (flush-output-port to) (obeyed)]
          [else (close-port to) (close-port from)]))
      (obeyed)
      relay))

  (define unset-variable!
    (begin
      (load-shared-object #f)
      (foreign-procedure "unsetenv" (string) int)))

  (define (with-variables variables thunk)
    (for-each (lambda (v) (putenv (car v) (cdr v))) variables)
    (let ([v (thunk)])
      (for-each (lambda (v) (unset-variable! (car v))) variables)
      v))

  ;; Another connection is asked, so that the test's own is left alone.
  (define (wait-until-running watcher sql-pattern)
    (let loop ()
      (when (equal? "0" (pg-value watcher
                          "select count(*) from pg_stat_activity where state = 'active' and pid <> pg_backend_pid() and query like $1"
                          sql-pattern))
        (sleep-milliseconds 5)
        (loop))))

  (define (state-of c)
    (let ([text (format "~s" c)] [prefix "#<pg-connection "])
      (substring text (string-length prefix) (- (string-length text) 1))))

  (define (wait-for-state c state)
    (unless (string=? (state-of c) state)
      (sleep-milliseconds 1)
      (wait-for-state c state)))

  (define (wait-until-gone watcher process)
    (unless (equal? "0" (pg-value watcher "select count(*) from pg_stat_activity where pid = $1::int" process))
      (sleep-milliseconds 5)
      (wait-until-gone watcher process)))

  (define (spawn thunk)
    (let ([m (make-mutex)] [c (make-condition)] [done? #f] [value #f] [raised #f])
      (fork-thread
        (lambda ()
          (let ([r (guard (x [#t (set! raised (list x)) #f]) (thunk))])
            (with-mutex m
              (set! value r)
              (set! done? #t)
              (condition-broadcast c)))))
      (lambda ()
        (with-mutex m
          (let loop () (unless done? (condition-wait c m) (loop))))
        (if raised (raise (car raised)) value))))

  (define (now) (current-time 'time-monotonic))

  (define (milliseconds-since start)
    (let ([d (time-difference (now) start)])
      (+ (* (time-second d) 1000.0) (/ (time-nanosecond d) 1e6))))

  (define (sleep-milliseconds ms)
    (sleep (make-time 'time-duration (* (modulo ms 1000) 1000000) (quotient ms 1000))))

  ;; collect refuses to run while another thread is active; a rendezvous
  ;; waits for every thread to stop.
  (define (full-collect)
    (parameterize ([collect-request-handler (lambda () (collect (collect-maximum-generation)))])
      (collect-rendezvous)))

  (define (pg-error-with-state? sqlstate)
    (lambda (c) (and (pg-error? c) (equal? (pg-error-sqlstate c) sqlstate))))

  (define (timed-out? c)
    (let* ([text (condition-message c)] [reason "timeout expired"]
           [start (- (string-length text) (string-length reason))])
      (and (>= start 0) (string=? (substring text start (string-length text)) reason))))

  ;; libpq allocates from the C heap, which Chez's own accounting does not
  ;; see.
  (define malloc-in-use
    (if (memq (machine-type) '(ta6osx tarm64osx a6osx arm64osx))
        (let ()
          (define-ftype statistics
            (struct [blocks-in-use unsigned] [size-in-use size_t] [max-size-in-use size_t]
                    [size-allocated size_t]))
          (define zone-statistics
            (foreign-procedure "malloc_zone_statistics" (uptr (* statistics)) void))
          (lambda ()
            (let ([p (make-ftype-pointer statistics (foreign-alloc (ftype-sizeof statistics)))])
              (zone-statistics 0 p)
              (let ([used (ftype-ref statistics (size-in-use) p)])
                (foreign-free (ftype-pointer-address p))
                used))))
        (let ()
          (define-ftype statistics
            (struct [arena size_t] [ordblks size_t] [smblks size_t] [hblks size_t] [hblkhd size_t]
                    [usmblks size_t] [fsmblks size_t] [uordblks size_t] [fordblks size_t]
                    [keepcost size_t]))
          (define mallinfo2 (foreign-procedure "mallinfo2" () (& statistics)))
          (lambda ()
            (let ([p (make-ftype-pointer statistics (foreign-alloc (ftype-sizeof statistics)))])
              (mallinfo2 p)
              (let ([used (+ (ftype-ref statistics (uordblks) p) (ftype-ref statistics (hblkhd) p))])
                (foreign-free (ftype-pointer-address p))
                used))))))

  (define (memory-in-use)
    (full-collect)
    (values (malloc-in-use) (bytes-allocated))))
