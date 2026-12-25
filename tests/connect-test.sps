(import (chezscheme) (test) (libpq) (support))

(define whoami "select current_user || '@' || current_database() || ' ' || coalesce(host(inet_server_addr()), 'socket')")

(define (setting c name) (cdr (assoc name (pg-connection-settings c))))

(define (scratch-file name mode text)
  (let ([path (string-append folder "/" name)])
    (call-with-output-file path (lambda (p) (display text p)) 'truncate)
    (chmod path mode)
    path))

(define url (format "postgresql://tester@localhost:~a/postgres" port))

(test "connects from names and values, a connection string and a URL"
  (for-each
    (lambda (settings expected)
      (check-equal? expected (with-connection-to settings (lambda (c) (pg-value c whoami)))))
    (list
      local-settings
      tcp-settings
      (format "host=~a/socket port=~a user=tester password='pencil 7' dbname=postgres" folder port)
      (format "postgresql://tester:pencil%207@127.0.0.1:~a/postgres" port)
      (list (cons "dbname" (format "postgresql://nobody@127.0.0.1:~a/postgres" port))
            '("user" . "tester") '("password" . "pencil 7")))
    '("tester@postgres socket" "tester@postgres 127.0.0.1" "tester@postgres socket"
      "tester@postgres 127.0.0.1" "tester@postgres 127.0.0.1")))

