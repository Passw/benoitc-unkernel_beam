-module(uk_block).
-moduledoc """
The machine's disks: the files behind the kernel's block devices.

The kernel finds its disks once, at boot, by index: `/dev/wda` is the first
one, `/dev/wdb` the next. The base system does not go by those names. It
mounts the disk labelled `kwroot`, a distro image, read-only as the lower
layer of an overlay root, and the disk labelled `kwdata` on `/data`, where
the overlay's upper layer then lives. Without a data disk the upper layer
is a tmpfs in guest memory, lost when the machine stops.

This process holds the files open: a raw file can only be used by the
process that opened it, and the kernel's requests arrive in whichever task
process is running. Every request completes before the host call returns,
as the SDK's Node host does, so the kernel needs no interrupt for them.

`data_disk/2` makes a data disk from the template the kernel carries.
""".
-behaviour(gen_server).

-export([start_link/1, table/1, read/4, write/4, flush/2]).
-export([data_disk/2, kwsparse/1]).
-export([init/1, handle_call/3, handle_cast/2]).

-include_lib("kernel/include/file.hrl").

%% `kwblk_info' flags, as the kernel reads them.
-define(F_RO, 1).
-define(F_FLUSH, 2).

-record(disk, {fd, size, read_only}).

-doc """
Open the disks, in the order the kernel numbers them. A disk is a path and
whether the guest may write it.
""".
-spec start_link([#{path := file:filename_all(), read_only := boolean()}]) ->
          {ok, pid()} | {error, term()}.
start_link(Disks) -> gen_server:start_link(?MODULE, Disks, []).

-doc "Each disk's size in bytes and its `kwblk_info` flags, by index.".
-spec table(pid()) -> [{non_neg_integer(), non_neg_integer()}].
table(Server) -> gen_server:call(Server, table).

-doc "`Len` bytes at `Offset`; past the end of the file they read as zeros.".
-spec read(pid(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ->
          {ok, binary()} | {error, atom()}.
read(Server, Dev, Offset, Len) -> gen_server:call(Server, {read, Dev, Offset, Len}, infinity).

-spec write(pid(), non_neg_integer(), non_neg_integer(), iodata()) -> ok | {error, atom()}.
write(Server, Dev, Offset, Data) -> gen_server:call(Server, {write, Dev, Offset, Data}, infinity).

-spec flush(pid(), non_neg_integer()) -> ok | {error, atom()}.
flush(Server, Dev) -> gen_server:call(Server, {flush, Dev}, infinity).

%%% ----------------------------------------------------------- callbacks ---

init(Specs) ->
    try
        {ok, list_to_tuple([open(S) || S <- Specs])}
    catch
        throw:Why -> {stop, Why}
    end.

handle_call(table, _From, Disks) ->
    {reply, [{D#disk.size, flags(D)} || D <- tuple_to_list(Disks)], Disks};
handle_call({read, Dev, Offset, Len}, _From, Disks) ->
    {reply, with(Dev, Disks, fun(D) -> pread(D, Offset, Len) end), Disks};
handle_call({write, Dev, Offset, Data}, _From, Disks) ->
    {reply, with(Dev, Disks, fun(#disk{read_only = true}) -> {error, erofs};
                                (#disk{fd = Fd}) -> file:pwrite(Fd, Offset, Data)
                             end), Disks};
handle_call({flush, Dev}, _From, Disks) ->
    {reply, with(Dev, Disks, fun(#disk{read_only = true}) -> ok;
                                (#disk{fd = Fd}) -> file:datasync(Fd)
                             end), Disks}.

handle_cast(_Msg, Disks) ->
    {noreply, Disks}.

%%% ------------------------------------------------------------- helpers ---

open(#{path := Path, read_only := RO}) ->
    Modes = [read, raw, binary] ++ [write || not RO],
    case file:read_file_info(Path) of
        {ok, #file_info{type = regular, size = Size}} ->
            case file:open(Path, Modes) of
                %% The kernel counts in 512-byte sectors.
                {ok, Fd} -> #disk{fd = Fd, size = Size band bnot 511, read_only = RO};
                {error, Why} -> throw({disk, Path, Why})
            end;
        {ok, _} -> throw({disk, Path, not_a_file});
        {error, Why} -> throw({disk, Path, Why})
    end.

%% A disk the guest may write asks the kernel for flushes, which reach the
%% file as `datasync'.
flags(#disk{read_only = true}) -> ?F_RO;
flags(#disk{read_only = false}) -> ?F_FLUSH.

with(Dev, Disks, Fun) when Dev < tuple_size(Disks) -> Fun(element(Dev + 1, Disks));
with(_Dev, _Disks, _Fun) -> {error, enodev}.

pread(#disk{fd = Fd}, Offset, Len) ->
    case file:pread(Fd, Offset, Len) of
        {ok, Data} when byte_size(Data) =:= Len -> {ok, Data};
        {ok, Data} -> {ok, <<Data/binary, 0:((Len - byte_size(Data)) * 8)>>};
        eof -> {ok, <<0:(Len * 8)>>};
        {error, _} = E -> E
    end.

%%% ----------------------------------------------------------- data disk ---

-doc """
Make the data disk `Path` from `Template`, the kernel's `unkernel.datadisk`
section: a 4 GiB ext4 file system labelled `kwdata`, written as a sparse
file, so it takes a few megabytes on the host until the guest fills it. A
file that is already there is kept as it is, never replaced: it may hold
the guest's changes.
""".
-spec data_disk(file:filename_all(), binary()) -> ok | {error, term()}.
data_disk(Path, Template) ->
    case filelib:is_file(Path) of
        true -> ok;
        false -> make_data_disk(Path, kwsparse(maybe_gunzip(Template)))
    end.

%% Written beside the final name and linked into place, so a half-written
%% disk never takes the name, and a disk made meanwhile is not replaced.
make_data_disk(Path, {Size, BlockSize, Blocks}) ->
    Tmp = unicode:characters_to_list([Path, ".tmp-", os:getpid()]),
    {ok, Fd} = file:open(Tmp, [write, exclusive, raw, binary]),
    try
        {ok, Size} = file:position(Fd, Size),
        ok = file:truncate(Fd),
        _ = [ok = file:pwrite(Fd, I * BlockSize, B) || {I, B} <- Blocks],
        ok = file:sync(Fd)
    after
        ok = file:close(Fd)
    end,
    R = case file:make_link(Tmp, Path) of
            ok -> ok;
            {error, eexist} -> ok;
            {error, _} = E -> E
        end,
    _ = file:delete(Tmp),
    R.

maybe_gunzip(<<16#1F, 16#8B, _/binary>> = Gz) -> zlib:gunzip(Gz);
maybe_gunzip(Bin) -> Bin.

-doc """
Decode a kwsparse image: its size, its block size, and the blocks it
stores, as `{Index, Bytes}`. Every other block reads as zeros.
""".
-spec kwsparse(binary()) ->
          {non_neg_integer(), pos_integer(), [{non_neg_integer(), binary()}]}.
kwsparse(<<"KWSPARS1", Size:64/little, BlockSize:32/little, N:32/little, Rest/binary>>)
  when BlockSize >= 512, BlockSize band (BlockSize - 1) =:= 0,
       byte_size(Rest) =:= N * (8 + BlockSize) ->
    IndexBytes = 8 * N,
    <<Indexes:IndexBytes/binary, Data/binary>> = Rest,
    Is = [I || <<I:64/little>> <= Indexes],
    true = lists:all(fun(I) -> (I + 1) * BlockSize =< Size end, Is),
    Blocks = [binary:part(Data, K * BlockSize, BlockSize) || K <- lists:seq(0, N - 1)],
    {Size, BlockSize, lists:zip(Is, Blocks)};
kwsparse(_) ->
    error(badarg).
