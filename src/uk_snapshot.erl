-module(uk_snapshot).
-moduledoc """
A saved machine as a file: the guest's memory, and the few values the host
held for it that a restore needs to take it up where it stopped.

The kernel parks every task at a point where all of its state is in guest
memory, then calls the host (`wasm_snapshot_point`), which copies that
memory, leaving out the pages the kernel reports free. A restore writes it
into a fresh instance of the same kernel build and enters the kernel at
`kw_resume` instead of `_start` (`uk_vm`). Disks are not in the file: it
records what each one was (`uk_block:identity/1`), and a restore refuses a
disk that changed since. Nor are the shared directories: it records each
share and its 9p session (`uk_9p:snapshot/1`), which a restore serves again
from the same host directory.

The file is `UKSNAP1` and a newline, then the snapshot as an Erlang term,
compressed. A snapshot is guest state laid into a live kernel, so whoever
can write the file decides what the restored machine believes, and which
host directories it shares again: keep it where you keep the kernel. Every field is checked on the way in, and every
page must lie inside the memory, but that is containment, not
authentication.
""".

-export([save/2, load/1, encode/1, decode/1]).
-export_type([snapshot/0]).

-define(MAGIC, "UKSNAP1\n").
-define(VERSION, 1).
-define(PAGE, 4096).
-define(WASM_PAGE, 65536).

