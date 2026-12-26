# Tests

Run the tests from the project's root folder like eg.:

```shell
perl -I$PWD/CPAN/arch/5.34/ -I$PWD/CPAN/arch/5.34/darwin-thread-multi-2level/auto t/gdresizer_explicit_format.t
```

Adjust the `-I` path to your platform to allow the tests to pick up the correct binaries if needed.

`path_traversal.t` checks preference namespace validation and DnDPlay upload path
containment, reserved multipart fields, write failures and CSRF policy without a running server.

`cue_invalid_offsets.t` checks the position and size of cue sheet tracks, and seeking in them, if
the audio format class can't find the requested position.
