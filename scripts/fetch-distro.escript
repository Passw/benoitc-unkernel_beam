#!/usr/bin/env escript
%% Fetch a distro image of the unkernel release that goes with the kernel,
%% and check it against the release's `distros.json' (size and SHA-256).
%%
%%     escript scripts/fetch-distro.escript VERSION NAME
%%
%% VERSION is the kernel's npm version (UNKERNEL_VERSION in the Makefile),
%% NAME `alpine' or `debian'. The image is written to `priv/NAME.erofs'
%% only once it checks out.
-mode(compile).

main([Version, Name]) ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
    Base = "https://github.com/pithings/unkernel/releases/download/v" ++ Version ++ "/",
    Index = json:decode(get(Base ++ "distros.json")),
    Entry = case [E || #{<<"name">> := N} = E <- maps:get(<<"distros">>, Index),
                       N =:= list_to_binary(Name)] of
                [E] -> E;
                [] -> fail("~s is not a distro of release ~s", [Name, Version])
            end,
    #{<<"file">> := File, <<"size">> := Size, <<"sha256">> := Sha} = Entry,
    io:format("fetching ~s (~b MiB) of release ~s~n", [File, Size bsr 20, Version]),
    Bytes = get(Base ++ binary_to_list(File)),
    byte_size(Bytes) =:= Size orelse fail("~s: ~b bytes, expected ~b", [File, byte_size(Bytes), Size]),
    Hex = binary:encode_hex(crypto:hash(sha256, Bytes), lowercase),
    Hex =:= Sha orelse fail("~s: SHA-256 ~s, expected ~s", [File, Hex, Sha]),
    Out = filename:join("priv", Name ++ ".erofs"),
    Tmp = Out ++ ".part",
    ok = file:write_file(Tmp, Bytes),
    ok = file:rename(Tmp, Out),
    io:format("~s: ~s, SHA-256 checked~n", [Out, maps:get(<<"image">>, Entry)]),
    halt(0);
main(_) ->
    fail("usage: fetch-distro.escript VERSION NAME", []).

get(Url) ->
    Ssl = [{verify, verify_peer}, {cacerts, public_key:cacerts_get()},
           {customize_hostname_check,
            [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}],
    case httpc:request(get, {Url, []}, [{ssl, Ssl}, {autoredirect, true}],
                       [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Body}} -> Body;
        {ok, {{_, Code, _}, _, _}} -> fail("~s: HTTP ~b", [Url, Code]);
        {error, Why} -> fail("~s: ~p", [Url, Why])
    end.

fail(Fmt, Args) ->
    io:format(standard_error, "fetch-distro: " ++ Fmt ++ "~n", Args),
    halt(1).