-type snapshot() ::
        #{version := 1,
          %% The SHA-256 of the kernel's bytes: a restore needs the same build.
          kernel := binary(),
          memory_bytes := pos_integer(),
          %% The guest's monotonic clock at the snapshot.
          monotonic_ns := non_neg_integer(),
          console := {pos_integer(), pos_integer()},
          %% Console input the guest had not read yet.
          input := binary(),
          %% What the guest's vsock driver told the host at its start.
          vsock := undefined | {non_neg_integer(), non_neg_integer()},
          %% The options the machine was booted with (`uk_vm').
          machine := map(),
          disks := [map()],
          %% The memory, but for the free pages: runs of whole 4 KiB pages.
          pages := [{non_neg_integer(), binary()}],
          %% The shares and their 9p sessions, when there is a 9p server;
          %% absent from files written before shares were kept.
          ninep => none | map()}.

-doc "Write `Snap` to `Path`, through a temporary name, so no reader sees half of it.".
-spec save(snapshot(), file:filename_all()) -> ok | {error, term()}.
save(Snap, Path) ->
    Tmp = unicode:characters_to_list([Path, ".tmp-", os:getpid()]),
    case file:open(Tmp, [write, raw, binary]) of
        {ok, Fd} ->
            R = try
                    case file:write(Fd, encode(Snap)) of
                        ok -> file:datasync(Fd);
                        {error, _} = E -> E
                    end
                after
                    file:close(Fd)
                end,
            case R of
                ok -> file:rename(Tmp, Path);
                {error, _} -> _ = file:delete(Tmp), R
            end;
        {error, _} = E ->
            E
    end.

-doc "Read and check the snapshot in `Path`.".
-spec load(file:filename_all()) -> {ok, snapshot()} | {error, term()}.
load(Path) ->
    case file:read_file(Path) of
        {ok, Bin} -> decode(Bin);
        {error, _} = E -> E
    end.

-spec encode(snapshot()) -> iodata().
encode(Snap) ->
    [?MAGIC, term_to_binary(Snap, [{compressed, 1}])].

-doc """
The snapshot in `Bin`, once every field has the shape a restore relies on:
`{error, not_a_snapshot}` without the magic, `{error, {version, V}}` for
another version, `{error, corrupt}` for anything else wrong.
""".
-spec decode(binary()) -> {ok, snapshot()} | {error, term()}.
decode(<<?MAGIC, Body/binary>>) ->
    try binary_to_term(Body, [safe]) of
        Term -> check(Term)
    catch
        error:badarg -> {error, corrupt}
    end;
decode(_) ->
    {error, not_a_snapshot}.

%%% ------------------------------------------------------------- checks ---

check(#{version := ?VERSION, kernel := K, memory_bytes := M, monotonic_ns := Mono,
        console := {C, R}, input := I, vsock := V, machine := Mach, disks := Ds,
        pages := Ps} = S)
  when is_binary(K), byte_size(K) =:= 32, is_integer(M), M > 0, M rem ?WASM_PAGE =:= 0,
       is_integer(Mono), Mono >= 0, is_integer(C), C > 0, is_integer(R), R > 0,
       is_binary(I), is_list(Ds), is_list(Ps),
       map_size(S) =:= 10 orelse (map_size(S) =:= 11 andalso is_map_key(ninep, S)) ->
    case vsock_ok(V) andalso machine_ok(Mach) andalso lists:all(fun disk_ok/1, Ds)
        andalso pages_ok(Ps, 0, M) andalso ninep_ok(maps:get(ninep, S, none)) of
        true -> {ok, S};
        false -> {error, corrupt}
    end;
check(#{version := V}) when V =/= ?VERSION ->
    {error, {version, V}};
check(_) ->
    {error, corrupt}.

vsock_ok(undefined) -> true;
vsock_ok({Cid, RxMax}) -> is_integer(Cid) andalso Cid >= 0 andalso is_integer(RxMax) andalso RxMax >= 0;
vsock_ok(_) -> false.

machine_ok(#{memory_mib := MiB, vsock := V, net := Net, cmdline := Cmd, distro := D,
             disks := Ds, data := Data} = M)
  when map_size(M) =:= 7, is_integer(MiB), MiB > 0, is_boolean(V), is_binary(Cmd),
       is_list(Ds) ->
    net_ok(Net) andalso distro_ok(D) andalso lists:all(fun disk_spec_ok/1, Ds)
        andalso (Data =:= none orelse is_binary(Data));
machine_ok(_) ->
    false.

net_ok(Net) when is_boolean(Net) -> true;
net_ok(#{host_loopback := L} = Net) -> map_size(Net) =:= 1 andalso is_boolean(L);
net_ok(Net) -> Net =:= #{}.

distro_ok(none) -> true;
distro_ok({name, N}) -> is_binary(N);
distro_ok({path, P}) -> is_binary(P);
distro_ok(_) -> false.

disk_spec_ok(#{path := P, read_only := RO} = D) ->
    map_size(D) =:= 2 andalso is_binary(P) andalso is_boolean(RO);
disk_spec_ok(_) ->
    false.

%% The three identities `uk_block:identity/1' gives.
disk_ok(#{distro := true, size := S, sha256 := H} = D) ->
    map_size(D) =:= 3 andalso is_integer(S) andalso is_binary(H);
disk_ok(#{path := P, read_only := true, size := S, mtime := T} = D) ->
    map_size(D) =:= 4 andalso is_binary(P) andalso is_integer(S) andalso is_integer(T);
disk_ok(#{path := P, read_only := false, size := S, mtime := T, generation := G} = D) ->
    map_size(D) =:= 5 andalso is_binary(P) andalso is_integer(S) andalso is_integer(T)
        andalso generation_ok(G);
disk_ok(_) ->
    false.

generation_ok(none) -> true;
generation_ok({Uid, N}) -> is_binary(Uid) andalso is_integer(N) andalso N >= 0;
generation_ok(_) -> false.

ninep_ok(none) ->
    true;
ninep_ok(#{next := N, exports := Xs, sessions := Ss} = M)
  when map_size(M) =:= 3, is_integer(N), N > 0, is_list(Xs), is_list(Ss) ->
    lists:all(fun export_ok/1, Xs) andalso lists:all(fun session_ok/1, Ss);
ninep_ok(_) ->
    false.

export_ok(#{name := Nm, root := R, read_only := RO, path := P} = E) ->
    map_size(E) =:= 4 andalso is_binary(Nm) andalso is_binary(R) andalso is_boolean(RO)
        andalso is_binary(P);
export_ok(_) ->
    false.

session_ok(#{name := Nm, msize := M, conn := C, fids := Fs} = S) ->
    map_size(S) =:= 4 andalso is_binary(Nm) andalso is_integer(M) andalso M > 0
        andalso conn_ok(C) andalso is_list(Fs) andalso lists:all(fun fid_ok/1, Fs);
session_ok(_) ->
    false.

conn_ok(#{local_port := _, peer_port := _, rx_cnt := _, fwd_cnt := _, sent_fwd := _,
          peer_buf := _, peer_fwd := _, tx_cnt := _} = C) ->
    map_size(C) =:= 8 andalso
        lists:all(fun(V) -> is_integer(V) andalso V >= 0 andalso V =< 16#FFFFFFFF end,
                  maps:values(C));
conn_ok(_) ->
    false.

%% A fid's path is names under the share, one at a time, as a walk takes
%% them: none of them may lead out of it.
fid_ok({N, Path, Type, Open, Ino}) ->
    is_integer(N) andalso N >= 0 andalso is_list(Path) andalso lists:all(fun name_ok/1, Path)
        andalso lists:member(Type, [dir, file, symlink])
        andalso (Open =:= none orelse Open =:= stale orelse is_integer(Open))
        andalso (Ino =:= none orelse is_integer(Ino));
fid_ok(_) ->
    false.

name_ok(Name) when is_binary(Name), Name =/= <<>>, Name =/= <<".">>, Name =/= <<"..">>,
                   byte_size(Name) =< 255 ->
    binary:match(Name, [<<"/">>, <<0>>]) =:= nomatch;
name_ok(_) ->
    false.

%% Whole pages, in order, not overlapping, inside the memory.
pages_ok([{Off, Bin} | Rest], Min, M)
  when is_integer(Off), Off >= Min, Off rem ?PAGE =:= 0, is_binary(Bin),
       byte_size(Bin) > 0, byte_size(Bin) rem ?PAGE =:= 0, Off + byte_size(Bin) =< M ->
    pages_ok(Rest, Off + byte_size(Bin), M);
pages_ok([], _, _) ->
    true;
pages_ok(_, _, _) ->
    false.
