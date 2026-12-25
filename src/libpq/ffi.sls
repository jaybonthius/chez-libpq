(library (libpq ffi)
  (export
    PQlibVersion appendPQExpBufferStr PQconnectStartParams PQconnectPoll PQstatus PQerrorMessage PQsocket PQfinish
    PQsetnonblocking PQsetNoticeReceiver PQconnectionNeedsPassword
    PQconninfo PQconninfoParse PQconndefaults PQconninfoFree
    PQhost PQport PQsslInUse PQsslStruct SSL_get_verify_result
    PQtransactionStatus PQparameterStatus PQclientEncoding

    PQcancelCreate PQcancelStart PQcancelPoll PQcancelReset PQcancelFinish

    PQsendQuery PQsendQueryParams PQsetChunkedRowsMode PQflush PQconsumeInput PQisBusy PQgetResult
    PQclear PQresultStatus PQresultErrorField PQresultErrorMessage PQcmdStatus
    PQntuples PQnfields PQfname PQftable PQftablecol PQftype PQfmod
    PQgetlength PQgetisnull PQgetvalue

    PQputCopyData PQputCopyEnd PQgetCopyData PQfreemem PQnotifies

    c-poll c-pipe c-read c-write c-close c-set-close-on-exec c-duplicate c-shutdown
    memcpy-from-c memcpy-to-address)
  (import (chezscheme) (libpq layout))

  (define c-dlopen
    (begin
      (load-shared-object #f)
      (foreign-procedure "dlopen" (string int) uptr)))
  (define c-dlsym (foreign-procedure "dlsym" (uptr string) uptr))
  (define c-dlerror (foreign-procedure "dlerror" () string))

  (define c-poll (foreign-procedure __collect_safe __errno "poll" (uptr unsigned-long int) int))
  (define c-pipe (foreign-procedure "pipe" (u8*) int))
  (define c-read (foreign-procedure "read" (int u8* size_t) ssize_t))
  (define c-write (foreign-procedure "write" (int u8* size_t) ssize_t))
  (define c-close (foreign-procedure "close" (int) int))
  (define c-fcntl (foreign-procedure (__varargs_after 2) "fcntl" (int int int) int))
  (define (c-set-close-on-exec fd) (c-fcntl fd f-setfd fd-cloexec))
  (define (c-duplicate fd) (c-fcntl fd f-dupfd-cloexec 0))
  (define (c-shutdown fd) (c-shutdown* fd shut-rdwr))
  (define c-shutdown* (foreign-procedure "shutdown" (int int) int))
  (define memcpy-from-c (foreign-procedure __atomic "memcpy" (u8* uptr size_t) uptr))
  (define memcpy-to-address (foreign-procedure __atomic "memcpy" (uptr uptr size_t) uptr))

  ;; Chez looks a name given to foreign-procedure up in every object loaded,
  ;; where another libpq, such as the system's, may answer first; libpq's
  ;; functions are found in this build's own handle instead.
  (define libpq-library
    (let ([handle (c-dlopen libpq-shared-object (fxior rtld-now rtld-local))])
      (when (= handle 0) (errorf 'libpq "~a" (c-dlerror)))
      handle))

  (define (libpq name)
    (let ([address (c-dlsym libpq-library name)])
      (when (= address 0) (errorf 'libpq "~a" (c-dlerror)))
      address))

  ;; Connecting looks up names and sets TLS up, which can take long, so other
  ;; threads may collect meanwhile. Once connected, libpq's socket never
  ;; blocks, and PQgetResult is called only when PQisBusy says that it will
  ;; not wait.
  (define PQconnectStartParams
    (foreign-procedure __collect_safe (libpq "PQconnectStartParams") (uptr uptr int) uptr))
  (define PQconnectPoll (foreign-procedure __collect_safe (libpq "PQconnectPoll") (uptr) int))
  (define PQfinish (foreign-procedure __collect_safe (libpq "PQfinish") (uptr) void))
  (define PQcancelCreate (foreign-procedure (libpq "PQcancelCreate") (uptr) uptr))
  (define PQcancelStart (foreign-procedure __collect_safe (libpq "PQcancelStart") (uptr) int))
  (define PQcancelPoll (foreign-procedure __collect_safe (libpq "PQcancelPoll") (uptr) int))
  (define PQcancelReset (foreign-procedure __collect_safe (libpq "PQcancelReset") (uptr) void))
  (define PQcancelFinish (foreign-procedure __collect_safe (libpq "PQcancelFinish") (uptr) void))

  (define PQlibVersion (foreign-procedure (libpq "PQlibVersion") () int))
  (define appendPQExpBufferStr
    (foreign-procedure (libpq "appendPQExpBufferStr") (uptr utf-8) void))
  (define PQstatus (foreign-procedure (libpq "PQstatus") (uptr) int))
  (define PQerrorMessage (foreign-procedure (libpq "PQerrorMessage") (uptr) utf-8))
  (define PQsocket (foreign-procedure (libpq "PQsocket") (uptr) int))
  (define PQsetnonblocking (foreign-procedure (libpq "PQsetnonblocking") (uptr int) int))
  (define PQsetNoticeReceiver
    (foreign-procedure (libpq "PQsetNoticeReceiver") (uptr uptr uptr) uptr))
  (define PQconnectionNeedsPassword
    (foreign-procedure (libpq "PQconnectionNeedsPassword") (uptr) boolean))
  (define PQconninfo (foreign-procedure (libpq "PQconninfo") (uptr) uptr))
  (define PQconninfoParse (foreign-procedure (libpq "PQconninfoParse") (u8* u8*) uptr))
  (define PQconndefaults (foreign-procedure (libpq "PQconndefaults") () uptr))
  (define PQconninfoFree (foreign-procedure (libpq "PQconninfoFree") (uptr) void))
  (define PQhost (foreign-procedure (libpq "PQhost") (uptr) utf-8))
  (define PQport (foreign-procedure (libpq "PQport") (uptr) utf-8))
  (define PQsslInUse (foreign-procedure (libpq "PQsslInUse") (uptr) boolean))
  (define PQsslStruct (foreign-procedure (libpq "PQsslStruct") (uptr string) uptr))
  ;; Not one of libpq's functions: dlsym also searches what the library is
  ;; linked with, and so finds the OpenSSL that libpq uses.
  (define SSL_get_verify_result
    (foreign-procedure (libpq "SSL_get_verify_result") (uptr) long))
  (define PQtransactionStatus (foreign-procedure (libpq "PQtransactionStatus") (uptr) int))
  (define PQparameterStatus (foreign-procedure (libpq "PQparameterStatus") (uptr utf-8) utf-8))
  (define PQclientEncoding (foreign-procedure (libpq "PQclientEncoding") (uptr) int))

  (define PQsendQuery (foreign-procedure (libpq "PQsendQuery") (uptr u8*) int))
  (define PQsendQueryParams
    (foreign-procedure (libpq "PQsendQueryParams") (uptr u8* int u8* u8* u8* u8* int) int))
  (define PQsetChunkedRowsMode (foreign-procedure (libpq "PQsetChunkedRowsMode") (uptr int) int))
  (define PQflush (foreign-procedure (libpq "PQflush") (uptr) int))
  (define PQconsumeInput (foreign-procedure (libpq "PQconsumeInput") (uptr) int))
  (define PQisBusy (foreign-procedure (libpq "PQisBusy") (uptr) boolean))
  (define PQgetResult (foreign-procedure (libpq "PQgetResult") (uptr) uptr))
  (define PQclear (foreign-procedure (libpq "PQclear") (uptr) void))
  (define PQresultStatus (foreign-procedure (libpq "PQresultStatus") (uptr) int))
  (define PQresultErrorField (foreign-procedure (libpq "PQresultErrorField") (uptr int) utf-8))
  (define PQresultErrorMessage (foreign-procedure (libpq "PQresultErrorMessage") (uptr) utf-8))
  (define PQcmdStatus (foreign-procedure (libpq "PQcmdStatus") (uptr) utf-8))
  (define PQntuples (foreign-procedure (libpq "PQntuples") (uptr) int))
  (define PQnfields (foreign-procedure (libpq "PQnfields") (uptr) int))
  (define PQfname (foreign-procedure (libpq "PQfname") (uptr int) utf-8))
  (define PQftable (foreign-procedure (libpq "PQftable") (uptr int) unsigned-32))
  (define PQftablecol (foreign-procedure (libpq "PQftablecol") (uptr int) int))
  (define PQftype (foreign-procedure (libpq "PQftype") (uptr int) unsigned-32))
  (define PQfmod (foreign-procedure (libpq "PQfmod") (uptr int) int))
  (define PQgetlength (foreign-procedure __atomic (libpq "PQgetlength") (uptr int int) int))
  (define PQgetisnull (foreign-procedure __atomic (libpq "PQgetisnull") (uptr int int) boolean))
  (define PQgetvalue (foreign-procedure __atomic (libpq "PQgetvalue") (uptr int int) uptr))

  (define PQputCopyData (foreign-procedure (libpq "PQputCopyData") (uptr u8* int) int))
  (define PQputCopyEnd (foreign-procedure (libpq "PQputCopyEnd") (uptr u8*) int))
  (define PQgetCopyData (foreign-procedure (libpq "PQgetCopyData") (uptr u8* int) int))
  (define PQfreemem (foreign-procedure (libpq "PQfreemem") (uptr) void))
  (define PQnotifies (foreign-procedure (libpq "PQnotifies") (uptr) uptr)))
