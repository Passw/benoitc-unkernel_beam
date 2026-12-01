# Features to come

This page lists work that is known and not done yet, and where each piece
would start. Read it before you pick one up, and remove an entry once its
work is merged.

## A faster snapshot writer

`uk_snapshot` compresses the file. Written uncompressed
(`erlang:term_to_iovec/1`), a save takes 2 to 3 ms instead of 61 to 87 ms
and a `stop => true` snapshot returns in about half the time, for a file
5.6 to 5.9 times larger (19 MB instead of 3.4 MB for the base system);
restores do not change. Measured on macOS, where the sync does not reach
the disk: measure on Linux, where it does, before offering it as an
option of `snapshot/3`, compressed staying the default.

## Restores that take one time or another

A restore takes about 1.3 s or about 1.8 s, whatever the file, in runs a
fresh VM each (base system, M5 Pro, idle). Reading the file and writing
its pages take under 50 ms together, so the difference is elsewhere in
`start/1` of `uk_vm`: time the compile, the unit preload and the
instantiation to find it.
