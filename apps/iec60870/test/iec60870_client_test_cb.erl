%%% `iec60870_client' callback module that reports every call to a test process
%%% as `{cb, Call}', with helpers to wait for them in order. Started with
%%% `{endpoints, Test}' it reports connection events as they are, with their
%%% endpoint; with `{set_role, Client, Role, Test}' it sets the role first.
-module(iec60870_client_test_cb).
-behaviour(iec60870_client).

-export([init/1, points/3, connection_event/2, interrogation/4, end_of_init/3]).
-export([next/0, activated/0, interrogated/1, quiet/0]).

-define(TIMEOUT, 5000).

init(fail) ->
    error(told_to_fail);
init({set_role, Client, Role, Test}) ->
    ok = iec60870_client:set_role(Client, Role),
    init({endpoints, Test});
init({endpoints, Test} = State) when is_pid(Test) ->
    report(init, State);
init(Test) when is_pid(Test) ->
    report(init, Test).

points([{{_, 666}, _} | _], _Info, _Test) ->
    error(told_to_crash);
%% Block until told to go on.
points([{{_, 667}, _} | _], _Info, Test) ->
    {ok, Test} = report({held, self()}, Test),
    receive go_on -> {ok, Test} end;
%% Use the client from its own callback.
points([{{_, 668}, _} | _], _Info, Test) ->
    [Name] = [Name || {Name, _} <- iec60870:which_clients()],
    Result = try iec60870_client:test(Name, 1)
             catch exit:{Reason, _} -> {exit, Reason}
             end,
    report({called, Result}, Test);
points(Points, Info, Test) ->
    report({points, Points, Info}, Test).

connection_event(Event, {endpoints, _} = State) -> report(Event, State);
connection_event({connected, _Endpoint, _Peer}, Test) -> report(connected, Test);
connection_event({activated, _Endpoint}, Test) -> report(activated, Test);
connection_event({down, _Endpoint, Reason}, Test) -> report({down, Reason}, Test).

interrogation(Coa, Qoi, Result, Test) ->
    report({interrogation, Coa, Qoi, Result}, Test).

end_of_init(Coa, Info, Test) ->
    report({end_of_init, Coa, Info}, Test).

report(Call, {endpoints, Test} = State) ->
    Test ! {cb, Call},
    {ok, State};
report(Call, Test) ->
    Test ! {cb, Call},
    {ok, Test}.

%% The next call, whatever it is.
next() ->
    receive {cb, Call} -> Call after ?TIMEOUT -> error(no_callback) end.

activated() ->
    connected = next(),
    activated = next(),
    ok.

%% Collect the points up to the end of a station interrogation of `Coa'. An end
%% of initialization may come first.
interrogated(Coa) ->
    interrogated(Coa, []).

interrogated(Coa, Acc) ->
    case next() of
        {points, Points, #{cot := interrogated_station}} ->
            interrogated(Coa, Acc ++ [{Addr, V} || {Addr, #{value := V}} <- Points]);
        {end_of_init, Coa, _} ->
            interrogated(Coa, Acc);
        {interrogation, Coa, 20, ok} ->
            Acc
    end.

%% No call has been made. Only meaningful after waiting for something that
%% comes later.
quiet() ->
    receive {cb, Call} -> error({unexpected, Call}) after 0 -> ok end.
