(library (libpq)
  (export
    pg-library-version

    pg-open make-pg-connection pg-connect! pg-close pg-abandon! pg-interrupt pg-connection?
    pg-connection-settings pg-encrypted? pg-server-verification
    pg-server-setting pg-transaction-status

    pg-execute pg-execute-script pg-query pg-query-pages pg-set-rows-per-page! pg-fold pg-for-each pg-rows pg-row
    pg-value

    pg-result? pg-result-columns pg-result-tag pg-result-row-count pg-result-row pg-result-ref
    pg-result-bytes pg-column? pg-column-name pg-column-type pg-column-modifier
    pg-column-table pg-column-table-column
    pg-tag-row-count pg-bytea->bytevector

    pg-call-with-transaction pg-transaction-option pg-transaction-options pg-begin pg-commit
    pg-rollback

    pg-copy-out pg-copy-in

    pg-set-notice-procedure! pg-wait-notification pg-notification? pg-notification-channel
    pg-notification-payload pg-notification-process

    pg-report? pg-report-severity pg-report-sqlstate pg-report-text pg-report-detail
    pg-report-hint pg-report-offset pg-report-internal-offset pg-report-internal-query
    pg-report-context pg-report-schema pg-report-table pg-report-column pg-report-data-type
    pg-report-constraint pg-report-source-file pg-report-source-line pg-report-source-procedure

    &pg-error pg-error? pg-error-report pg-error-sqlstate pg-error-offset pg-interrupt-error?
    pg-constraint-error?
    &pg-connection-error pg-connection-error? &pg-password-error pg-password-error?
    &pg-abandoned-error pg-abandoned-error?
    &pg-decoding-error pg-decoding-error? &pg-no-row-error pg-no-row-error?)
  (import (chezscheme) (libpq ffi) (libpq layout))

  (define (pg-library-version)
    (let ([v (PQlibVersion)])
      (format "~a.~a" (fxquotient v 10000) (fxremainder v 10000))))

  ;; What the server says in an error or a notice, each part a string or #f.
  ;; Offsets are indexes into the SQL text.
  (define-record-type pg-report
    (nongenerative) (sealed #t)
    (fields severity sqlstate text detail hint offset internal-offset internal-query context
            schema table column data-type constraint source-file source-line source-procedure))

  (define-condition-type &pg-error &error make-pg-error pg-error?
    (report pg-error-report))
  (define-condition-type &pg-connection-error &pg-error
    make-pg-connection-error pg-connection-error?)
  (define-condition-type &pg-password-error &pg-connection-error
    make-pg-password-error pg-password-error?)
  (define-condition-type &pg-abandoned-error &pg-connection-error
    make-pg-abandoned-error pg-abandoned-error?)
  (define-condition-type &pg-decoding-error &error make-pg-decoding-error pg-decoding-error?)
  (define-condition-type &pg-no-row-error &error make-pg-no-row-error pg-no-row-error?)

  (define (pg-error-sqlstate x) (pg-report-sqlstate (pg-error-report x)))
  (define (pg-error-offset x) (pg-report-offset (pg-error-report x)))
  (define (pg-interrupt-error? x) (and (pg-error? x) (equal? (pg-error-sqlstate x) "57014")))
  (define (pg-constraint-error? x)
    (and (pg-error? x)
         (let ([state (pg-error-sqlstate x)])
           (and state (string=? (substring state 0 2) "23")))))

  (define-enumeration pg-transaction-option
    (read-committed repeatable-read serializable read-only read-write deferrable)
    pg-transaction-options)

  ;; Code between libpq and its record, or with a connection's lock held,
  ;; must not raise; it returns a failure instead, which deliver raises once
  ;; the connection can be used again.
  (define-record-type failure (nongenerative) (sealed #t) (fields object))

  (define (deliver result)
    (if (failure? result) (raise (failure-object result)) result))

  (define (violation who message . irritants)
    (make-failure
      (condition (make-assertion-violation) (make-who-condition who)
        (make-message-condition message) (make-irritants-condition irritants))))

  (define (client-report severity sqlstate text)
    (make-pg-report severity sqlstate text #f #f #f #f #f #f #f #f #f #f #f #f #f #f))

  (define (error-failure who make report irritants)
    (make-failure
      (condition (make report) (make-who-condition who)
        (make-message-condition (pg-report-text report)) (make-irritants-condition irritants))))

  (define (connection-failure who make sqlstate text)
    (error-failure who make (client-report "FATAL" sqlstate text) '()))

  (define (closed-failure who c)
    (if (pg-connection-given-up? c)
        (make-failure (abandoned who))
        (violation who "connection is closed" c)))

  (define (abandoned who)
    (failure-object (connection-failure who make-pg-abandoned-error #f "connection was abandoned")))

  (define (trim-end text)
    (let loop ([n (string-length text)])
      (if (and (fx> n 0) (char-whitespace? (string-ref text (fx- n 1))))
          (loop (fx- n 1))
          (substring text 0 n))))

  (define (string-has-nul? s)
    (let ([n (string-length s)])
      (let loop ([i 0])
        (and (fx< i n) (or (char=? (string-ref s i) #\nul) (loop (fx+ i 1)))))))

  (define (byte-offset->index bytes offset)
    (let ([end (fxmin offset (bytevector-length bytes))])
      (let loop ([i 0] [index 0])
        (if (fx= i end)
            index
            (loop (fx+ i 1)
                  (if (fx= (fxand (bytevector-u8-ref bytes i) #xC0) #x80) index (fx+ index 1)))))))

  (define (string-ascii? s)
    (let ([n (string-length s)])
      (let loop ([i 0])
        (or (fx= i n) (and (char<? (string-ref s i) #\x80) (loop (fx+ i 1)))))))

  (define (c-text s)
    (let* ([bytes (string->utf8 s)] [n (bytevector-length bytes)] [text (make-bytevector (fx+ n 1) 0)])
      (bytevector-copy! bytes 0 text 0 n)
      text))

  (define (c-string->string address)
    (let loop ([n 0])
      (if (fx= 0 (foreign-ref 'unsigned-8 address n))
          (let ([bytes (make-bytevector n)])
            (memcpy-from-c bytes address n)
            (utf8->string bytes))
          (loop (fx+ n 1)))))

  (define (c-field->string address offset)
    (let ([p (foreign-ref 'uptr address offset)])
      (and (not (eqv? p 0)) (c-string->string p))))

  (define (milliseconds)
    (let ([t (current-time 'time-monotonic)])
      (+ (* (time-second t) 1000) (quotient (time-nanosecond t) 1000000))))

  (define default-rows-per-page 200)

  ;; The state is changed only with the lock held; the notices belong to the
  ;; thread using the connection. users counts the threads inside libpq for
  ;; this connection: the one connecting or running a statement, and the one
  ;; canceling it. The last of them to leave an abandoned connection frees
  ;; it.
  (define-record-type (pg-connection new-connection pg-connection?)
    (nongenerative) (sealed #t)
    (fields lock changed wake-in wake-out poll-set
            (mutable state) (mutable abandoned?) (mutable given-up?) (mutable users) (mutable uses)
            (mutable address)
            (mutable cancel-address) (mutable canceling?) (mutable cancel-outcome)
            (mutable connect-outcome) (mutable call-deadline)
            (mutable operation) (mutable sql) (mutable waiting?) (mutable interrupted?)
            (mutable notice-procedure) (mutable notices)
            (mutable requested) (mutable rows-per-page)
            (mutable settings pg-connection-settings* pg-connection-settings-set!)
            (mutable encrypted?) (mutable verification))
    (protocol
      (lambda (new)
        (lambda (requested wake-in wake-out)
          (new (make-mutex) (make-condition) wake-in wake-out (make-poll-set wake-in)
               'new #f #f 0 0
               0
               0 #f #f
               #f #f
               #f #f #f #f
               #f '()
               requested default-rows-per-page '() #f 'none)))))

  ;; The body neither raises nor waits. An interrupt could otherwise leave
  ;; a handle between libpq and its record. A thread that has to wait for
  ;; the lock waits with interrupts enabled, so that others may collect
  ;; meanwhile.
  (define-syntax with-state
    (syntax-rules ()
      [(_ connection e1 e2 ...)
       (let ([lock (pg-connection-lock connection)] [body (lambda () e1 e2 ...)])
         (disable-interrupts)
         (if (mutex-acquire lock #f)
             (let ([result (body)])
               (mutex-release lock)
               (enable-interrupts)
               result)
             (begin
               (enable-interrupts)
               (with-mutex lock (with-interrupts-disabled (body))))))]))

  (define (changed! c) (condition-broadcast (pg-connection-changed c)))

  ;; Calls libpq with the lock held, so that a connection given up by another
  ;; thread is freed between two such calls and never during one; from then
  ;; on this raises. A plain foreign call keeps every thread from
  ;; collecting, and disabled interrupts keep this one from starting a
  ;; collection, so the addresses of ordinary bytevectors stand still in the
  ;; body.
  (define-syntax with-libpq
    (syntax-rules ()
      [(_ (connection address) e1 e2 ...)
       (let* ([c connection]
              [result (with-state c
                        (let ([address (pg-connection-address c)])
                          (and (not (eqv? address 0))
                               (begin
                                 (receiving c)
                                 (let ([result (let () e1 e2 ...)])
                                   (receiving #f)
                                   (list result))))))])
         (unless result (raise (abandoned (pg-connection-operation c))))
         (car result))]))

  ;; libpq calls the receiver from inside the calls that read the server's
  ;; messages, on their own thread. The notice is kept, and given to the
  ;; caller's procedure once libpq has returned: a condition or a
  ;; continuation must not cross its frames.
  (define receiving (make-thread-parameter #f))

  (define notice-receiver
    (let ([code (foreign-callable __collect_safe
                  (lambda (argument result)
                    (let ([c (receiving)])
                      (when (and c (pg-connection-notice-procedure c))
                        (pg-connection-notices-set! c
                          (cons (result-report c result) (pg-connection-notices c))))))
                  (uptr uptr) void)])
      (lock-object code)
      (foreign-callable-entry-point code)))

  (define (deliver-notices! c)
    (let ([notices (reverse (pg-connection-notices c))])
      (unless (null? notices)
        (pg-connection-notices-set! c '())
        (for-each
          (lambda (notice)
            (let ([proc (pg-connection-notice-procedure c)]) (when proc (proc notice))))
          notices))))

  ;; The server counts an error's position in characters, but in bytes when
  ;; its database is SQL_ASCII.
  (define (result-report c result)
    (define address (pg-connection-address c))
    (define (field code) (PQresultErrorField result (char->integer code)))
    (define (index code text)
      (let* ([position (field code)] [offset (and position (fx- (string->number position) 1))])
        (if (and offset text (not (eqv? address 0))
                 (equal? (PQparameterStatus address "server_encoding") "SQL_ASCII"))
            (byte-offset->index (string->utf8 text) offset)
            offset)))
    (make-pg-report (or (field #\V) (field #\S)) (field #\C)
      (or (field #\M) (trim-end (PQresultErrorMessage result)))
      (field #\D) (field #\H) (index #\P (pg-connection-sql c))
      (index #\p (field #\q)) (field #\q) (field #\W)
      (field #\s) (field #\t) (field #\c) (field #\d) (field #\n)
      (field #\F) (let ([line (field #\L)]) (and line (string->number line))) (field #\R)))

  ;; A wait ends when the socket is ready, when the pipe's other end is
  ;; written, or at the deadline. The byte an abandonment writes is never
  ;; read, so every wait on the connection, then and later, ends at once.
  (define (make-poll-set wake)
    (let ([fds (make-immobile-bytevector (fx* 2 pollfd-size) 0)])
      (bytevector-s32-native-set! fds (fx+ pollfd-size pollfd-fd) wake)
      (bytevector-s16-native-set! fds (fx+ pollfd-size pollfd-events) pollin)
      fds))

  (define (poll! fds socket events deadline)
    (bytevector-s32-native-set! fds pollfd-fd socket)
    (bytevector-s16-native-set! fds pollfd-events events)
    (let retry ()
      (let ([left (if deadline (max 0 (min int-max (- deadline (milliseconds)))) -1)])
        (let-values ([(n errno) (c-poll (object->reference-address fds) 2 left)])
          (keep-live fds)
          (cond
            [(fx> n 0) #t]
            [(and (fx< n 0) (not (fx= errno eintr))) #t]
            [(and deadline (>= (milliseconds) deadline)) #f]
            [else (retry)])))))

  (define (wake! c) (c-write (pg-connection-wake-out c) '#vu8(1) 1))

  ;; A lost connection is freed by whichever thread next drains the
  ;; guardian. Nothing else can reach it, a statement that a continuation
  ;; left unfinished included.
  (define lost (make-guardian))

  ;; Taking from a guardian is several steps, which two threads must not
  ;; mix. One that finds another draining leaves the work to it.
  (define lost-mutex (make-mutex))

  (define (free-lost!)
    (with-interrupts-disabled
      (when (mutex-acquire lost-mutex #f)
        (let loop ()
          (let ([c (lost)])
            (when c
              (unless (eq? (pg-connection-state c) 'closed) (free! c))
              (loop))))
        (mutex-release lost-mutex))))

  (define (free! c)
    (pg-connection-state-set! c 'closed)
    (let ([cancel (pg-connection-cancel-address c)])
      (pg-connection-cancel-address-set! c 0)
      (unless (eqv? cancel 0) (PQcancelFinish cancel)))
    (free-address! c)
    (c-close (pg-connection-wake-in c))
    (c-close (pg-connection-wake-out c)))

  (define (free-address! c)
    (let ([address (pg-connection-address c)])
      (pg-connection-address-set! c 0)
      (unless (eqv? address 0) (PQfinish address))))

  (define (leave! c)
    (pg-connection-users-set! c (fx- (pg-connection-users c) 1))
    (when (and (pg-connection-abandoned? c) (fx= 0 (pg-connection-users c)))
      (free! c))
    (changed! c))

  (define (check-connection who x)
    (unless (pg-connection? x)
      (assertion-violationf who "~s is not a PostgreSQL connection" x)))

  (define (setting? x)
    (and (pair? x) (string? (car x)) (not (string-has-nul? (car x)))
         (or (and (string? (cdr x)) (not (string-has-nul? (cdr x))))
             (and (fixnum? (cdr x)) (fx>= (cdr x) 0)))))

  (define (check-settings who x)
    (unless (or (and (string? x) (not (string-has-nul? x)))
                (and (list? x) (for-all setting? x)))
      (assertion-violationf who
        "settings are neither a URL or connection string nor a list of (name . value) pairs")))

  (define (settings-alist x)
    (if (string? x)
        (list (cons "dbname" x))
        (map (lambda (s)
               (cons (car s) (if (fixnum? (cdr s)) (number->string (cdr s)) (cdr s))))
             x)))

  (define (make-pg-connection settings)
    (define who 'make-pg-connection)
    (check-settings who settings)
    (free-lost!)
    (let ([requested (settings-alist settings)] [fds (make-bytevector 8)])
      (with-interrupts-disabled
        (unless (fx= 0 (c-pipe fds)) (errorf who "cannot make a pipe"))
        (let ([wake-in (bytevector-s32-native-ref fds 0)] [wake-out (bytevector-s32-native-ref fds 4)])
          (c-set-close-on-exec wake-in)
          (c-set-close-on-exec wake-out)
          (let ([c (new-connection requested wake-in wake-out)])
            (lost c)
            c)))))

  (define (pg-open settings)
    (check-settings 'pg-open settings)
    (let ([c (make-pg-connection settings)])
      (connect! 'pg-open c)
      c))

  (define (pg-connect! c)
    (check-connection 'pg-connect! c)
    (connect! 'pg-connect! c))

  ;; libpq looks names up inside the calls that connect, where nothing can
  ;; interrupt it, so a thread of its own makes them: the caller leaves at
  ;; once when the connection is abandoned or its time is up, and the
  ;; thread frees what it made when the lookup ends.
  (define (connect! who c)
    (deliver
      (with-state c
        (case (if (pg-connection-abandoned? c) 'closed (pg-connection-state c))
          [(new)
           (let ([requested (pg-connection-requested c)])
             (pg-connection-requested-set! c '())
             (pg-connection-operation-set! c who)
             (start-thread! c
               (lambda ()
                 (pg-connection-state-set! c 'connecting)
                 (pg-connection-users-set! c 1))
               (lambda () (run-connect! who c requested))
               (lambda ()
                 (pg-connection-state-set! c 'new)
                 (pg-connection-users-set! c 0))))]
          [(closed) (closed-failure who c)]
          [else (violation who "connection is already connected" c)])))
    (let ([in-time?
           (wait-until c
             (lambda () (not (eq? (pg-connection-state c) 'connecting)))
             (lambda () (pg-connection-call-deadline c)))])
      (cond
        [(not in-time?)
         (with-state c (abandon! c))
         (deliver (connection-failure who make-pg-connection-error #f "timeout expired"))]
        [else
         (when (eq? (pg-connection-state c) 'connecting) (raise (abandoned who)))
         (deliver-notices! c)
         (let ([outcome (pg-connection-connect-outcome c)])
           (when outcome (deliver outcome)))])))

  ;; Called with the lock held, so the thread is counted from the start.
  (define (start-thread! c enter thunk undo)
    (enter)
    (guard (x [#t (undo) (make-failure x)])
      (fork-thread thunk)
      #f))

  ;; Waits, with interrupts enabled, until ready? holds or the connection is
  ;; abandoned, and answers #t; #f when the deadline, which may change,
  ;; passes first. Chez turns a timed wait into one until a time of day, so
  ;; it is kept short enough that a clock set back cannot prolong it much.
  (define (wait-until c ready? deadline)
    (let ([lock (pg-connection-lock c)] [changed (pg-connection-changed c)])
      (with-mutex lock
        (let loop ()
          (cond
            [(or (ready?) (pg-connection-abandoned? c)) #t]
            [(deadline)
             => (lambda (at)
                  (let ([left (- at (milliseconds))])
                    (and (> left 0)
                         (begin
                           (condition-wait changed lock (milliseconds->duration (min left 1000)))
                           (loop)))))]
            [else (condition-wait changed lock) (loop)])))))

  (define (milliseconds->duration ms)
    (make-time 'time-duration (* (modulo ms 1000) 1000000) (quotient ms 1000)))

  (define (c-pointers texts)
    (let ([v (make-immobile-bytevector (fx* 8 (fx+ (length texts) 1)) 0)])
      (for-each
        (lambda (text i)
          (bytevector-u64-native-set! v (fx* 8 i) (object->reference-address text)))
        texts (iota (length texts)))
      v))

  (define (immobile-text s)
    (let* ([text (c-text s)] [n (bytevector-length text)] [copy (make-immobile-bytevector n)])
      (bytevector-copy! text 0 copy 0 n)
      copy))

  ;; Text crosses in UTF-8 whatever the settings say.
  (define (run-connect! who c requested)
    (let* ([settings (append requested '(("client_encoding" . "UTF8")))]
           [keywords (map (lambda (s) (immobile-text (car s))) settings)]
           [values (map (lambda (s) (immobile-text (cdr s))) settings)]
           [keyword-pointers (c-pointers keywords)]
           [value-pointers (c-pointers values)])
      (receiving c)
      (set-call-deadline! c (timeout-deadline (requested-timeout requested)))
      (let ([address (PQconnectStartParams (object->reference-address keyword-pointers)
                       (object->reference-address value-pointers) 1)])
        (set-call-deadline! c #f)
        (keep-live (list keywords values keyword-pointers value-pointers))
        (cond
          [(eqv? address 0)
           (finish-connect! c 0 (connection-failure who make-pg-connection-error #f "out of memory"))]
          [else
           (PQsetNoticeReceiver address notice-receiver 0)
           (let* ([invalid (invalid-timeout address)]
                  [outcome (if (or invalid (fx= (PQstatus address) connection-bad))
                               'failed
                               (drive! c address PQconnectPoll))])
             (case outcome
               [(connected) (finish-connect! c address #f)]
               [(abandoned) (finish-connect! c address (make-failure (abandoned who)))]
               [else
                (let ([sqlstate (c-string->string (+ address conn-sqlstate))])
                  (finish-connect! c address
                    (connection-failure who
                      (if (or (PQconnectionNeedsPassword address) (string=? sqlstate "28P01"))
                          make-pg-password-error
                          make-pg-connection-error)
                      (and (not (string=? sqlstate "")) sqlstate)
                      (or invalid (trim-end (PQerrorMessage address))))))]))]))
      (receiving #f)))

  (define (finish-connect! c address failure)
    (with-state c
      (pg-connection-address-set! c address)
      (pg-connection-call-deadline-set! c #f)
      (pg-connection-connect-outcome-set! c failure)
      (cond
        [(or failure (pg-connection-abandoned? c)) (pg-connection-abandoned?-set! c #t)]
        [else
         (PQsetnonblocking address 1)
         (pg-connection-cancel-address-set! c (PQcancelCreate address))
         (let ([settings (connection-settings address)])
           (pg-connection-settings-set! c settings)
           (pg-connection-encrypted?-set! c (PQsslInUse address))
           (pg-connection-verification-set! c (server-verification address settings)))
         (pg-connection-state-set! c 'idle)])
      (leave! c)))

  (define (set-call-deadline! c deadline)
    (with-state c
      (pg-connection-call-deadline-set! c deadline)
      (changed! c)))

  (define (timeout-deadline seconds) (and seconds (+ (milliseconds) (* 1000 seconds))))

  ;; As libpq reads it, with strtol: decimal digits that fit in a C int,
  ;; with a sign and white space around them, and #f for anything else.
  (define (c-integer text)
    (define n (string-length text))
    (define (white? i) (memv (string-ref text i) '(#\space #\tab #\newline #\vtab #\page #\return)))
    (define (skip-white i) (if (and (fx< i n) (white? i)) (skip-white (fx+ i 1)) i))
    (define (skip-digits i)
      (if (and (fx< i n) (char<=? #\0 (string-ref text i) #\9)) (skip-digits (fx+ i 1)) i))
    (let* ([start (skip-white 0)]
           [digits (if (and (fx< start n) (memv (string-ref text start) '(#\+ #\-))) (fx+ start 1) start)]
           [end (skip-digits digits)])
      (and (fx> end digits)
           (fx= (skip-white end) n)
           (let ([value (string->number (substring text start end))])
             (and (<= (- -1 int-max) value int-max) value)))))

  ;; #f for no limit.
  (define (timeout-seconds text)
    (let ([n (and text (c-integer text))])
      (and n (> n 0) n)))

  (define (invalid-timeout address)
    (let ([text (c-field->string address conn-connect-timeout)])
      (and text (not (c-integer text))
           (format "invalid integer value \"~a\" for connection option \"connect_timeout\"" text))))

  ;; The time a name lookup may take is needed before libpq has read its
  ;; settings. One that a service file names holds from the second address
  ;; on.
  (define (requested-timeout requested)
    (define (named name) (let ([p (assoc name (reverse requested))]) (and p (cdr p))))
    (define name "connect_timeout")
    (define (lookup settings) (let ([p (assoc name settings)]) (and p (cdr p))))
    (timeout-seconds
      (or (named name)
          (let ([database (named "dbname")])
            (and database (lookup (parse-settings database))))
          (lookup (take-options (PQconndefaults))))))

  (define (parse-settings text)
    (take-options (PQconninfoParse (c-text text) #f)))

  ;; libpq marks a password with *, but these, which log in as well as one,
  ;; only as unusual.
  (define secret-settings '("scram_client_key" "scram_server_key"))

  (define (take-options options)
    (if (eqv? options 0)
        '()
        (let loop ([p options] [settings '()])
          (let ([keyword (c-field->string p option-keyword)])
            (if keyword
                (loop (+ p option-size)
                      (let ([value (c-field->string p option-value)])
                        (if (and value (not (string=? value ""))
                                 (not (equal? (c-field->string p option-display) "*"))
                                 (not (member keyword secret-settings)))
                            (cons (cons keyword value) settings)
                            settings)))
                (begin
                  (PQconninfoFree options)
                  (reverse settings)))))))

  ;; Of several hosts and ports, the ones connected to.
  (define (connection-settings address)
    (let ([host (PQhost address)] [port (PQport address)])
      (append
        (if (and host (not (string=? host ""))) (list (cons "host" host)) '())
        (if (and port (not (string=? port ""))) (list (cons "port" port)) '())
        (remp (lambda (s) (member (car s) '("host" "port"))) (take-options (PQconninfo address))))))

  ;; libpq gives OpenSSL authorities to trust only when it has a root
  ;; certificate file, and without them accepts any certificate, so what
  ;; OpenSSL made of the certificate is asked, not concluded from sslmode.
  (define (server-verification address settings)
    (let ([ssl (if (PQsslInUse address) (PQsslStruct address "OpenSSL") 0)])
      (cond
        [(or (eqv? ssl 0) (not (= (SSL_get_verify_result ssl) x509-v-ok))) 'none]
        [(equal? (assoc "sslmode" settings) '("sslmode" . "verify-full")) 'authority-and-host]
        [else 'authority])))

  ;; Polls a connection until it is connected, or a cancel request until it
  ;; is done. libpq keeps connect_timeout, for each address in turn, only in
  ;; its own blocking loop, whose way of going on to the next address this
  ;; repeats.
  (define (drive! c address poll)
    (define fds (make-poll-set (pg-connection-wake-in c)))
    (define timeout (timeout-seconds (c-field->string address conn-connect-timeout)))
    (define (current-address)
      (cons (foreign-ref 'int address conn-host-index) (foreign-ref 'int address conn-address-index)))
    (let loop ([step polling-writing] [attempt #f] [deadline #f])
      (cond
        [(pg-connection-abandoned? c) 'abandoned]
        [(fx= step polling-ok) 'connected]
        [(fx= step polling-failed) 'failed]
        [else
         (let* ([now (current-address)]
                [deadline (if (equal? now attempt) deadline (timeout-deadline timeout))])
           (unless (poll! fds (PQsocket address) (if (fx= step polling-reading) pollin pollout) deadline)
             (appendPQExpBufferStr (+ address conn-error-message) "timeout expired\n")
             (foreign-set! 'unsigned-8 address conn-try-next-address 1)
             (foreign-set! 'int address conn-status connection-needed))
           (if (pg-connection-abandoned? c)
               'abandoned
               (begin
                 (set-call-deadline! c (timeout-deadline timeout))
                 (let ([step (poll address)])
                   (set-call-deadline! c #f)
                   (loop step now deadline)))))])))

  ;; A user of the connection that a continuation took away never comes back
  ;; to free it, and the server would keep its locks until the connection
  ;; is collected, so libpq's part is freed here. Shutting the socket down
  ;; is not enough: on macOS a server whose writes to a Unix socket wait for
  ;; a reader waits on until the socket is closed.
  (define (pg-abandon! c)
    (check-connection 'pg-abandon! c)
    (with-state c
      (unless (or (pg-connection-abandoned? c) (eq? (pg-connection-state c) 'closed))
        (pg-connection-given-up?-set! c #t)
        (abandon! c))
      (void)))

  ;; Called with the lock held. A user in the middle of a wait is woken
  ;; before the socket it waits for is closed.
  (define (abandon! c)
    (unless (or (pg-connection-abandoned? c) (eq? (pg-connection-state c) 'closed))
      (pg-connection-abandoned?-set! c #t)
      (cond
        [(fx= 0 (pg-connection-users c)) (free! c)]
        [else (wake! c) (free-address! c)])
      (changed! c))
    (void))

  (define (pg-close c)
    (define who 'pg-close)
    (check-connection who c)
    (free-lost!)
    (deliver
      (with-state c
        (if (and (memq (pg-connection-state c) '(connecting in-use)) (not (pg-connection-abandoned? c)))
            (violation who "connection is in use" c)
            (abandon! c)))))

  ;; The statement is the server's to end, asked through a connection of its
  ;; own, which names this connection and not the statement: until the
  ;; request is done, the next statement waits, or it could be the one
  ;; canceled.
  (define (pg-interrupt c)
    (define who 'pg-interrupt)
    (check-connection who c)
    (deliver (cancel! who c)))

  (define (cancel! who c)
    (let ([asked
           (with-state c
             (cond
               [(or (pg-connection-abandoned? c) (not (eq? (pg-connection-state c) 'in-use))) 'nothing]
               [(pg-connection-waiting? c)
                (unless (pg-connection-interrupted? c)
                  (pg-connection-interrupted?-set! c #t)
                  (wake! c))
                'done]
               [(pg-connection-canceling? c) 'asked]
               [else
                (or (start-thread! c
                      (lambda ()
                        (pg-connection-canceling?-set! c #t)
                        (pg-connection-users-set! c (fx+ (pg-connection-users c) 1)))
                      (lambda () (run-cancel! who c))
                      (lambda ()
                        (pg-connection-canceling?-set! c #f)
                        (pg-connection-users-set! c (fx- (pg-connection-users c) 1))))
                    'asked)]))])
      (case asked
        [(nothing) #f]
        [(done) #t]
        [(asked)
         (wait-until c (lambda () (not (pg-connection-canceling? c))) (lambda () #f))
         (let ([outcome (pg-connection-cancel-outcome c)])
           (cond
             [(pg-connection-abandoned? c) #f]
             [outcome outcome]
             [else #t]))]
        [else asked])))

  (define (run-cancel! who c)
    (let* ([request (pg-connection-cancel-address c)]
           [outcome (if (fx= 0 (PQcancelStart request)) 'failed (drive! c request PQcancelPoll))]
           [failure (and (eq? outcome 'failed)
                         (error-failure who make-pg-error
                           (client-report "ERROR" #f (trim-end (PQerrorMessage request))) '()))])
      (PQcancelReset request)
      (with-state c
        (pg-connection-cancel-outcome-set! c failure)
        (pg-connection-canceling?-set! c #f)
        (leave! c))))

  (define (take! who c waiting?)
    (let ([problem
           (with-state c
             (cond
               [(or (pg-connection-abandoned? c) (eq? (pg-connection-state c) 'closed))
                (closed-failure who c)]
               [(eq? (pg-connection-state c) 'new) (violation who "connection is not connected" c)]
               [(not (eq? (pg-connection-state c) 'idle))
                (violation who "connection is in use" c)]
               [(pg-connection-canceling? c) 'canceling]
               [else
                (pg-connection-state-set! c 'in-use)
                (pg-connection-operation-set! c who)
                (pg-connection-waiting?-set! c waiting?)
                (pg-connection-users-set! c (fx+ (pg-connection-users c) 1))
                (pg-connection-uses-set! c (+ (pg-connection-uses c) 1))
                #f]))])
      (cond
        [(eq? problem 'canceling)
         (wait-until c (lambda () (not (pg-connection-canceling? c))) (lambda () #f))
         (take! who c waiting?)]
        [else (deliver problem)])))

  (define (give-back! c)
    (with-state c
      (pg-connection-waiting?-set! c #f)
      (when (pg-connection-interrupted? c)
        (pg-connection-interrupted?-set! c #f)
        (unless (pg-connection-abandoned? c)
          (c-read (pg-connection-wake-in c) (make-bytevector 1) 1)))
      (pg-connection-sql-set! c #f)
      (pg-connection-state-set! c 'idle)
      (leave! c)))

  ;; Calls a procedure of the caller's from inside a statement. A
  ;; continuation captured there, or a handler that returns to a condition
  ;; which a guard had already unwound for, can come back after the
  ;; statement has ended, when the connection may be another thread's.
  (define (call-out c thunk)
    (let* ([use (pg-connection-uses c)] [result (thunk)])
      (unless (and (eq? (pg-connection-state c) 'in-use) (eqv? use (pg-connection-uses c)))
        (deliver (violation (pg-connection-operation c) "statement has ended" c)))
      result))

  (define (serious? x) (or (not (condition? x)) (serious-condition? x)))

  ;; Runs proc with the connection taken, and raises the failure it returns
  ;; once the connection is given back. A serious condition that leaves
  ;; proc, raised by a procedure of the caller's, ends the statement first,
  ;; and not when a handler returns to it, as the statement then goes on.
  ;; Any other condition passes on without a winder, since a guard that does
  ;; not catch it leaves and re-enters on its way to a handler that may
  ;; return. A continuation that leaves proc otherwise cannot be told from
  ;; an engine that suspends it, and the connection stays in use.
  (define (call-with-connection who c proc)
    (take! who c #f)
    (call-with-taken c proc))

  (define (call-with-taken c proc)
    (let ([given-back? #f])
      (define (finish!)
        (unless given-back?
          (set! given-back? #t)
          (give-back! c)))
      (define (end-statement!)
        (unless given-back?
          (guard (x [#t
                     (with-state c (abandon! c))
                     (finish!)
                     (unless (pg-abandoned-error? x) (raise x))])
            (discard-results! c))
          (finish!)))
      (let ([result
             (with-exception-handler
               (lambda (x)
                 (if (serious? x)
                     (call-leaving (lambda () (raise-continuable x)) end-statement!)
                     (raise-continuable x)))
               proc)])
        (finish!)
        (deliver result))))

  ;; The winder exists only while a condition passes to outer handlers, so
  ;; an engine that suspends the thunk that raised it does not run it.
  (define (call-leaving thunk leave!)
    (let ([returned? #f])
      (dynamic-wind
        void
        (lambda ()
          (call-with-values thunk
            (lambda results
              (set! returned? #t)
              (apply values results))))
        (lambda () (unless returned? (leave!))))))

  (define (await! c events deadline)
    (let ([socket (with-libpq (c address) (PQsocket address))])
      (or (fx< socket 0) (poll! (pg-connection-poll-set c) socket events deadline))))

  (define (check-kept c)
    (when (pg-connection-abandoned? c) (raise (abandoned (pg-connection-operation c)))))

  ;; #f when the connection is lost; what libpq gives next says how.
  (define (read-input! c)
    (with-libpq (c address) (fx= 1 (PQconsumeInput address))))

  (define (await-input! c)
    (await! c pollin #f)
    (read-input! c))

  ;; While the server cannot take more, it may be waiting for its own
  ;; messages to be read. A failure to send shows in the results.
  (define (flush! c)
    (let loop ()
      (check-kept c)
      (when (fx= 1 (with-libpq (c address) (PQflush address)))
        (await! c (fxior pollin pollout) #f)
        (when (read-input! c) (loop)))))

  (define-record-type exchange
    (nongenerative) (sealed #t)
    (fields on-chunk copy-in copy-out (mutable columns) (mutable tags) (mutable failure)
            (mutable stopped?))
    (protocol
      (lambda (new)
        (lambda (on-chunk copy-in copy-out)
          (new on-chunk copy-in copy-out #f '() #f #f)))))

  ;; A report of the server's, or a failure of this library's; the first
  ;; counts.
  (define (fail! x failure)
    (unless (exchange-failure x) (exchange-failure-set! x failure)))

  (define-record-type pg-column
    (nongenerative) (sealed #t)
    (fields name type modifier table table-column))

  (define (read-columns result)
    (let* ([n (PQnfields result)] [columns (make-vector n)])
      (do ([i 0 (fx+ i 1)]) ((fx= i n) columns)
        (let ([table (PQftable result i)])
          (vector-set! columns i
            (if (eqv? table 0)
                (make-pg-column (PQfname result i) (PQftype result i) (PQfmod result i) #f #f)
                (make-pg-column (PQfname result i) (PQftype result i) (PQfmod result i) table
                  (PQftablecol result i))))))))

  ;; The cells of a chunk lie end to end in bytes; ends holds where each
  ;; ends, complemented for a NULL, whose text is empty.
  (define-record-type chunk (nongenerative) (sealed #t) (fields rows columns utf-8? bytes ends))

  (define (read-chunk result rows columns utf-8?)
    (let* ([ends (make-fxvector (fx* rows columns))]
           [size (let row ([i 0] [cell 0] [end 0])
                   (if (fx= i rows)
                       end
                       (let column ([j 0] [cell cell] [end end])
                         (if (fx= j columns)
                             (row (fx+ i 1) cell end)
                             (let* ([n (PQgetlength result i j)] [end (fx+ end n)])
                               (fxvector-set! ends cell
                                 (if (and (fx= n 0) (PQgetisnull result i j)) (fxnot end) end))
                               (column (fx+ j 1) (fx+ cell 1) end))))))]
           [bytes (make-bytevector size)]
           [base (object->reference-address bytes)])
      (let row ([i 0] [cell 0] [start 0])
        (unless (fx= i rows)
          (let column ([j 0] [cell cell] [start start])
            (if (fx= j columns)
                (row (fx+ i 1) cell start)
                (let ([end (fxvector-ref ends cell)])
                  (cond
                    [(fx> end start)
                     (memcpy-to-address (fx+ base start) (PQgetvalue result i j) (fx- end start))
                     (column (fx+ j 1) (fx+ cell 1) end)]
                    [else (column (fx+ j 1) (fx+ cell 1) start)]))))))
      (keep-live bytes)
      (make-chunk rows columns utf-8? bytes ends)))

  (define (read-result! c x address result)
    (let ([status (PQresultStatus result)])
      (define (tag!)
        (let ([tag (PQcmdStatus result)])
          (unless (string=? tag "") (exchange-tags-set! x (cons tag (exchange-tags x))))))
      (cond
        [(or (fx= status result-tuples-chunk) (fx= status result-tuples-ok))
         (unless (exchange-columns x) (exchange-columns-set! x (read-columns result)))
         (tag!)
         (let ([rows (PQntuples result)])
           (and (fx> rows 0)
                (read-chunk result rows (PQnfields result)
                  (utf-8-connection? address))))]
        [(fx= status result-command-ok) (tag!) #f]
        [(fx= status result-empty-query) #f]
        [(fx= status result-copy-in) 'copy-in]
        [(or (fx= status result-copy-out) (fx= status result-copy-both)) 'copy-out]
        [else
         (fail! x (result-report c result))
         #f])))

  ;; The report that ends a connection comes before its end does, so only
  ;; when nothing is left to read can a lost connection be told.
  (define (outcome-failure c x)
    (let ([failure (exchange-failure x)])
      (if (pg-report? failure)
          (error-failure (pg-connection-operation c)
            (if (with-libpq (c address) (fx= (PQstatus address) connection-bad))
                make-pg-connection-error
                make-pg-error)
            failure (list (pg-connection-sql c)))
          failure)))

  (define (next-result! c read)
    (check-kept c)
    (with-libpq (c address)
      (if (PQisBusy address)
          'busy
          (let ([result (PQgetResult address)])
            (if (eqv? result 0)
                'none
                (let ([r (read address result)])
                  (PQclear result)
                  r))))))

  (define (run-exchange! c x)
    (define (read address result) (read-result! c x address result))
    (flush! c)
    (let loop ()
      (let ([r (next-result! c read)])
        (call-out c (lambda () (deliver-notices! c)))
        (cond
          [(eq? r 'none) (outcome-failure c x)]
          [(eq? r 'busy) (await-input! c) (loop)]
          [(chunk? r)
           (unless (call-out c (lambda () ((exchange-on-chunk x) x r)))
             (exchange-stopped?-set! x #t)
             (discard-results! c))
           (loop)]
          [(eq? r 'copy-in) ((exchange-copy-in x) x) (loop)]
          [(eq? r 'copy-out) ((exchange-copy-out x) x) (loop)]
          [else (loop)]))))

  (define (refuse-copy-in c)
    (lambda (x)
      (fail! x
        (violation (pg-connection-operation c) "COPY from the client needs pg-copy-in" (pg-connection-sql c)))
      (end-copy-in! c (c-text "COPY from the client was not expected"))))

  (define (refuse-copy-out c)
    (lambda (x)
      (fail! x
        (violation (pg-connection-operation c) "COPY to the client needs pg-copy-out" (pg-connection-sql c)))
      (discard-results! c)))

  ;; What is left of a statement is read and thrown away, since the
  ;; connection takes no other until then. One that is still running is
  ;; canceled first.
  (define (discard-results! c)
    (define (read address result) (PQresultStatus result))
    (define (drop-notices!) (pg-connection-notices-set! c '()))
    (define (drain! wait?)
      (let loop ()
        (let ([r (next-result! c read)])
          (drop-notices!)
          (cond
            [(eq? r 'none) #t]
            [(eq? r 'busy) (and wait? (begin (await-input! c) (loop)))]
            [(fx= r result-copy-in) (end-copy-in! c (c-text "COPY was given up")) (loop)]
            [(or (fx= r result-copy-out) (fx= r result-copy-both))
             (and wait? (begin (read-copy! c (lambda (bytes) (void)) drop-notices!) (loop)))]
            [else (loop)]))))
    (read-input! c)
    (unless (drain! #f)
      (cancel! (pg-connection-operation c) c)
      (drain! #t)))

  (define (check-sql who sql)
    (unless (string? sql) (assertion-violationf who "~s is not SQL text" sql))
    (when (string-has-nul? sql) (assertion-violationf who "SQL text holds a NUL character: ~s" sql)))

  (define (check-arguments who arguments)
    (for-each
      (lambda (v)
        (cond
          [(string? v)
           (when (string-has-nul? v)
             (assertion-violationf who "PostgreSQL's text cannot hold a NUL character: ~s" v))]
          [(or (not v) (bytevector? v) (and (integer? v) (exact? v))) (void)]
          [else
           (assertion-violationf who
             "~s is not a value to send: a string, an exact integer, a bytevector or #f" v)]))
      arguments))

  (define (check-procedure who x)
    (unless (procedure? x) (assertion-violationf who "~s is not a procedure" x)))

  ;; SET client_encoding makes the server read and write another encoding,
  ;; or, with SQL_ASCII, the bytes as the database has them. A database that
  ;; is itself SQL_ASCII holds bytes of any kind, and only that setting
  ;; reads one that is not UTF-8.
  (define (utf-8-connection? address)
    (let ([encoding (PQclientEncoding address)])
      (or (fx= encoding encoding-utf8)
          (and (fx= encoding encoding-none)
               (member (PQparameterStatus address "server_encoding") '("UTF8" "SQL_ASCII"))
               #t))))

  (define (encoding-problem who c text)
    (and (not (string-ascii? text))
         (not (with-libpq (c address) (utf-8-connection? address)))
         (violation who "text is not ASCII, and client_encoding is not UTF8" text)))

  (define bytea-type 17)

  ;; The values follow each other in one bytevector, each with a NUL after
  ;; it, so that only one address has to be right during the call.
  (define (send-statement! c sql arguments)
    (let* ([sql (c-text sql)]
           [n (length arguments)]
           [values (map (lambda (v)
                          (cond
                            [(string? v) (string->utf8 v)]
                            [(or (not v) (bytevector? v)) v]
                            [else (string->utf8 (number->string v))]))
                        arguments)]
           [sizes (map (lambda (v) (if v (fx+ (bytevector-length v) 1) 0)) values)]
           [texts (make-bytevector (fold-left fx+ 0 sizes) 0)]
           [types (make-bytevector (fx* 4 n) 0)]
           [pointers (make-bytevector (fx* 8 n) 0)]
           [lengths (make-bytevector (fx* 4 n) 0)]
           [formats (make-bytevector (fx* 4 n) 0)])
      (let loop ([arguments arguments] [values values] [at 0] [i 0])
        (unless (null? values)
          (let ([v (car values)])
            (cond
              [v
               (bytevector-copy! v 0 texts at (bytevector-length v))
               (bytevector-s64-native-set! pointers (fx* 8 i) at)
               (when (bytevector? (car arguments))
                 (bytevector-u32-native-set! types (fx* 4 i) bytea-type)
                 (bytevector-s32-native-set! lengths (fx* 4 i) (bytevector-length v))
                 (bytevector-s32-native-set! formats (fx* 4 i) 1))
               (loop (cdr arguments) (cdr values) (fx+ at (bytevector-length v) 1) (fx+ i 1))]
              [else
               (bytevector-s64-native-set! pointers (fx* 8 i) -1)
               (loop (cdr arguments) (cdr values) at (fx+ i 1))]))))
      (with-libpq (c address)
        (let ([base (object->reference-address texts)])
          (do ([i 0 (fx+ i 1)]) ((fx= i n))
            (let ([at (bytevector-s64-native-ref pointers (fx* 8 i))])
              (bytevector-s64-native-set! pointers (fx* 8 i) (if (fx< at 0) 0 (fx+ base at)))))
          (let ([sent (PQsendQueryParams address sql n types pointers lengths formats 0)])
            (keep-live texts)
            (send-failure c address sent))))))

  (define (send-failure c address sent)
    (and (fx= sent 0)
         (let ([who (pg-connection-operation c)] [text (trim-end (PQerrorMessage address))])
           (if (fx= (PQstatus address) connection-bad)
               (connection-failure who make-pg-connection-error #f text)
               (error-failure who make-pg-error (client-report "ERROR" #f text) '())))))

  (define (run-statement! who c sql arguments on-chunk copy-in copy-out)
    (pg-connection-sql-set! c sql)
    (let ([x (make-exchange on-chunk copy-in copy-out)])
      (or (encoding-problem who c sql)
          (exists (lambda (v) (and (string? v) (encoding-problem who c v))) arguments)
          (send-statement! c sql arguments)
          (begin
            (with-libpq (c address) (PQsetChunkedRowsMode address (pg-connection-rows-per-page c)))
            (cond
              [(run-exchange! c x)]
              [(or (pair? (exchange-tags x)) (exchange-stopped? x)) x]
              [else (violation who "SQL text holds no statement" sql)])))))

  (define (statement who c sql arguments on-chunk)
    (call-with-connection who c
      (lambda ()
        (run-statement! who c sql arguments on-chunk (refuse-copy-in c) (refuse-copy-out c)))))

  (define (check-statement who c sql arguments)
    (check-connection who c)
    (check-sql who sql)
    (check-arguments who arguments))

  (define (exchange-tag x) (let ([tags (exchange-tags x)]) (and (pair? tags) (car tags))))

  (define (skip-chunk x chunk) #t)

  (define (pg-execute c sql . arguments)
    (define who 'pg-execute)
    (check-statement who c sql arguments)
    (exchange-tag (statement who c sql arguments skip-chunk)))

  (define (pg-execute-script c sql)
    (define who 'pg-execute-script)
    (check-connection who c)
    (check-sql who sql)
    (call-with-connection who c
      (lambda ()
        (pg-connection-sql-set! c sql)
        (let ([x (make-exchange skip-chunk (refuse-copy-in c) (refuse-copy-out c))] [text (c-text sql)])
          (or (encoding-problem who c sql)
              (with-libpq (c address) (send-failure c address (PQsendQuery address text)))
              (begin
                (with-libpq (c address) (PQsetChunkedRowsMode address (pg-connection-rows-per-page c)))
                (or (run-exchange! c x) (reverse (exchange-tags x)))))))))

  ;; A result keeps its chunks as they came and makes a string when a cell is
  ;; asked for: a hundred thousand rows of strings take four times the
  ;; memory. Every chunk but the last has chunk-size rows.
  (define-record-type (pg-result new-result pg-result?)
    (nongenerative) (sealed #t)
    (fields columns tag row-count chunk-size chunks))

  (define (make-result columns tag chunks)
    (new-result (or columns (vector)) tag
      (fold-left (lambda (n chunk) (fx+ n (chunk-rows chunk))) 0 chunks)
      (if (null? chunks) 1 (chunk-rows (car chunks)))
      (list->vector chunks)))

  (define (pg-query c sql . arguments)
    (define who 'pg-query)
    (check-statement who c sql arguments)
    (let* ([chunks '()]
           [x (statement who c sql arguments
                (lambda (x chunk)
                  (set! chunks (cons chunk chunks))
                  #t))])
      (make-result (exchange-columns x) (exchange-tag x) (reverse chunks))))

  ;; libpq gathers a whole page before it gives any of it up, and a row can
  ;; be a gigabyte.
  (define (pg-set-rows-per-page! c n)
    (check-connection 'pg-set-rows-per-page! c)
    (unless (and (fixnum? n) (fx<= 1 n #x7FFFFFFF)) (assertion-violation 'pg-set-rows-per-page! "not a number of rows" n))
    (pg-connection-rows-per-page-set! c n))

  (define (pg-query-pages proc c sql . arguments)
    (define who 'pg-query-pages)
    (check-procedure who proc)
    (check-statement who c sql arguments)
    (call-with-connection who c
      (lambda ()
        (let* ([paged? #f]
               [x (run-statement! who c sql arguments
                    (lambda (x chunk)
                      (set! paged? #t)
                      (proc (make-result (exchange-columns x) #f (list chunk))))
                    (refuse-copy-in c) (refuse-copy-out c))])
          (cond
            [(failure? x) x]
            [(exchange-stopped? x) #f]
            [else
             (when (and (exchange-columns x) (not paged?))
               (proc (make-result (exchange-columns x) #f '())))
             (exchange-tag x)])))))

  (define (check-result who x)
    (unless (pg-result? x) (assertion-violationf who "~s is not a result" x)))

  (define (locate who result row)
    (check-result who result)
    (unless (and (fixnum? row) (fx<= 0 row) (fx< row (pg-result-row-count result)))
      (assertion-violationf who "~s is not a row of the result" row))
    (let ([size (pg-result-chunk-size result)])
      (values (vector-ref (pg-result-chunks result) (fxquotient row size)) (fxremainder row size))))

  (define (check-column who result column)
    (unless (and (fixnum? column) (fx<= 0 column) (fx< column (vector-length (pg-result-columns result))))
      (assertion-violationf who "~s is not a column of the result" column)))

  (define (cell-start chunk cell)
    (if (fx= cell 0)
        0
        (let ([end (fxvector-ref (chunk-ends chunk) (fx- cell 1))])
          (if (fx< end 0) (fxnot end) end))))

  (define (cell-bytes chunk cell)
    (let ([start (cell-start chunk cell)] [end (fxvector-ref (chunk-ends chunk) cell)])
      (and (fx>= end 0) (subbytes (chunk-bytes chunk) start end))))

  (define (subbytes bytes start end)
    (let ([copy (make-bytevector (fx- end start))])
      (bytevector-copy! bytes start copy 0 (fx- end start))
      copy))

  (define (cell-text who chunk columns row column)
    (let* ([cell (fx+ (fx* row (chunk-columns chunk)) column)]
           [end (fxvector-ref (chunk-ends chunk) cell)])
      (and (fx>= end 0)
           (let ([start (cell-start chunk cell)] [bytes (chunk-bytes chunk)])
             (or (ascii->string bytes start end)
                 (and (chunk-utf-8? chunk) (utf8->text (subbytes bytes start end)))
                 (raise
                   (condition (make-pg-decoding-error) (make-who-condition who)
                     (make-message-condition "column's text is not UTF-8")
                     (make-irritants-condition
                       (list column (pg-column-name (vector-ref columns column)))))))))))

  ;; Most cells are short ASCII, for which this loop beats copying the bytes
  ;; for utf8->string.
  (define (ascii->string bytes start end)
    (let ([s (make-string (fx- end start))])
      (let loop ([i start] [j 0])
        (if (fx= i end)
            s
            (let ([b (bytevector-u8-ref bytes i)])
              (and (fx< b #x80)
                   (begin
                     (string-set! s j (integer->char b))
                     (loop (fx+ i 1) (fx+ j 1)))))))))

  ;; utf8->string replaces a byte that is not UTF-8 with U+FFFD, which valid
  ;; text may also hold, so only text holding it is encoded again to compare;
  ;; and it drops a leading U+FEFF as a byte order mark, which in
  ;; PostgreSQL's text is a character like any other.
  (define (utf8->text bytes)
    (let ([s (if (and (fx>= (bytevector-length bytes) 3)
                      (fx= (bytevector-u8-ref bytes 0) #xEF)
                      (fx= (bytevector-u8-ref bytes 1) #xBB)
                      (fx= (bytevector-u8-ref bytes 2) #xBF))
                 (string-append "\xFEFF;" (utf8->string bytes))
                 (utf8->string bytes))])
      (and (or (not (string-has-replacement? s)) (equal? (string->utf8 s) bytes)) s)))

  (define (string-has-replacement? s)
    (let ([n (string-length s)])
      (let loop ([i 0])
        (and (fx< i n) (or (char=? (string-ref s i) #\xFFFD) (loop (fx+ i 1)))))))

  (define (row-vector who chunk columns row)
    (let* ([n (vector-length columns)] [v (make-vector n)])
      (do ([i 0 (fx+ i 1)]) ((fx= i n) v)
        (vector-set! v i (cell-text who chunk columns row i)))))

  (define (row-list who chunk columns row)
    (let loop ([i (fx- (vector-length columns) 1)] [cells '()])
      (if (fx< i 0)
          cells
          (loop (fx- i 1) (cons (cell-text who chunk columns row i) cells)))))

  (define (pg-result-ref result row column)
    (define who 'pg-result-ref)
    (let-values ([(chunk row) (locate who result row)])
      (check-column who result column)
      (cell-text who chunk (pg-result-columns result) row column)))

  (define (pg-result-bytes result row column)
    (define who 'pg-result-bytes)
    (let-values ([(chunk row) (locate who result row)])
      (check-column who result column)
      (cell-bytes chunk (fx+ (fx* row (chunk-columns chunk)) column))))

  (define (pg-result-row result row)
    (define who 'pg-result-row)
    (let-values ([(chunk row) (locate who result row)])
      (row-vector who chunk (pg-result-columns result) row)))

  (define (fold-rows who read-row proc acc c sql arguments)
    (statement who c sql arguments
      (lambda (x chunk)
        (let ([columns (exchange-columns x)] [n (chunk-rows chunk)])
          (do ([row 0 (fx+ row 1)]) ((fx= row n) #t)
            (set! acc (proc acc (read-row who chunk columns row)))))))
    acc)

  (define (pg-fold proc init c sql . arguments)
    (define who 'pg-fold)
    (check-procedure who proc)
    (check-statement who c sql arguments)
    (fold-rows who row-list (lambda (acc row) (apply proc acc row)) init c sql arguments))

  (define (pg-for-each proc c sql . arguments)
    (define who 'pg-for-each)
    (check-procedure who proc)
    (check-statement who c sql arguments)
    (fold-rows who row-list (lambda (acc row) (apply proc row) (void)) (void) c sql arguments))

  (define (pg-rows c sql . arguments)
    (define who 'pg-rows)
    (check-statement who c sql arguments)
    (reverse (fold-rows who row-vector (lambda (rows row) (cons row rows)) '() c sql arguments)))

  ;; The statement runs to its end whatever is read of it: ending it early
  ;; would undo what it wrote.
  (define (first-row who c sql arguments)
    (let ([row #f])
      (statement who c sql arguments
        (lambda (x chunk)
          (unless row (set! row (row-vector who chunk (exchange-columns x) 0)))
          #t))
      row))

  (define (pg-row c sql . arguments)
    (define who 'pg-row)
    (check-statement who c sql arguments)
    (first-row who c sql arguments))

  (define (pg-value c sql . arguments)
    (define who 'pg-value)
    (check-statement who c sql arguments)
    (let ([row (first-row who c sql arguments)])
      (unless (and row (fx> (vector-length row) 0))
        (raise
          (condition (make-pg-no-row-error) (make-who-condition who)
            (make-message-condition "query returned no row") (make-irritants-condition (list sql)))))
      (vector-ref row 0)))

  (define (pg-tag-row-count tag)
    (unless (string? tag) (assertion-violationf 'pg-tag-row-count "~s is not a command tag" tag))
    (let loop ([i (string-length tag)])
      (if (and (fx> i 0) (char<=? #\0 (string-ref tag (fx- i 1)) #\9))
          (loop (fx- i 1))
          (string->number (substring tag i (string-length tag))))))

  ;; bytea's text is \x and hexadecimal, or, when bytea_output is escape,
  ;; ASCII with \\ for a backslash and \ooo for other bytes.
  (define (pg-bytea->bytevector text)
    (define who 'pg-bytea->bytevector)
    (define (invalid) (assertion-violationf who "~s is not bytea's text" text))
    (define (digit i radix)
      (or (and (fx< i (string-length text))
               (digit-value (string-ref text i) radix))
          (invalid)))
    (unless (string? text) (invalid))
    (let ([n (string-length text)])
      (if (and (fx>= n 2) (string=? (substring text 0 2) "\\x"))
          (let ([bytes (make-bytevector (fxquotient (fx- n 1) 2))])
            (do ([i 2 (fx+ i 2)]) ((fx>= i n) bytes)
              (bytevector-u8-set! bytes (fx- (fxquotient i 2) 1)
                (fx+ (fx* 16 (digit i 16)) (digit (fx+ i 1) 16)))))
          (let-values ([(port extract) (open-bytevector-output-port)])
            (let loop ([i 0])
              (when (fx< i n)
                (let ([c (string-ref text i)])
                  (cond
                    [(char>=? c #\x80) (invalid)]
                    [(not (char=? c #\\)) (put-u8 port (char->integer c)) (loop (fx+ i 1))]
                    [(and (fx< (fx+ i 1) n) (char=? (string-ref text (fx+ i 1)) #\\))
                     (put-u8 port (char->integer c))
                     (loop (fx+ i 2))]
                    [else
                     (let ([byte (fx+ (fx* 64 (digit (fx+ i 1) 8)) (fx* 8 (digit (fx+ i 2) 8))
                                      (digit (fx+ i 3) 8))])
                       (when (fx> byte 255) (invalid))
                       (put-u8 port byte)
                       (loop (fx+ i 4)))]))))
            (extract)))))

  (define (digit-value c radix)
    (let ([d (cond
               [(char<=? #\0 c #\9) (fx- (char->integer c) 48)]
               [(char<=? #\a c #\f) (fx- (char->integer c) 87)]
               [(char<=? #\A c #\F) (fx- (char->integer c) 55)]
               [else 16])])
      (and (fx< d radix) d)))

  (define (pg-connection-settings c)
    (check-connection 'pg-connection-settings c)
    (map (lambda (s) (cons (car s) (cdr s)))
         (connected-fact 'pg-connection-settings c pg-connection-settings*)))

  (define (pg-encrypted? c)
    (check-connection 'pg-encrypted? c)
    (connected-fact 'pg-encrypted? c pg-connection-encrypted?))

  (define (pg-server-verification c)
    (check-connection 'pg-server-verification c)
    (connected-fact 'pg-server-verification c pg-connection-verification))

  ;; What was settled when the connection was made is still true, and worth
  ;; asking, once it is closed.
  (define (connected-fact who c read)
    (when (null? (pg-connection-settings* c))
      (assertion-violationf who "connection was never made: ~s" c))
    (read c))

  (define (transaction-status who c)
    (deliver
      (with-state c
        (case (if (pg-connection-abandoned? c) 'closed (pg-connection-state c))
          [(new connecting) (violation who "connection is not connected" c)]
          [(closed) (closed-failure who c)]
          [(in-use) 'active]
          [else
           (let ([status (PQtransactionStatus (pg-connection-address c))])
             (cond
               [(fx= status transaction-idle) 'idle]
               [(fx= status transaction-active) 'active]
               [(fx= status transaction-open) 'open]
               [(fx= status transaction-failed) 'failed]
               [else 'unknown]))]))))

  (define (pg-transaction-status c)
    (check-connection 'pg-transaction-status c)
    (transaction-status 'pg-transaction-status c))

  ;; The server reports a few of its settings, and again when they change.
  (define (pg-server-setting c name)
    (define who 'pg-server-setting)
    (check-connection who c)
    (unless (string? name) (assertion-violationf who "~s is not a setting's name" name))
    (call-with-connection who c
      (lambda () (with-libpq (c address) (PQparameterStatus address name)))))

  (define (begin-sql who options)
    (define levels '(read-committed repeatable-read serializable))
    (unless (and (enum-set? options) (enum-set-subset? options (enum-set-universe (pg-transaction-options))))
      (assertion-violationf who "~s is not a set of transaction options" options))
    (let ([given (enum-set->list options)])
      (when (or (> (length (filter (lambda (o) (memq o levels)) given)) 1)
                (and (memq 'read-only given) (memq 'read-write given)))
        (assertion-violationf who "~s exclude each other" given))
      (fold-left
        (lambda (sql option)
          (string-append sql
            (case option
              [(read-committed) " ISOLATION LEVEL READ COMMITTED"]
              [(repeatable-read) " ISOLATION LEVEL REPEATABLE READ"]
              [(serializable) " ISOLATION LEVEL SERIALIZABLE"]
              [(read-only) " READ ONLY"]
              [(read-write) " READ WRITE"]
              [else " DEFERRABLE"])))
        "BEGIN" given)))

  (define (run-sql who c sql) (exchange-tag (statement who c sql '() skip-chunk)))

  (define pg-begin
    (case-lambda
      [(c) (pg-begin c (pg-transaction-options))]
      [(c options)
       (define who 'pg-begin)
       (check-connection who c)
       (run-sql who c (begin-sql who options))
       (void)]))

  (define (pg-commit c)
    (check-connection 'pg-commit c)
    (commit! 'pg-commit c))

  ;; The server answers COMMIT in a failed transaction with ROLLBACK, and
  ;; with no error.
  (define (commit! who c)
    (when (equal? (run-sql who c "COMMIT") "ROLLBACK")
      (deliver
        (error-failure who make-pg-error
          (client-report "ERROR" "25P02"
            "the transaction had failed, so the server rolled it back instead of committing it")
          '()))))

  (define (pg-rollback c)
    (check-connection 'pg-rollback c)
    (run-sql 'pg-rollback c "ROLLBACK")
    (void))

  (define savepoint "\"pg-transaction\"")

  ;; Any condition that reaches the transaction rolls it back and is raised
  ;; again. A winder would also roll back a transaction whose thread an
  ;; engine or a coroutine merely suspended, and one that exists only while
  ;; a condition passes to outer handlers runs when a guard there leaves to
  ;; test its clauses and re-enters to pass the condition on, after which
  ;; the thunk could go on outside the transaction.
  (define pg-call-with-transaction
    (case-lambda
      [(c thunk) (call-with-transaction 'pg-call-with-transaction c thunk #f)]
      [(c thunk options) (call-with-transaction 'pg-call-with-transaction c thunk options)]))

  (define (call-with-transaction who c thunk options)
    (check-connection who c)
    (check-procedure who thunk)
    (let ([begin-text (begin-sql who (or options (pg-transaction-options)))]
          [outer? (not (memq (transaction-status who c) '(open failed)))])
      (when (and options (not outer?))
        (assertion-violationf who "a transaction inside another cannot have options: ~s"
          (enum-set->list options)))
      (let ([finished? #f])
        (define (undo!)
          (unless finished?
            (set! finished? #t)
            (when (in-transaction? c)
              ;; The server rolls back what a lost connection had begun.
              (guard (x [(pg-connection-error? x) (void)])
                (cond
                  [outer? (run-sql who c "ROLLBACK")]
                  [else
                   (run-sql who c (string-append "ROLLBACK TO " savepoint))
                   (run-sql who c (string-append "RELEASE " savepoint))])))))
        (define (undoing thunk)
          (guard (x [#t (undo!) (raise x)])
            (thunk)))
        (run-sql who c (if outer? begin-text (string-append "SAVEPOINT " savepoint)))
        (call-with-values
          (lambda () (undoing thunk))
          (lambda results
            (unless finished?
              (undoing
                (lambda ()
                  (if outer? (commit! who c) (run-sql who c (string-append "RELEASE " savepoint)))
                  (set! finished? #t))))
            (apply values results))))))

  (define (in-transaction? c)
    (with-state c
      (and (eq? (pg-connection-state c) 'idle)
           (let ([status (PQtransactionStatus (pg-connection-address c))])
             (or (fx= status transaction-open) (fx= status transaction-failed))))))

  (define (end-copy-in! c message)
    (with-libpq (c address) (PQputCopyEnd address message))
    (flush! c))

  ;; #f when the connection is lost.
  (define (put-copy! c bytes)
    (let loop ()
      (check-kept c)
      (let ([n (with-libpq (c address) (PQputCopyData address bytes (bytevector-length bytes)))])
        (cond
          [(fx> n 0) (flush! c) #t]
          [(fx= n 0) (await! c pollout #f) (loop)]
          [else #f]))))

  ;; libpq gives each piece of data in memory of its own.
  (define (read-copy! c proc deliver!)
    (let ([cell (make-bytevector 8)])
      (let loop ()
        (check-kept c)
        (let ([r (with-libpq (c address)
                   (let ([n (PQgetCopyData address cell 1)])
                     (cond
                       [(fx> n 0)
                        (let ([bytes (make-bytevector n)] [p (bytevector-u64-native-ref cell 0)])
                          (memcpy-from-c bytes p n)
                          (PQfreemem p)
                          bytes)]
                       [else (fx= n 0)])))])
          (deliver!)
          (cond
            [(bytevector? r) (call-out c (lambda () (proc r))) (loop)]
            [r (when (await-input! c) (loop))])))))

  (define (check-copied who c sql copied? x)
    (cond
      [(failure? x) x]
      [copied? (exchange-tag x)]
      [else (violation who "statement copies nothing in this direction" sql)]))

  (define (pg-copy-out proc c sql)
    (define who 'pg-copy-out)
    (check-procedure who proc)
    (check-statement who c sql '())
    (call-with-connection who c
      (lambda ()
        (let* ([copied? #f]
               [x (run-statement! who c sql '() skip-chunk (refuse-copy-in c)
                    (lambda (x)
                      (set! copied? #t)
                      (read-copy! c proc (lambda () (call-out c (lambda () (deliver-notices! c)))))))])
          (check-copied who c sql copied? x)))))

  (define (pg-copy-in read c sql)
    (define who 'pg-copy-in)
    (check-procedure who read)
    (check-statement who c sql '())
    (call-with-connection who c
      (lambda ()
        (let* ([copied? #f]
               [x (run-statement! who c sql '() skip-chunk
                    (lambda (x)
                      (set! copied? #t)
                      (let loop ()
                        (let ([bytes (call-out c read)])
                          (cond
                            [(bytevector? bytes) (when (put-copy! c bytes) (loop))]
                            [(or (not bytes) (eof-object? bytes)) (end-copy-in! c #f)]
                            [else
                             (assertion-violationf who
                               "~s is neither a bytevector nor an end of file" bytes)]))))
                    (refuse-copy-out c))])
          (check-copied who c sql copied? x)))))

  (define (pg-set-notice-procedure! c proc)
    (define who 'pg-set-notice-procedure!)
    (check-connection who c)
    (unless (or (not proc) (procedure? proc))
      (assertion-violationf who "~s is neither a procedure nor #f" proc))
    (pg-connection-notice-procedure-set! c proc))

  (define-record-type pg-notification
    (nongenerative) (sealed #t)
    (fields channel payload process))

  (define pg-wait-notification
    (case-lambda
      [(c) (wait-notification c #f)]
      [(c timeout)
       (unless (and (fixnum? timeout) (fx>= timeout 0))
         (assertion-violationf 'pg-wait-notification "~s is not a number of milliseconds" timeout))
       (wait-notification c timeout)]))

  (define (wait-notification c timeout)
    (define who 'pg-wait-notification)
    (define deadline (and timeout (+ (milliseconds) timeout)))
    (check-connection who c)
    ;; An interrupt must find a wait to end, and not a statement, as soon
    ;; as it finds the connection in use.
    (take! who c #t)
    (call-with-taken c
      (lambda ()
        (let loop ()
          (check-kept c)
          (let ([r (with-libpq (c address)
                     (let ([p (PQnotifies address)])
                       (cond
                         [(eqv? p 0) (fx= (PQstatus address) connection-ok)]
                         [else
                          (let ([n (make-pg-notification (c-field->string p notify-channel)
                                     (c-field->string p notify-payload)
                                     (foreign-ref 'int p notify-process))])
                            (PQfreemem p)
                            n)])))])
            (call-out c (lambda () (deliver-notices! c)))
            (cond
              [(pg-notification? r) r]
              [(not r)
               (with-libpq (c address)
                 (connection-failure who make-pg-connection-error #f
                   (trim-end (PQerrorMessage address))))]
              [(pg-connection-interrupted? c) #f]
              [(await! c pollin deadline) (read-input! c) (loop)]
              [else #f]))))))

  ;; The settings a connection was asked for hold its password.
  (record-writer (record-type-descriptor pg-connection)
    (lambda (c p wr)
      (fprintf p "#<pg-connection ~a>" (pg-connection-state c)))))
