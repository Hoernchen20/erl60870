-module(simple_scada_callback).
-moduledoc """
Example `m:iec60870_client` callback (`docs/DESIGN.md` section 14) for
`simple_scada`: keeps the latest value of every point in an ETS table and logs
what happens.
""".
-behaviour(iec60870_client).

-export([init/1, points/3, connection_event/2, interrogation/4]).

%% The table belongs to the process that runs the callbacks. If that crashes, the
%% client calls init/1 again and interrogates, which fills the new table.
init(#{table := Table}) ->
    Table = ets:new(Table, [named_table, protected, ordered_set]),
    {ok, #{table => Table}}.

%% Marked as test by the station: not the state of the process.
points(_Points, #{test := true}, State) ->
    {ok, State};
points(Points, #{cot := Cot}, #{table := Table} = State) ->
    true = ets:insert(Table, Points),
    _ = [logger:notice("simple_scada: ~p = ~p ~p (~p)", [Address, Value, Quality, Cot])
         || {Address, #{value := Value, quality := Quality}} <- Points],
    {ok, State}.

connection_event(Event, State) ->
    logger:notice("simple_scada: ~p", [Event]),
    {ok, State}.

%% On `ok' the table is up to date. The client interrogates by itself each time
%% data transfer starts, so also after a lost connection.
interrogation(Coa, _Qoi, Result, State) ->
    logger:notice("simple_scada: interrogation of station ~p: ~p", [Coa, Result]),
    {ok, State}.
