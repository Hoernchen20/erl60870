%%% Shared by the interop suites: fetches a pinned `lib60870' release
%%% (<https://github.com/mz-automation/lib60870>, shallow git clone) into a
%%% local cache (`filename:basedir(user_cache, "iec60870_interop")', e.g.
%%% `~/.cache/iec60870_interop'), builds it with `cmake' the first time it is
%%% needed, and compiles the C drivers in `interop/' against it.
%%%
%%% Every failure (no git/cmake/make/gcc, no network, a build error) comes
%%% back as `{error, Reason}' with a printable reason, for the suite to turn
%%% into a `{skip, Reason}'.
-module(iec60870_interop_lib).

-export([build_driver/2, exec/3]).

-define(LIB60870_TAG, "v2.4.1").
-define(LIB60870_URL, "https://github.com/mz-automation/lib60870.git").

%% Compile `interop/<Name>.c' into `OutDir'; returns the executable's path.
build_driver(Name, OutDir) ->
    case ensure_lib60870() of
        {ok, Lib} -> compile_driver(Name, OutDir, Lib);
        {error, _} = Error -> Error
    end.

%%%===================================================================
%%% lib60870 fetch + build (cached)
%%%===================================================================

ensure_lib60870() ->
    CacheDir = filename:basedir(user_cache, "iec60870_interop"),
    RepoDir = filename:join(CacheDir, "lib60870-" ++ ?LIB60870_TAG),
    CDir = filename:join(RepoDir, "lib60870-C"),
    BuildDir = filename:join(CDir, "build"),
    Archive = filename:join([BuildDir, "src", "liblib60870.a"]),
    Lib = #{c_dir => CDir, archive => Archive},
    case filelib:is_regular(Archive) of
        true -> {ok, Lib};
        false -> fetch_and_build(CacheDir, RepoDir, CDir, BuildDir, Lib)
    end.

fetch_and_build(CacheDir, RepoDir, CDir, BuildDir, Lib) ->
    case missing_tool() of
        {missing, Tool} ->
            {error, "lib60870 not cached locally and '" ++ Tool ++
                    "' is not on PATH"};
        ok ->
            ok = filelib:ensure_dir(filename:join(CacheDir, ".")),
            _ = file:del_dir_r(RepoDir),
            case run_cmd("git", ["clone", "--depth", "1", "--branch",
                                 ?LIB60870_TAG, ?LIB60870_URL, RepoDir], 120000) of
                {0, _} -> configure_and_build(CDir, BuildDir, Lib);
                {_, Out} -> {error, "git clone of lib60870 failed (no network?): " ++ tidy(Out)}
            end
    end.

configure_and_build(CDir, BuildDir, #{archive := Archive} = Lib) ->
    Jobs = integer_to_list(max(1, erlang:system_info(schedulers_online))),
    case run_cmd("cmake", ["-S", CDir, "-B", BuildDir,
                           "-DCMAKE_BUILD_TYPE=Release"], 60000) of
        {0, _} ->
            case run_cmd("cmake", ["--build", BuildDir, "-j", Jobs], 120000) of
                {0, _} ->
                    case filelib:is_regular(Archive) of
                        true -> {ok, Lib};
                        false -> {error, "lib60870 built but liblib60870.a is missing"}
                    end;
                {_, Out} -> {error, "lib60870 build failed: " ++ tidy(Out)}
            end;
        {_, Out} -> {error, "cmake configure of lib60870 failed: " ++ tidy(Out)}
    end.

missing_tool() ->
    missing_tool(["git", "cmake", "make", "gcc"]).

missing_tool([]) -> ok;
missing_tool([Tool | Rest]) ->
    case os:find_executable(Tool) of
        false -> {missing, Tool};
        _ -> missing_tool(Rest)
    end.

%%%===================================================================
%%% Driver compile
%%%===================================================================

compile_driver(Name, OutDir, #{c_dir := CDir, archive := Archive}) ->
    TestDir = filename:dirname(code:which(?MODULE)),
    Source = filename:join([TestDir, "interop", Name ++ ".c"]),
    Out = filename:join(OutDir, Name),
    Includes = [filename:join([CDir, "config"]),
                filename:join([CDir, "src", "file-service"]),
                filename:join([CDir, "src", "inc", "api"]),
                filename:join([CDir, "src", "inc", "internal"]),
                filename:join([CDir, "src", "common", "inc"]),
                filename:join([CDir, "src", "hal", "inc"])],
    IncludeArgs = lists:append([["-I", I] || I <- Includes]),
    Args = ["-O2", "-Wall"] ++ IncludeArgs ++
           [Source, Archive, "-lpthread", "-o", Out],
    case run_cmd("gcc", Args, 30000) of
        {0, _} -> {ok, Out};
        {_, Out2} -> {error, "failed to compile " ++ Name ++ ": " ++ tidy(Out2)}
    end.

%%%===================================================================
%%% Process helpers
%%%===================================================================

run_cmd(Exe, Args, Timeout) ->
    case os:find_executable(Exe) of
        false -> {127, list_to_binary("executable not found: " ++ Exe)};
        Path -> exec(Path, Args, Timeout)
    end.

exec(Path, Args, Timeout) ->
    Port = open_port({spawn_executable, Path},
                      [{args, Args}, exit_status, stderr_to_stdout, binary]),
    collect(Port, <<>>, Timeout).

collect(Port, Acc, Timeout) ->
    receive
        {Port, {data, Data}} -> collect(Port, <<Acc/binary, Data/binary>>, Timeout);
        {Port, {exit_status, Status}} -> {Status, Acc}
    after Timeout ->
        catch port_close(Port),
        {timeout, Acc}
    end.

tidy(Bin) -> binary_to_list(Bin).