(test "a password file, a service file and PG variables fill what the settings leave out"
  (let ([passwords (scratch-file "passwords" #o600 (format "localhost:~a:*:tester:pencil 7\n" port))]
        [services (scratch-file "services" #o600
                    (format "[shop]\nhost=localhost\nport=~a\nuser=tester\ndbname=postgres\n" port))])
    (with-variables (list (cons "PGPASSFILE" passwords))
      (lambda ()
        (check-equal? "tester@postgres 127.0.0.1" (with-connection-to url (lambda (c) (pg-value c whoami))))
        (with-variables (list (cons "PGSERVICEFILE" services))
          (lambda ()
            (check-equal? "tester@postgres 127.0.0.1"
              (with-connection-to "service=shop" (lambda (c) (pg-value c whoami))))))
        (with-variables (list '("PGHOST" . "localhost") (cons "PGPORT" (number->string port))
                              '("PGUSER" . "tester") '("PGDATABASE" . "bytes"))
          (lambda ()
            (check-equal? "tester@bytes 127.0.0.1"
              (with-connection-to '() (lambda (c) (pg-value c whoami))))
            (check-equal? "tester@bytes 127.0.0.1"
              (with-connection-to "" (lambda (c) (pg-value c whoami))))))))))

(test "tells the settings in effect, and never a password"
  (let ([c (pg-open tcp-settings)])
    (check-equal? "localhost" (setting c "host"))
    (check-equal? (number->string port) (setting c "port"))
    (check-equal? "tester" (setting c "user"))
    (check-equal? "prefer" (setting c "sslmode"))
    (check (not (assoc "password" (pg-connection-settings c))))
    (pg-close c)
    (check-equal? "tester" (setting c "user"))
    (check-equal? "#<pg-connection closed>" (format "~s" c)))
  (let ([secrets (list (cons "scram_client_key" (string-append (make-string 43 #\A) "="))
                       (cons "scram_server_key" (string-append (make-string 43 #\B) "=")))])
    (with-connection-to (append (tcp-with '("user" . "unencrypted") '("sslmode" . "disable")) secrets)
      (lambda (c)
        (check (pair? (pg-connection-settings c)))
        (for-each
          (lambda (s) (check (not (assoc (car s) (pg-connection-settings c)))))
          secrets))))
  (check-equal? "#<pg-connection new>" (format "~s" (make-pg-connection tcp-settings))))

(test "text is UTF-8 whatever the settings ask"
  (with-connection-to (append local-settings '(("client_encoding" . "LATIN1")))
    (lambda (c)
      (check-equal? "UTF8" (pg-server-setting c "client_encoding"))
      (check-equal? "東" (pg-value c "select '東'")))))

(test "a server's reported settings"
  (with-connection-to local-settings
    (lambda (c)
      (check-equal? "UTC" (pg-server-setting c "TimeZone"))
      (pg-execute c "set timezone = 'Asia/Tokyo'")
      (check-equal? "Asia/Tokyo" (pg-server-setting c "TimeZone"))
      (check-equal? #f (pg-server-setting c "no such setting")))))

(test "a missing or wrong password is told from other failures"
  (let ([no-password (remp (lambda (s) (string=? (car s) "password")) tcp-settings)])
    (with-variables '(("PGPASSFILE" . "/nonexistent"))
      (lambda ()
        (check-raises pg-password-error? (pg-open no-password))))
    (check-raises
      (lambda (x) (and (pg-password-error? x) (pg-connection-error? x) (equal? (pg-error-sqlstate x) "28P01")))
      (pg-open (append no-password '(("password" . "wrong"))))))
  (check-raises
    (lambda (x)
      (and (pg-connection-error? x) (not (pg-password-error? x)) (equal? (pg-error-sqlstate x) "3D000")))
    (pg-open (tcp-with '("dbname" . "no such database")))))

(test "a server that cannot be reached, or settings that make no sense, raise"
  (check-raises
    (lambda (x) (and (pg-connection-error? x) (not (pg-error-sqlstate x))))
    (pg-open (tcp-with (cons "port" 1))))
  (for-each
    (lambda (settings) (check-raises pg-connection-error? (pg-open settings)))
    (list
      '(("host" . "/nonexistent"))
      '(("no such option" . "1"))
      "postgresql://a%zz@localhost/"
      (tcp-with '("sslmode" . "sometimes"))
      (tcp-with '("connect_timeout" . "soon")))))

(test "settings of the wrong shape are refused before anything is tried"
  (for-each
    (lambda (settings) (check-raises assertion-violation? (pg-open settings)))
    (list 5 '("host" . "x") '((host . "x")) '(("host" . x)) '(("port" . -1)) "host=a\x0;b" '(("host" . "a\x0;")))))

(test "the first of several hosts that answers is used, and named"
  (with-connection-to
    (tcp-with '("host" . "localhost,localhost") '("hostaddr" . "127.0.0.1,127.0.0.1")
      (cons "port" (format "1,~a" port)))
    (lambda (c) (check-equal? (number->string port) (setting c "port")))))

(test "a connection is made once, and closed any number of times"
  (let ([c (make-pg-connection local-settings)])
    (check-raises assertion-violation? (pg-value c "select 1"))
    (check-raises assertion-violation? (pg-connection-settings c))
    (check-raises assertion-violation? (pg-transaction-status c))
    (pg-connect! c)
    (check-raises assertion-violation? (pg-connect! c))
    (check-equal? "1" (pg-value c "select 1"))
    (pg-close c)
    (pg-close c)
    (pg-abandon! c)
    (check-equal? #f (pg-interrupt c))
    (check-raises assertion-violation? (pg-value c "select 1"))
    (check-raises assertion-violation? (pg-transaction-status c))
    (check-raises assertion-violation? (pg-connect! c)))
  (let ([c (make-pg-connection local-settings)])
    (pg-close c)
    (check-raises assertion-violation? (pg-connect! c))))

(define relay-port (port-after 1))
(define relay (start-relay relay-port port))
(relay "silent")

(define (seconds-to-fail settings)
  (let ([start (now)])
    (check-raises pg-connection-error? (pg-open settings))
    (/ (milliseconds-since start) 1000)))

(test "connect_timeout ends a connection to a server that never answers"
  (check (< 0.9 (seconds-to-fail (tcp-with (cons "port" relay-port) '("connect_timeout" . 1))) 2))
  (with-variables '(("PGCONNECT_TIMEOUT" . "1"))
    (lambda ()
      (check (< 0.9 (seconds-to-fail (tcp-with (cons "port" relay-port))) 2)))))

(test "connect_timeout is for each address, and goes on to the next"
  (with-connection-to
    (tcp-with '("host" . "localhost,localhost") '("hostaddr" . "127.0.0.1,127.0.0.1")
      (cons "port" (format "~a,~a" relay-port port)) '("connect_timeout" . 1))
    (lambda (c)
      (check-equal? (number->string port) (setting c "port"))
      (check-equal? "1" (pg-value c "select 1")))))

(define down-port (port-after 4))
(define down (start-relay down-port "down"))

(test "connect_timeout goes on from an address that does not even take a connection"
  (let ([start (now)])
    (with-connection-to
      (tcp-with '("host" . "localhost,localhost") '("hostaddr" . "127.0.0.1,127.0.0.1")
        (cons "port" (format "~a,~a" down-port port)) '("connect_timeout" . 1))
      (lambda (c) (check-equal? (number->string port) (setting c "port"))))
    (check (< 900 (milliseconds-since start) 2000))))

(test "an address that took too long says so"
  (define (message settings)
    (guard (x [(pg-connection-error? x) (condition-message x)]) (pg-open settings) #f))
  (for-each
    (lambda (port)
      (check-equal?
        (format "connection to server at \"127.0.0.1\", port ~a failed: timeout expired" port)
        (message (tcp-with (cons "port" port) '("connect_timeout" . 1)))))
    (list down-port relay-port)))

(down #f)

(test "connect_timeout is read as libpq reads it"
  (for-each
    (lambda (text)
      (with-connection-to (append local-settings (list (cons "connect_timeout" text)))
        (lambda (c) (check-equal? "1" (pg-value c "select 1")))))
    '(" 5 " "+5" "" "0" "-1" "2147483647"))
  (for-each
    (lambda (text)
      (check-raises pg-connection-error?
        (pg-open (append local-settings (list (cons "connect_timeout" text))))))
    '("#x10" "10/2" "5.0" "5 s" "99999999999" "-" "1e1")))

(test "giving a connection up ends its connecting at once"
  (let* ([c (make-pg-connection (tcp-with (cons "port" relay-port)))]
         [wait (spawn (lambda () (guard (x [(pg-abandoned-error? x) x]) (pg-connect! c))))])
    (sleep-milliseconds 100)
    (check-raises assertion-violation? (pg-close c))
    (let ([start (now)])
      (pg-abandon! c)
      (check (pg-abandoned-error? (wait)))
      (check (< (milliseconds-since start) 100)))))

(relay #f)

;; The library's own sockets are found among the process's descriptors.
(when (file-directory? "/proc/self/fd")
  (let ()
    (define getsockopt (foreign-procedure "getsockopt" (int int int u8* u8*) int))
    (define (option fd level name)
      (let ([value (make-bytevector 4 0)] [size (make-bytevector 4 0)])
        (bytevector-s32-native-set! size 0 4)
        (and (= 0 (getsockopt fd level name value size)) (bytevector-s32-native-ref value 0))))
    (define (keepalive-idles)
      (remq #f
        (map (lambda (name)
               (let ([fd (string->number name)])
                 (and fd (eqv? 1 (option fd 1 9)) (option fd 6 4))))
             (directory-list "/proc/self/fd"))))
    (test "keepalive settings reach the socket"
      (with-connection-to (tcp-with '("keepalives_idle" . 17) '("keepalives_interval" . 5))
        (lambda (c) (check (memv 17 (keepalive-idles))))))))

(define c-dup (foreign-procedure "dup" (int) int))
(define c-close (foreign-procedure "close" (int) int))

(test "a connection is not made when no descriptor is left for giving it up"
  ;; Connections that earlier tests lost would give descriptors back.
  (full-collect)
  (pg-close (make-pg-connection local-settings))
  (let* ([taken (let loop ([taken '()])
                  (let ([fd (c-dup 0)]) (if (< fd 0) taken (loop (cons fd taken)))))]
         ;; Two for the pipe and one for the socket.
         [spare (list (car taken) (cadr taken) (caddr taken))])
    (for-each c-close spare)
    (let ([raised (guard (x [#t x]) (pg-open local-settings) #f)])
      (for-each c-close (cdddr taken))
      (check (pg-connection-error? raised))
      (check-equal? "cannot duplicate the socket's descriptor" (condition-message raised))))
  (with-connection-to local-settings (lambda (c) (check-equal? "1" (pg-value c "select 1")))))
