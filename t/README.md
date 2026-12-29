# Tests

Run the tests from the project's root folder like eg.:

```shell
perl -I$PWD/CPAN/arch/5.34/ -I$PWD/CPAN/arch/5.34/darwin-thread-multi-2level/auto t/gdresizer_explicit_format.t
```

Adjust the `-I` path to your platform to allow the tests to pick up the correct binaries if needed.

`path_traversal.t` checks preference namespace validation and DnDPlay upload path
containment, reserved multipart fields, write failures and CSRF policy without a running server.

`perl t/windows_service.t` checks Windows service initialization ordering, failure
reporting and control transitions using a mock dispatcher. Its late-exit
subprocess uses real Log4perl, the STDERR trapper and the server's END block to
check that cleanup runs before logging teardown. Actual SCM validation
is also required: use a separate test service and writable directories, delay
initialization beyond 30 seconds, and verify start-pending followed by HTTP/CLI
readiness, failure cleanup, pause/continue and clean restarts. Startup accepts no
controls until initialization completes; stop requests are rejected by SCM while
start-pending. The service-specific startup wait hint is three minutes because
the bundled `Win32::Daemon` API does not expose checkpoints. This does not change
the machine-wide service connection timeout or cover slow Perl/module bootstrap
before `main()`.