%%% A client (`iec60870_client') with two endpoints: failover, planned switch, role
%%% (docs/DESIGN.md section 14). Group `server' runs against this library's own
%%% server, each endpoint behind an `iec60870_test_proxy' of its own; group `raw'
%%% against a `gen_tcp' station with one address, to which the client connects
%%% from two, where a case needs control over every frame.
%%%
%%% Which endpoint is started first depends on which connection opens first, so
%%% the cases ask for the active one and the standby instead of assuming it.
-module(iec60870_client_failover_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("iec60870/include/iec60870_asdu.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1,
         init_per_group/2, end_per_group/2,
         init_per_testcase/2, end_per_testcase/2]).
-export([only_one_started/1, starts_without_the_first/1, fails_over/1,
         frozen_link_fails_over/1, no_failback/1, standby_lost/1, all_lost/1,
         switches/1, switch_refused/1, switch_ends_command/1, ctl_crash_keeps_links/1,
         group_crash_keeps_role/1, role_set_in_init/1]).
-export([switch_waits_for_confirmation/1, unconfirmed_start_moves_on/1,
         unconfirmed_stop_moves_on/1, old_link_lost_during_switch/1,
         target_lost_during_switch/1, target_refuses_start/1, switches_in_turn/1,
         not_sent_during_switch/1, stop_during_switch/1]).
-export([standby_starts_nothing/1, standby_waits_for_confirmation/1,
         standby_unconfirmed/1, standby_while_starting/1, standby_ends_switch/1,
         standby_superseded/1, standby_reconnects/1, stop_during_set_role/1]).

-import(iec60870_client_test_cb, [next/0, quiet/0]).

-define(IP1, {127, 0, 0, 1}).
-define(IP2, {127, 0, 0, 2}).
-define(PARAMS, #{t1 => 5000, t2 => 2000, t3 => 20000}).
-define(SHORT, #{t1 => 300, t2 => 100, t3 => 300}).
%% without TESTFR on an idle link
-define(SHORT_T1, #{t1 => 300, t2 => 100, t3 => 20000}).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [{group, server}, {group, raw}].

groups() ->
    [{server, [only_one_started, starts_without_the_first, fails_over,
               frozen_link_fails_over, no_failback, standby_lost, all_lost,
               switches, switch_refused, switch_ends_command, ctl_crash_keeps_links,
               group_crash_keeps_role, role_set_in_init]},
     {raw, [switch_waits_for_confirmation, unconfirmed_start_moves_on,
            unconfirmed_stop_moves_on, old_link_lost_during_switch,
            target_lost_during_switch, target_refuses_start, switches_in_turn,
            not_sent_during_switch, stop_during_switch,
            standby_starts_nothing, standby_waits_for_confirmation,
            standby_unconfirmed, standby_while_starting, standby_ends_switch,
            standby_superseded, standby_reconnects, stop_during_set_role]}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(iec60870),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_group(Group, Config) ->
    [{group, Group} | Config].

end_per_group(_Group, _Config) ->
    ok.

init_per_testcase(TC, Config) ->
    case ?config(group, Config) of
        server ->
            {ok, _} = iec60870:start_server(TC, server_config()),
            Proxies = [start_proxy(iec60870_server:listener_port(TC), Ip)
                       || Ip <- [?IP1, ?IP2]],
            Endpoints = [#{host => ?IP1, port => iec60870_test_proxy:port(P)}
                         || P <- Proxies],
            [{name, TC}, {endpoints, Endpoints},
             {proxies, maps:from_list(lists:zip(Endpoints, Proxies))} | Config];
        raw ->
            {ok, L} = gen_tcp:listen(0, [binary, {ip, ?IP1}, {active, false}]),
            {ok, Port} = inet:port(L),
            Endpoints = [#{host => ?IP1, port => Port, local_ip => Ip} || Ip <- [?IP1, ?IP2]],
            [{name, TC}, {endpoints, Endpoints}, {listener, L} | Config]
    end.

end_per_testcase(_TC, Config) ->
    Name = ?config(name, Config),
    ok = iec60870:stop_client(Name),
    case ?config(group, Config) of
        server ->
            ok = lists:foreach(fun iec60870_test_proxy:stop/1,
                               maps:values(?config(proxies, Config))),
            ok = iec60870:stop_server(Name);
        raw ->
            _ = gen_tcp:close(?config(listener, Config)),
            ok
    end.

start_proxy(Port, LocalIp) ->
    {ok, Proxy} = iec60870_test_proxy:start_link(#{port => Port, local_ip => LocalIp}),
    true = unlink(Proxy),
    Proxy.

server_config() ->
    #{transport => {tcp, [{ip, ?IP1}, {port, 0}]},
      common_addresses => [1],
      redundancy => #{mode => single},
      data_model => {iec60870_dm_ets,
                     #{points => [{{1, 100}, #{type => m_sp_na_1, value => true}}]}},
      callback => {iec60870_client_test_station, self()},
      params => ?PARAMS}.

%%%===================================================================
%%% Against our server
%%%===================================================================

only_one_started(Config) ->
    {Active, Standby} = start(Config),
    [active, connected] = states(Config, [Active, Standby]),
    [?IP1, ?IP1] = [Ip || #{peer := {Ip, _}} <- iec60870_client:info(?config(name, Config))],
    %% in the order of the configuration
    true = ?config(endpoints, Config)
        =:= [E || #{endpoint := E} <- iec60870_client:info(?config(name, Config))],
    ok = event(Config, 300),
    ok = received(300),
    ok = quiet().

starts_without_the_first(Config) ->
    [First, Second] = ?config(endpoints, Config),
    ok = down(First, Config),
    ok = start_client(Config, #{}),
    Calls = until_interrogated(),
    [Second] = [E || {activated, E} <- Calls],
    ok = up(First, Config),
    ok = until_connected(First),
    [connected, active] = states(Config, [First, Second]).

fails_over(Config) ->
    {Active, Standby} = start(Config),
    ok = down(Active, Config),
    {down, Active, peer_closed} = next(),
    {activated, Standby} = next(),
    _ = until_interrogated(),
    ok = event(Config, 300),
    {points, [{{1, 300}, _}], #{cot := spontaneous}} = next_but_down([Active]).

%% The event goes into the dead link first, and is repeated on the other.
frozen_link_fails_over(Config) ->
    {Active, Standby} = start(Config, #{params => ?SHORT, reconnect => never()}),
    ok = iec60870_test_proxy:freeze(proxy(Active, Config)),
    ok = event(Config, 300),
    {down, Active, t1_timeout} = next(),
    {activated, Standby} = next(),
    Calls = until_interrogated(),
    [_] = [event || {points, [{{1, 300}, _}], #{cot := spontaneous}} <- Calls].

no_failback(Config) ->
    {Active, Standby} = start(Config),
    ok = down(Active, Config),
    {down, Active, peer_closed} = next(),
    {activated, Standby} = next(),
    _ = until_interrogated(),
    ok = up(Active, Config),
    ok = until_connected(Active),
    [connected, active] = states(Config, [Active, Standby]),
    ok = quiet(),
    %% but it is there when needed
    ok = down(Standby, Config),
    {down, Standby, peer_closed} = next(),
    {activated, Active} = next().

%% Nothing happens to the active one.
standby_lost(Config) ->
    {Active, Standby} = start(Config, #{reconnect => never()}),
    ok = down(Standby, Config),
    {down, Standby, peer_closed} = next(),
    [active, waiting] = states(Config, [Active, Standby]),
    ok = iec60870_client:test(?config(name, Config), 1),
    ok = quiet().

all_lost(Config) ->
    {Active, Standby} = start(Config),
    ok = down(Standby, Config),
    {down, Standby, peer_closed} = next(),
    ok = down(Active, Config),
    {down, Active, peer_closed} = next_but_down([Standby]),
    {error, not_active} = iec60870_client:test(?config(name, Config), 1),
    ok = up(Standby, Config),
    %% both are being tried
    {connected, Standby, _} = next_but_down([Active, Standby]),
    {activated, Standby} = next_but_down([Active]).

%% There and back over the same two connections.
switches(Config) ->
    Name = ?config(name, Config),
    {A, B} = start(Config),
    Connections = connections(Config),
    [begin
         ok = iec60870_client:switch(Name, To),
         [connected, active] = states(Config, [From, To]),
         {deactivated, From} = next(),
         {activated, To} = next(),
         _ = until_interrogated(),
         ok = event(Config, Ioa),
         ok = received(Ioa),
         ok = iec60870_client:switch(Name, To),
         ok = quiet()
     end || {From, To, Ioa} <- [{A, B, 300}, {B, A, 301}]],
    Connections = connections(Config).

switch_refused(Config) ->
    Name = ?config(name, Config),
    {Active, Standby} = start(Config, #{reconnect => never()}),
    [{error, unknown_endpoint} = iec60870_client:switch(Name, E)
     || E <- [#{}, #{host => ?IP1, port => 1}, Standby#{prot => 1}]],
    ok = down(Standby, Config),
    {down, Standby, peer_closed} = next(),
    {error, not_connected} = iec60870_client:switch(Name, Standby),
    ok = down(Active, Config),
    {down, Active, peer_closed} = next(),
    {error, not_connected} = iec60870_client:switch(Name, Active),
    ok = quiet().

switch_ends_command(Config) ->
    Name = ?config(name, Config),
    {_Active, Standby} = start(Config),
    Command = #{type => c_sc_na_1, coa => 1, ioa => 7001, value => true},
    Caller = async(fun() -> iec60870_client:command(Name, Command) end),
    {execute_async, _, _} = iec60870_client_test_station:next(),
    ok = iec60870_client:switch(Name, Standby),
    {error, outcome_unknown} = result(Caller),
    ok = iec60870_client:command(Name, Command#{ioa => 1000}),
    %% executed once, not repeated on the new connection
    {execute, #{ioa := 1000}} = iec60870_client_test_station:next(),
    ok = iec60870_client_test_station:quiet().

%% The callback module crashes on this address. The new one hears of both links.
ctl_crash_keeps_links(Config) ->
    {Active, Standby} = start(Config),
    Connections = connections(Config),
    ok = iec60870_server:update(?config(name, Config), {1, 666},
                                #{type => m_it_na_1, value => 1}),
    init = next(),
    Connected = [begin {connected, E, _} = next(), E end || _ <- [1, 2]],
    Connected = ?config(endpoints, Config),
    {activated, Active} = next(),
    _ = until_interrogated(),
    Connections = connections(Config),
    ok = iec60870_client:switch(?config(name, Config), Standby).

%% The configured role is `active': falling back to it would start data transfer
%% behind the back of the node that has taken over.
group_crash_keeps_role(Config) ->
    Name = ?config(name, Config),
    {Active, _} = start(Config),
    ok = iec60870_client:set_role(Name, standby),
    {deactivated, Active} = next(),
    exit(group(Config), kill),
    init = next(),
    [_, _] = [{connected, _, _} = next() || _ <- [1, 2]],
    [connected, connected] = states(Config, ?config(endpoints, Config)),
    {error, standby} = iec60870_client:switch(Name, hd(?config(endpoints, Config))),
    ok = quiet(),
    ok = iec60870_client:set_role(Name, active),
    {activated, _} = next().

%% Before the first connection is opened, and from within the client.
role_set_in_init(Config) ->
    Name = ?config(name, Config),
    Callback = {iec60870_client_test_cb, {set_role, Name, standby, self()}},
    ok = start_client(Config, #{callback => Callback}),
    [_, _] = [{connected, _, _} = next() || _ <- [1, 2]],
    [connected, connected] = states(Config, ?config(endpoints, Config)),
    {error, standby} = iec60870_client:switch(Name, hd(?config(endpoints, Config))),
    ok = quiet().

%%%===================================================================
%%% Against a raw station
%%%===================================================================

%% Never two started at a time: lib60870 closes the old connection then.
switch_waits_for_confirmation(Config) ->
    {{_, SA} = A, {B, SB}} = start_raw(Config, #{}),
    Caller = switch(B, Config),
    {u, stopdt_act} = recv_frame(SA),
    ok = ping(SB),
    ok = still_waiting(Caller),
    ok = stopped(A),
    {u, startdt_act} = recv_frame(SB),
    ok = still_waiting(Caller),
    ok = started({B, SB}),
    ok = result(Caller),
    ok = ping(SA).

%% A station that accepts connections but does not start data transfer does not
%% keep the client from the other one.
unconfirmed_start_moves_on(Config) ->
    ok = start_client(Config, #{params => ?SHORT_T1, reconnect => never()}),
    {{A, SA}, B} = accept_both(Config),
    {u, startdt_act} = recv_frame(SA),
    {down, A, t1_timeout} = next(),
    ok = confirm_start(B).

unconfirmed_stop_moves_on(Config) ->
    {{A, SA}, {B, _} = Standby} =
        start_raw(Config, #{params => ?SHORT_T1, reconnect => never()}),
    Caller = switch(B, Config),
    {u, stopdt_act} = recv_frame(SA),
    {down, A, t1_timeout} = next(),
    ok = confirm_start(Standby),
    ok = result(Caller).

old_link_lost_during_switch(Config) ->
    {{A, SA}, {B, _} = Standby} = start_raw(Config, #{reconnect => never()}),
    Caller = switch(B, Config),
    {u, stopdt_act} = recv_frame(SA),
    ok = gen_tcp:close(SA),
    {down, A, peer_closed} = next(),
    ok = confirm_start(Standby),
    ok = result(Caller).

%% Back to the old one, but only once it has confirmed the stop.
target_lost_during_switch(Config) ->
    {{_, SA} = Active, {B, SB}} = start_raw(Config, #{reconnect => never()}),
    Caller = switch(B, Config),
    {u, stopdt_act} = recv_frame(SA),
    ok = gen_tcp:close(SB),
    {down, B, peer_closed} = next(),
    {error, failed} = result(Caller),
    ok = ping(SA),
    ok = stopped(Active),
    ok = confirm_start(Active).

target_refuses_start(Config) ->
    {{_, SA} = Active, {B, SB}} = start_raw(Config, #{reconnect => never()}),
    Caller = switch(B, Config),
    {u, stopdt_act} = recv_frame(SA),
    ok = stopped(Active),
    {u, startdt_act} = recv_frame(SB),
    ok = gen_tcp:close(SB),
    {down, B, peer_closed} = next(),
    {error, failed} = result(Caller),
    ok = confirm_start(Active).

%% A second switch waits for the first one.
switches_in_turn(Config) ->
    {{A, SA} = Active, {B, SB} = Standby} = start_raw(Config, #{}),
    There = switch(B, Config),
    {u, stopdt_act} = recv_frame(SA),
    Back = switch(A, Config),
    ok = stopped(Active),
    ok = confirm_start(Standby),
    ok = result(There),
    {u, stopdt_act} = recv_frame(SB),
    ok = stopped(Standby),
    ok = confirm_start(Active),
    ok = result(Back).

%% Data still comes until the station has confirmed, but nothing is sent.
not_sent_during_switch(Config) ->
    Name = ?config(name, Config),
    {{_, SA} = Active, {B, _} = Standby} = start_raw(Config, #{}),
    Caller = switch(B, Config),
    {u, stopdt_act} = recv_frame(SA),
    {error, not_sent} = iec60870_client:test(Name, 1),
    Point = #asdu{type = m_sp_na_1, cot = spontaneous, coa = 1,
                  objects = [#object{ioa = 300, value = true}]},
    ok = send_frame(SA, {i, 0, 0, iec60870_asdu:encode(Point)}),
    ok = received(300),
    {s, 1} = recv_frame(SA),
    ok = stopped(Active),
    {error, not_active} = iec60870_client:test(Name, 1),
    ok = confirm_start(Standby),
    ok = result(Caller).

stop_during_switch(Config) ->
    {{_, SA}, {B, _}} = start_raw(Config, #{}),
    Caller = switch(B, Config),
    {u, stopdt_act} = recv_frame(SA),
    ok = iec60870:stop_client(?config(name, Config)),
    {error, failed} = result(Caller).

standby_starts_nothing(Config) ->
    Name = ?config(name, Config),
    ok = start_client(Config, #{role => standby, on_activated => []}),
    {{_, S1} = L1, {_, S2} = L2} = accept_both(Config),
    ok = ping(S1),
    ok = ping(S2),
    {error, not_active} = iec60870_client:test(Name, 1),
    [First, Second] = ?config(endpoints, Config),
    {error, standby} = iec60870_client:switch(Name, Second),
    {error, unknown_endpoint} = iec60870_client:switch(Name, #{}),
    ok = iec60870_client:set_role(Name, standby),
    ok = iec60870_client:set_role(Name, active),
    ok = confirm_start(lists:keyfind(First, 1, [L1, L2])),
    ok = iec60870_client:set_role(Name, active),
    ok = ping(S1),
    ok = ping(S2).

%% The other node starts data transfer after this call has returned.
standby_waits_for_confirmation(Config) ->
    {{_, SA} = A, {_, SB}} = start_raw(Config, #{}),
    Caller = set_role(standby, Config),
    {u, stopdt_act} = recv_frame(SA),
    ok = ping(SB),
    ok = still_waiting(Caller),
    ok = stopped(A),
    ok = result(Caller),
    ok = ping(SA),
    ok = ping(SB).

standby_unconfirmed(Config) ->
    {{A, SA}, {_, SB}} =
        start_raw(Config, #{params => ?SHORT_T1, reconnect => never()}),
    Caller = set_role(standby, Config),
    {u, stopdt_act} = recv_frame(SA),
    {down, A, t1_timeout} = next(),
    ok = result(Caller),
    ok = ping(SB).

%% One station confirms STARTDT afterwards, the other never does.
standby_while_starting(Config) ->
    ok = start_client(Config, #{params => ?SHORT_T1, reconnect => never(),
                                on_activated => []}),
    {{A, SA}, {_, SB} = B} = accept_both(Config),
    {u, startdt_act} = recv_frame(SA),
    First = request_role(standby, Config),
    {down, A, t1_timeout} = next(),
    {reply, ok} = gen_statem:receive_response(First, 5000),
    ok = ping(SB),
    ok = iec60870_client:set_role(?config(name, Config), active),
    {u, startdt_act} = recv_frame(SB),
    Second = request_role(standby, Config),
    ok = started(B),
    {u, stopdt_act} = recv_frame(SB),
    ok = stopped(B),
    {reply, ok} = gen_statem:receive_response(Second, 5000),
    ok = ping(SB).

standby_ends_switch(Config) ->
    {{_, SA} = Active, {B, SB}} = start_raw(Config, #{}),
    Switch = switch(B, Config),
    {u, stopdt_act} = recv_frame(SA),
    Role = set_role(standby, Config),
    {error, standby} = result(Switch),
    ok = still_waiting(Role),
    ok = stopped(Active),
    ok = result(Role),
    ok = ping(SB).

%% Its caller must not take data transfer for stopped.
standby_superseded(Config) ->
    {{_, SA} = Active, {_, _} = Standby} = start_raw(Config, #{}),
    Caller = set_role(standby, Config),
    {u, stopdt_act} = recv_frame(SA),
    ok = iec60870_client:set_role(?config(name, Config), active),
    {error, superseded} = result(Caller),
    ok = stopped(Active),
    [First, _] = ?config(endpoints, Config),
    ok = confirm_start(lists:keyfind(First, 1, [Active, Standby])).

standby_reconnects(Config) ->
    ok = start_client(Config, #{role => standby}),
    {{A, SA}, {_, SB}} = accept_both(Config),
    ok = gen_tcp:close(SA),
    {down, A, peer_closed} = next(),
    {ok, New} = gen_tcp:accept(?config(listener, Config), 5000),
    {connected, A, _} = next(),
    ok = ping(New),
    ok = ping(SB).

stop_during_set_role(Config) ->
    {{_, SA}, _} = start_raw(Config, #{}),
    Caller = set_role(standby, Config),
    {u, stopdt_act} = recv_frame(SA),
    ok = iec60870:stop_client(?config(name, Config)),
    {error, failed} = result(Caller).

%%%===================================================================
%%% Helpers
%%%===================================================================

start_client(Config, Overrides) ->
    Defaults = #{endpoints => ?config(endpoints, Config),
                 common_addresses => [1],
                 reconnect => #{min => 50, max => 200},
                 params => ?PARAMS,
                 callback => {iec60870_client_test_cb, {endpoints, self()}}},
    {ok, _} = iec60870:start_client(?config(name, Config), maps:merge(Defaults, Overrides)),
    init = next(),
    ok.

%% Not within a test case.
never() ->
    #{min => 60000, max => 60000}.

%% `{Active, Standby}' once both are open and the station is interrogated.
start(Config) -> start(Config, #{}).

start(Config, Overrides) ->
    ok = start_client(Config, Overrides),
    Calls = until_interrogated(),
    [Active] = [E || {activated, E} <- Calls],
    [Standby] = ?config(endpoints, Config) -- [Active],
    case [E || {connected, E, _} <- Calls, E =:= Standby] of
        [Standby] -> ok;
        [] -> ok = until_connected(Standby)
    end,
    {Active, Standby}.

%% As start/2, against the raw station and without the interrogation:
%% `{{Active, Socket}, {Standby, Socket}}'.
start_raw(Config, Overrides) ->
    ok = start_client(Config, Overrides#{on_activated => []}),
    {Active, Standby} = accept_both(Config),
    ok = confirm_start(Active),
    {Active, Standby}.

%% Both connections, the one that is to be started first.
accept_both(Config) ->
    Sockets = maps:from_list([begin
                                  {ok, S} = gen_tcp:accept(?config(listener, Config), 5000),
                                  {ok, {Ip, _}} = inet:peername(S),
                                  {Ip, S}
                              end || _ <- [1, 2]]),
    [First, Second] = [begin
                           {connected, #{local_ip := Ip} = E, _} = next(),
                           {E, maps:get(Ip, Sockets)}
                       end || _ <- [1, 2]],
    {First, Second}.

confirm_start({_, S} = Link) ->
    {u, startdt_act} = recv_frame(S),
    started(Link).

started({Endpoint, S}) ->
    ok = send_frame(S, {u, startdt_con}),
    {activated, Endpoint} = next(),
    ok.

stopped({Endpoint, S}) ->
    ok = send_frame(S, {u, stopdt_con}),
    {deactivated, Endpoint} = next(),
    ok.

switch(Endpoint, Config) ->
    async(fun() -> iec60870_client:switch(?config(name, Config), Endpoint) end).

set_role(Role, Config) ->
    async(fun() -> iec60870_client:set_role(?config(name, Config), Role) end).

%% As set_role/2, but certain to have been received when this returns.
request_role(Role, Config) ->
    Request = gen_statem:send_request(group(Config), {set_role, Role}),
    _ = iec60870_client:info(?config(name, Config)),
    Request.

group(Config) ->
    iec60870_registry:whereis_name({client_group, ?config(name, Config)}).

proxy(Endpoint, Config) -> maps:get(Endpoint, ?config(proxies, Config)).
down(Endpoint, Config) -> iec60870_test_proxy:down(proxy(Endpoint, Config)).
up(Endpoint, Config) -> iec60870_test_proxy:up(proxy(Endpoint, Config)).

states(Config, Endpoints) ->
    Info = #{E => S || #{endpoint := E, state := S}
                           <- iec60870_client:info(?config(name, Config))},
    [maps:get(E, Info) || E <- Endpoints].

connections(Config) ->
    Sup = iec60870_registry:whereis_name({client_conn_sup, ?config(name, Config)}),
    lists:sort([Pid || {_, Pid, _, _} <- supervisor:which_children(Sup)]).

event(Config, Ioa) ->
    iec60870_server:update(?config(name, Config), {1, Ioa},
                           #{type => m_sp_na_1, value => true}).

received(Ioa) ->
    {points, [{{1, Ioa}, #{value := true}}], #{cot := spontaneous}} = next(),
    ok.

until_interrogated() ->
    case next() of
        {interrogation, 1, 20, ok} -> [];
        Call -> [Call | until_interrogated()]
    end.

%% Attempts may fail before the way is free.
until_connected(Endpoint) ->
    {connected, Endpoint, _} = next_but_down([Endpoint]),
    ok.

%% The next call, except for failed attempts to reach one of `Endpoints'.
next_but_down(Endpoints) ->
    case next() of
        {down, Endpoint, {connect_failed, _}} = Call ->
            true = lists:member(Endpoint, Endpoints) orelse error({unexpected, Call}),
            next_but_down(Endpoints);
        Call ->
            Call
    end.

%% Run a blocking call in another process.
async(Fun) ->
    Test = self(),
    spawn_link(fun() -> Test ! {self(), Fun()} end).

result(Pid) ->
    receive {Pid, Result} -> Result after 5000 -> ct:fail(no_result) end.

still_waiting(Pid) ->
    receive {Pid, Result} -> ct:fail({unexpected, Result}) after 0 -> ok end.

%% Everything before is processed, and nothing else was sent.
ping(S) ->
    ok = send_frame(S, {u, testfr_act}),
    {u, testfr_con} = recv_frame(S),
    ok.

send_frame(S, Frame) ->
    gen_tcp:send(S, iec60870_104_apci:encode(Frame)).

recv_frame(S) ->
    {ok, <<16#68, Len>>} = gen_tcp:recv(S, 2, 5000),
    {ok, Body} = gen_tcp:recv(S, Len, 5000),
    {ok, Frame, <<>>} = iec60870_104_apci:decode(<<16#68, Len, Body/binary>>),
    Frame.
