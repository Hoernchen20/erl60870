-module(simple_scada).
-moduledoc """
Runnable example: a minimal controlling station for the `simple_rtu` example. It
keeps the latest value of each point and operates the switch at IOA 100. See
`examples/README.md` for how to run it.
""".

-export([start/0, start/1, stop/0, values/0, switch/1]).

-define(CLIENT, simple_scada).
-define(COA, 1).
-define(SWITCH, 100).

-doc "Connect to a station on this computer, port 2404.".
start() ->
    start([#{host => {127, 0, 0, 1}}]).

-doc """
Connect to a station elsewhere, for example `[#{host => {10, 0, 0, 5}}]`. Several
endpoints are redundant ways to the same station.
""".
start(Endpoints) ->
    {ok, _} = application:ensure_all_started(iec60870),
    iec60870:start_client(?CLIENT, #{
        endpoints => Endpoints,
        common_addresses => [?COA],
        callback => {simple_scada_callback, #{table => ?CLIENT}},
        reconnect => #{min => 1000, max => 10000}
    }).

stop() ->
    iec60870:stop_client(?CLIENT).

-doc """
The latest value of each point. While no connection is active, see
`iec60870_client:info/1`, these are the values from before it was lost.
""".
values() ->
    [{Address, Value, Quality}
     || {Address, #{value := Value, quality := Quality}} <- ets:tab2list(?CLIENT)].

-doc """
Turn the switch on (`true`) or off, with select before operate. Not every error
means that nothing has happened: after `timeout`, for one, look at the value of
the switch before trying again. `t:iec60870_client:request_error/0` has the list.
""".
switch(On) when is_boolean(On) ->
    iec60870_client:command(?CLIENT, #{type => c_sc_na_1, coa => ?COA, ioa => ?SWITCH,
                                       value => On, mode => select_and_execute}).
