%%% Wire-level interop test: our 104 server driven by `lib60870`'s real
%%% CS104 master implementation (<https://github.com/mz-automation/lib60870>),
%%% not a hand-rolled raw-socket client like the other `*_SUITE's — this is
%%% the docs/DESIGN.md phase 8 "interop test vs lib60870" item.
%%%
%%% `init_per_suite' has `iec60870_interop_lib' fetch and build (or reuse) a
%%% pinned `lib60870' release and compile `interop/master_driver.c' against
%%% it — a small CS104 master program written for this suite (one scenario
%%% per test case, chosen by argv, `RESULT: <scenario> ok|fail: <reason>' on
%%% stdout).
%%%
%%% Any of that failing (no git/cmake/make/gcc, no network, a build error)
%%% is a clean `{skip, Reason}', not a test failure — `rebar3 ct' stays
%%% green offline; CI is expected to run these for real since it normally
%%% has both the toolchain and network egress to github.com.
-module(iec60870_interop_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1]).
-export([interrogate/1, test_command/1, direct_command/1,
         select_before_operate/1, clock_sync/1]).

%% Callback module for the server under test: accepts every command (the
%% driver only ever addresses IOA 100), accepts clock sync.
-export([init/1, select/2, execute/2, clock_sync/3]).

suite() ->
    [{timetrap, {seconds, 180}}].

all() ->
    [interrogate, test_command, direct_command, select_before_operate, clock_sync].

%%%===================================================================
%%% Setup
%%%===================================================================

init_per_suite(Config) ->
    case iec60870_interop_lib:build_driver("master_driver", ?config(priv_dir, Config)) of
        {ok, Driver} ->
            {ok, _} = application:ensure_all_started(iec60870),
            {ok, _} = iec60870:start_server(?MODULE, server_config()),
            Port = iec60870_server:listener_port(?MODULE),
            [{driver, Driver}, {port, Port} | Config];
        {error, Reason} ->
            {skip, Reason}
    end.

end_per_suite(_Config) ->
    iec60870:stop_server(?MODULE).

server_config() ->
    #{transport => {tcp, [{ip, {127, 0, 0, 1}}, {port, 0}]},
      common_addresses => [1],
      data_model => {iec60870_dm_ets, #{points => [
          {{1, 100}, #{type => m_sp_na_1, value => false}},
          {{1, 200}, #{type => m_me_nc_1, value => 3.5}}
      ]}},
      callback => {?MODULE, #{}}}.

init(_Args) -> {ok, #{}}.
select(_Command, State) -> {accept, State}.
execute(_Command, State) -> {ok, State}.
clock_sync(_Coa, _Time, State) -> {ok, State}.

%%%===================================================================
%%% Test cases — one per master_driver.c scenario
%%%===================================================================

interrogate(Config) -> run_scenario(Config, "interrogate").
test_command(Config) -> run_scenario(Config, "test_command").
direct_command(Config) -> run_scenario(Config, "direct_command").
select_before_operate(Config) -> run_scenario(Config, "select_before_operate").
clock_sync(Config) -> run_scenario(Config, "clock_sync").

run_scenario(Config, Scenario) ->
    Driver = ?config(driver, Config),
    Port = ?config(port, Config),
    Args = ["127.0.0.1", integer_to_list(Port), Scenario],
    {Status, Output} = iec60870_interop_lib:exec(Driver, Args, 15000),
    ct:pal("~s (exit ~p):~n~s", [Scenario, Status, Output]),
    Expect = list_to_binary("RESULT: " ++ Scenario ++ " ok"),
    ?assertEqual(0, Status),
    ?assert(binary:match(Output, Expect) =/= nomatch).
