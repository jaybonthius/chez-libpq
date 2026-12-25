(import (chezscheme) (test) (libpq) (support))

(define authority (string-append folder "/authority.crt"))
(define other-authority (string-append folder "/other-authority.crt"))

(define (security . settings)
  (with-connection-to (apply tcp-with settings)
    (lambda (c) (list (pg-encrypted? c) (pg-server-verification c)))))

(define (root file) (cons "sslrootcert" file))
(define no-root (root "/nonexistent"))
(define (mode name) (cons "sslmode" name))

(test "a connection says whether it is encrypted and what was checked of the server"
  (check-equal? '(#f none) (security no-root (mode "disable")))
  (check-equal? '(#t none) (security no-root))
  (check-equal? '(#t none) (security no-root (mode "require")))
  (check-equal? '(#t authority) (security (root authority) (mode "verify-ca")))
  (check-equal? '(#t authority-and-host) (security (root authority) (mode "verify-full"))))

(test "libpq checks the authority whenever it has a root certificate, whatever sslmode says"
  (check-equal? '(#t authority) (security (root authority) (mode "require")))
  (check-equal? '(#t authority) (security (root authority))))

(test "sslmode prefer falls back to plain text, and says so"
  (check-equal? '(#f none) (security (root other-authority)))
  (check-equal? '(#f none) (security (root authority) '("user" . "unencrypted") (mode "allow"))))

(test "a server that does not pass the check is refused"
  (define (refused . settings) (check-raises pg-connection-error? (apply security settings)))
  (refused (root other-authority) (mode "require"))
  (refused (root other-authority) (mode "verify-ca"))
  (refused (root other-authority) (mode "verify-full"))
  (refused no-root (mode "verify-ca"))
  (refused (root authority) (mode "verify-full") '("host" . "elsewhere.example"))
  (refused (root authority) (mode "verify-full") '("host" . "127.0.0.1"))
  (refused (root "system") (mode "verify-full"))
  (check-equal? '(#t authority)
    (security (root authority) (mode "verify-ca") '("host" . "elsewhere.example"))))

;; The server's processes take a new certificate up at their own pace.
(define (serve-certificate! name)
  (with-connection-to local-settings
    (lambda (c)
      (pg-execute c (format "alter system set ssl_cert_file = '~a.crt'" name))
      (pg-execute c (format "alter system set ssl_key_file = '~a.key'" name))
      (pg-execute c "select pg_reload_conf()")
      (let loop ()
        (unless (equal? (string-append name ".crt") (pg-value c "select current_setting('ssl_cert_file')"))
          (sleep-milliseconds 10)
          (loop))))))

(test "a certificate may name an address"
  (serve-certificate! "address")
  (check-equal? '(#t authority-and-host)
    (security (root authority) (mode "verify-full") '("host" . "127.0.0.1")))
  (check-raises pg-connection-error? (security (root authority) (mode "verify-full")))
  (serve-certificate! "server"))

(test "a Unix socket is never encrypted"
  (with-connection-to (append local-settings (list (root authority) (mode "prefer")))
    (lambda (c)
      (check-equal? #f (pg-encrypted? c))
      (check-equal? 'none (pg-server-verification c)))))

(test "channel binding, a client certificate and TLS from the first byte"
  (check-equal? '(#t none) (security no-root (mode "require") '("channel_binding" . "require")))
  (check-equal? '(#t authority)
    (security (root authority) (mode "verify-ca") '("user" . "certified")
      (cons "sslcert" (string-append folder "/client.crt"))
      (cons "sslkey" (string-append folder "/client.key"))))
  (check-raises pg-connection-error?
    (security (root authority) (mode "verify-ca") '("user" . "certified")))
  (when (>= server-major 17)
    (check-equal? '(#t none) (security no-root (mode "require") '("sslnegotiation" . "direct")))))

(test "queries work over TLS as they do without"
  (with-connection-to (tcp-with (mode "require") no-root)
    (lambda (c)
      (check-equal? 5000050000
        (pg-fold (lambda (sum i) (+ sum (string->number i))) 0 c "select generate_series(1, 100000)"))
      (check-equal? 20000000 (string-length (pg-value c "select repeat('x', 20000000)")))
      (check-equal? "3000000" (pg-value c "select length($1)" (make-string 3000000 #\y))))))
