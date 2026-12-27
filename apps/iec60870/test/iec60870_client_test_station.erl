%%% `iec60870_server' callback module for the client's tests: reports every
%%% command to a test process as `{station, Call}'. Some addresses behave
%%% differently, see below.
-module(iec60870_client_test_station).
-behaviour(iec60870_server).

-export([init/1, select/2, execute/2, clock_sync/3, set_parameter/5,
         activate_parameter/4]).
-export([next/0, quiet/0]).

init(Test) -> {ok, Test}.

%% 5001: refuse the select
select(#{ioa := 5001} = Cmd, Test) ->
    report({select, Cmd}, Test),
    {reject, act_con, Test};
select(Cmd, Test) ->
    report({select, Cmd}, Test),
    {accept, Test}.

%% 6001: refuse; 7001: leave the end to the test
execute(#{ioa := 6001} = Cmd, Test) ->
    report({execute, Cmd}, Test),
    {error, unknown_ioa, Test};
execute(#{ioa := 7001} = Cmd, Test) ->
    Ref = make_ref(),
    report({execute_async, Cmd, Ref}, Test),
    {async, Ref, Test};
execute(Cmd, Test) ->
    report({execute, Cmd}, Test),
    {ok, Test}.

clock_sync(Coa, Time, Test) ->
    report({clock_sync, Coa, Time}, Test),
    {ok, Test}.

set_parameter(Coa, Ioa, Value, Qpm, Test) ->
    report({set_parameter, Coa, Ioa, Value, Qpm}, Test),
    {ok, Test}.

activate_parameter(Coa, Ioa, Qpa, Test) ->
    report({activate_parameter, Coa, Ioa, Qpa}, Test),
    {ok, Test}.

report(Call, Test) ->
    Test ! {station, Call},
    ok.

next() ->
    receive {station, Call} -> Call after 5000 -> error(no_station_call) end.

%% Only meaningful after waiting for something that comes later.
quiet() ->
    receive {station, Call} -> error({unexpected, Call}) after 0 -> ok end.
