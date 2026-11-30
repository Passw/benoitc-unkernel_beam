-module(uk_block_SUITE).
-moduledoc """
The disk server and the data disk template, on scratch files: no kernel
needed. The kernel's side of the block device runs in `uk_distro_SUITE`.
""".

-include_lib("common_test/include/ct.hrl").

-export([all/0, init_per_testcase/2, end_per_testcase/2]).
-export([read_write_flush/1, read_only_refuses_writes/1, size_in_whole_sectors/1,
         missing_disk_is_an_error/1, data_disk_from_template/1,
         data_disk_is_never_replaced/1, kwsparse_refuses_bad_images/1,
         seal_records_a_generation/1, read_only_disks_are_known_by_their_file/1]).

all() ->
    [read_write_flush, read_only_refuses_writes, size_in_whole_sectors,
     missing_disk_is_an_error, data_disk_from_template, data_disk_is_never_replaced,
     kwsparse_refuses_bad_images, seal_records_a_generation,
     read_only_disks_are_known_by_their_file].

init_per_testcase(_, Config) ->
    Dir = filename:join(?config(priv_dir, Config), integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_path(Dir),
    [{dir, Dir} | Config].

end_per_testcase(_, _Config) ->
    ok.

%%% --------------------------------------------------------------- cases ---

read_write_flush(Config) ->
    Path = file(Config, "rw.img", 1 bsl 20),
    {ok, B} = uk_block:start_link([#{path => Path, read_only => false}]),
    [{1048576, 2}] = uk_block:table(B),
    ok = uk_block:write(B, 0, 4096, [<<"hello">>, <<" disk">>]),
    {ok, <<"hello disk">>} = uk_block:read(B, 0, 4096, 10),
    ok = uk_block:flush(B, 0),
    {ok, <<"hello disk">>} = file_part(Path, 4096, 10),
    {error, enodev} = uk_block:read(B, 1, 0, 512).

read_only_refuses_writes(Config) ->
    Path = file(Config, "ro.img", 8192),
    {ok, B} = uk_block:start_link([#{path => Path, read_only => true}]),
    [{8192, 1}] = uk_block:table(B),
    {error, erofs} = uk_block:write(B, 0, 0, <<"x">>),
    ok = uk_block:flush(B, 0),
    {ok, <<0:4096/unit:8>>} = uk_block:read(B, 0, 0, 4096).

%% The kernel counts 512-byte sectors: a tail shorter than one is left out.
size_in_whole_sectors(Config) ->
    Path = file(Config, "odd.img", 1000),
    {ok, B} = uk_block:start_link([#{path => Path, read_only => true},
                                   #{path => Path, read_only => false}]),
    [{512, 1}, {512, 2}] = uk_block:table(B).

missing_disk_is_an_error(Config) ->
    process_flag(trap_exit, true),
    Path = filename:join(?config(dir, Config), "none.img"),
    {error, {disk, Path, enoent}} = uk_block:start_link([#{path => Path, read_only => true}]).

%% A template stores some blocks; the disk made from it has its size, those
%% blocks where they belong and zeros elsewhere.
data_disk_from_template(Config) ->
    Path = filename:join(?config(dir, Config), "data.img"),
    Block = binary:copy(<<"kw">>, 2048),
    ok = uk_block:data_disk(Path, zlib:gzip(template(1 bsl 20, 4096, [{0, Block}, {3, Block}]))),
    1048576 = filelib:file_size(Path),
    {ok, Block} = file_part(Path, 0, 4096),
    {ok, <<0:4096/unit:8>>} = file_part(Path, 4096, 4096),
    {ok, Block} = file_part(Path, 3 * 4096, 4096),
    [] = [F || F <- element(2, file:list_dir(?config(dir, Config))), F =/= "data.img"].

data_disk_is_never_replaced(Config) ->
    Path = filename:join(?config(dir, Config), "data.img"),
    ok = file:write_file(Path, <<"the guest's changes">>),
    ok = uk_block:data_disk(Path, template(1 bsl 20, 4096, [])),
    {ok, <<"the guest's changes">>} = file:read_file(Path).

kwsparse_refuses_bad_images(_Config) ->
    {1048576, 4096, []} = uk_block:kwsparse(template(1 bsl 20, 4096, [])),
    %% Truncated, a block past the end, a block size that is no power of two.
    T = template(1 bsl 20, 4096, [{1, <<0:4096/unit:8>>}]),
    refused(binary:part(T, 0, byte_size(T) - 1)),
    refused(template(4096, 4096, [{1, <<0:4096/unit:8>>}])),
    refused(template(1 bsl 20, 1000, [])),
    refused(<<"not a kwsparse image">>).

%% A snapshot seals a writable disk and records its generation beside it.
%% The first write after a seal raises it, once; so does the first write
%% after the disk is opened again, while opening alone does not.
seal_records_a_generation(Config) ->
    Path = file(Config, "gen.img", 1 bsl 20),
    Spec = #{path => Path, read_only => false},
    #{generation := none} = uk_block:identity(Spec),
    {ok, B} = uk_block:start_link([Spec]),
    ok = uk_block:write(B, 0, 0, <<"a">>),
    {ok, [#{generation := {Uid, 0}} = Sealed]} = uk_block:seal(B),
    Sealed = uk_block:identity(Spec),
    ok = uk_block:write(B, 0, 0, <<"b">>),
    ok = uk_block:write(B, 0, 512, <<"c">>),
    #{generation := {Uid, 1}} = uk_block:identity(Spec),
    {ok, [#{generation := {Uid, 1}}]} = uk_block:seal(B),
    ok = gen_server:stop(B),
    {ok, B2} = uk_block:start_link([Spec]),
    #{generation := {Uid, 1}} = uk_block:identity(Spec),
    ok = uk_block:write(B2, 0, 0, <<"d">>),
    #{generation := {Uid, 2}} = uk_block:identity(Spec).

%% A read-only disk is known by its path, size and mtime; the distro image
%% by its content, wherever it lies.
read_only_disks_are_known_by_their_file(Config) ->
    Path = file(Config, "ro.img", 8192),
    #{path := _, read_only := true, size := 8192, mtime := _} =
        uk_block:identity(#{path => Path, read_only => true}),
    Hash = crypto:hash(sha256, <<0:8192/unit:8>>),
    Distro = #{path => Path, read_only => true, distro => true},
    #{distro := true, size := 8192, sha256 := Hash} = uk_block:identity(Distro),
    {ok, B} = uk_block:start_link([Distro]),
    {ok, [#{sha256 := Hash}]} = uk_block:seal(B),
    false = filelib:is_file(Path ++ ".kwsnap").

%%% ------------------------------------------------------------- helpers ---

file(Config, Name, Size) ->
    Path = filename:join(?config(dir, Config), Name),
    ok = file:write_file(Path, <<0:Size/unit:8>>),
    Path.

file_part(Path, Offset, Len) ->
    {ok, Fd} = file:open(Path, [read, raw, binary]),
    try file:pread(Fd, Offset, Len) after file:close(Fd) end.

refused(Image) ->
    try uk_block:kwsparse(Image) of
        R -> ct:fail({decoded, R})
    catch
        error:_ -> ok
    end.

template(Size, BlockSize, Blocks) ->
    iolist_to_binary([<<"KWSPARS1", Size:64/little, BlockSize:32/little,
                        (length(Blocks)):32/little>>,
                      [<<I:64/little>> || {I, _} <- Blocks],
                      [B || {_, B} <- Blocks]]).
