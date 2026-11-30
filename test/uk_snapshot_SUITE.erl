-module(uk_snapshot_SUITE).
-moduledoc """
The snapshot file, no kernel needed: what `uk_snapshot` writes it reads
back, and it refuses a file of any other shape. Taking and restoring a
snapshot of a running machine is in `uk_restore_SUITE`.
""".

-include_lib("common_test/include/ct.hrl").

-export([all/0]).
-export([round_trip/1, refuses_another_file/1, refuses_another_version/1,
         refuses_pages_outside_memory/1, refuses_misaligned_pages/1,
         refuses_overlapping_pages/1, refuses_a_truncated_file/1,
         refuses_a_bad_machine/1, refuses_a_bad_disk/1]).

all() ->
    [round_trip, refuses_another_file, refuses_another_version,
     refuses_pages_outside_memory, refuses_misaligned_pages, refuses_overlapping_pages,
     refuses_a_truncated_file, refuses_a_bad_machine, refuses_a_bad_disk].

%%% --------------------------------------------------------------- cases ---

round_trip(Config) ->
    File = filename:join(?config(priv_dir, Config), "round.snap"),
    ok = uk_snapshot:save(snap(), File),
    {ok, Snap} = uk_snapshot:load(File),
    Snap = snap(),
    [] = filelib:wildcard(File ++ ".tmp-*").

refuses_another_file(_Config) ->
    {error, not_a_snapshot} = uk_snapshot:decode(<<"#!/bin/sh\n">>),
    {error, corrupt} = uk_snapshot:decode(<<"UKSNAP1\n", "not a term">>),
    {error, corrupt} = uk_snapshot:decode(iolist_to_binary(["UKSNAP1\n", term_to_binary(ok)])).

refuses_another_version(_Config) ->
    {error, {version, 2}} = decode(snap(#{version => 2})).

refuses_pages_outside_memory(_Config) ->
    corrupt(#{pages => [{1 bsl 20, page(1)}]}),
    corrupt(#{pages => [{(1 bsl 20) - 4096, <<(page(1))/binary, (page(1))/binary>>}]}).

refuses_misaligned_pages(_Config) ->
    corrupt(#{pages => [{100, page(1)}]}),
    corrupt(#{pages => [{0, <<1:800>>}]}),
    corrupt(#{pages => [{0, <<>>}]}).

refuses_overlapping_pages(_Config) ->
    corrupt(#{pages => [{4096, <<(page(1))/binary, (page(2))/binary>>}, {8192, page(3)}]}),
    corrupt(#{pages => [{8192, page(1)}, {0, page(2)}]}).

refuses_a_truncated_file(_Config) ->
    Bin = iolist_to_binary(uk_snapshot:encode(snap())),
    {error, corrupt} = uk_snapshot:decode(binary:part(Bin, 0, byte_size(Bin) - 16)).

refuses_a_bad_machine(_Config) ->
    #{machine := M} = snap(),
    corrupt(#{machine => maps:remove(data, M)}),
    corrupt(#{machine => M#{net => sometimes}}),
    corrupt(#{machine => M#{distro => alpine}}),
    corrupt(#{machine => M#{disks => ["/tmp/x.img"]}}).

refuses_a_bad_disk(_Config) ->
    corrupt(#{disks => [#{path => <<"/tmp/x.img">>, read_only => false, size => 1,
                          mtime => 1, generation => {uid, 1}}]}),
    corrupt(#{disks => [#{distro => true, size => 1}]}).

%%% ------------------------------------------------------------- helpers ---

snap() ->
    #{version => 1,
      kernel => crypto:hash(sha256, <<"kernel">>),
      memory_bytes => 1 bsl 20,
      monotonic_ns => 42,
      console => {80, 24},
      input => <<"ls\n">>,
      vsock => {3, 65536},
      machine => #{memory_mib => 1, vsock => true, net => #{host_loopback => true},
                   cmdline => <<>>, distro => {name, <<"alpine">>},
                   disks => [#{path => <<"/tmp/more.img">>, read_only => true}],
                   data => <<"/tmp/data.img">>},
      disks => [#{distro => true, size => 4096, sha256 => crypto:hash(sha256, <<"d">>)},
                #{path => <<"/tmp/more.img">>, read_only => true, size => 4096, mtime => 1},
                #{path => <<"/tmp/data.img">>, read_only => false, size => 8192, mtime => 2,
                  generation => {<<"0f">>, 3}}],
      pages => [{0, page(1)}, {8192, <<(page(2))/binary, (page(3))/binary>>}]}.

snap(Change) -> maps:merge(snap(), Change).

page(Byte) -> binary:copy(<<Byte>>, 4096).

decode(Snap) -> uk_snapshot:decode(iolist_to_binary(uk_snapshot:encode(Snap))).

corrupt(Change) ->
    {error, corrupt} = decode(snap(Change)).
