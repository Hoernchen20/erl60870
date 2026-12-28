%%% The 104 client against `lib60870''s real CS104 slave
%%% (`interop/slave_driver.c'), set up the way a redundant control centre
%%% sees it: one server address, and one redundancy group on the server
%%% holding two client addresses (127.0.0.1 and 127.0.0.2).
%%%
%%% The first group of cases plays the client with raw frames, which checks the
%%% harness and pins down the switchover behaviour of lib60870 that the client
%%% has to cope with. The `conn_*' cases use `iec60870_104_conn' in the
%%% controlling role, the `client_*' cases the whole `iec60870_client'.
%%%
%%% Skipped, like `iec60870_interop_SUITE', if lib60870 cannot be built.
-module(iec60870_client_interop_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("iec60870/include/iec60870_asdu.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1,
         init_per_testcase/2, end_per_testcase/2]).
-export([interrogate/1, single_command/1, peer_outside_group_refused/1,
         standby_gets_no_events/1, abrupt_switchover_closes_old/1,
         orderly_switchover_keeps_old/1, unacked_event_replayed/1,
         conn_interrogate/1, conn_restart_keeps_sequence/1,
         conn_orderly_switchover/1, conn_outside_group_closed/1]).
-export([client_interrogates/1, client_reconnects/1, client_rejected_station/1, client_commands/1,
         client_system_functions/1, client_fails_over/1, client_switches/1,
         client_hands_over/1]).

-define(IP1, {127, 0, 0, 1}).
-define(IP2, {127, 0, 0, 2}).
-define(IP3, {127, 0, 0, 3}).

suite() ->
    [{timetrap, {seconds, 180}}].

all() ->
    [interrogate, single_command, peer_outside_group_refused,
     standby_gets_no_events, abrupt_switchover_closes_old,
     orderly_switchover_keeps_old, unacked_event_replayed,
     conn_interrogate, conn_restart_keeps_sequence, conn_orderly_switchover,
     conn_outside_group_closed,
     client_interrogates, client_reconnects, client_rejected_station, client_commands,
     client_system_functions, client_fails_over, client_switches,
     client_hands_over].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(iec60870),
    case iec60870_interop_lib:build_driver("slave_driver", ?config(priv_dir, Config)) of
        {ok, Driver} -> [{driver, Driver} | Config];
        {error, Reason} -> {skip, Reason}
    end.

end_per_suite(_Config) ->
    ok.

init_per_testcase(_TC, Config) ->
    Config.

%% The slave's port is owned by the test case process and closes with it.
end_per_testcase(TC, _Config) ->
    ok = iec60870:stop_client({TC, other}),
    iec60870:stop_client(TC).

%%%===================================================================
%%% Cases
%%%===================================================================

interrogate(Config) ->
    Slave = start_slave(Config),
    S = connect(Slave, ?IP1),
    ok = startdt(S),
    ok = send_asdu(S, 0, 0, c_ic_na_1, #object{ioa = 0, value = 20}),
    #asdu{type = c_ic_na_1, cot = act_con, negative = false} = recv_asdu(S, 0),
    #asdu{type = m_sp_na_1, cot = interrogated_station,
          objects = [#object{ioa = 100, value = true}]} = recv_asdu(S, 1),
    #asdu{type = m_me_nc_1, cot = interrogated_station,
          objects = [#object{ioa = 200, value = 3.5}]} = recv_asdu(S, 2),
    #asdu{type = c_ic_na_1, cot = act_term} = recv_asdu(S, 3),
    _ = iec60870_interop_slave:expect(Slave, "GI 1 20").

single_command(Config) ->
    Slave = start_slave(Config),
    S = connect(Slave, ?IP1),
    ok = startdt(S),
    Execute = #{select => false, qu => 0},
    ok = send_asdu(S, 0, 0, c_sc_na_1,
                   #object{ioa = 100, value = true, qualifier = Execute}),
    #asdu{cot = act_con, negative = false} = recv_asdu(S, 0),
    #asdu{cot = act_term} = recv_asdu(S, 1),
    _ = iec60870_interop_slave:expect(Slave, "CMD 1 100 1 execute ok"),
    ok = send_asdu(S, 1, 2, c_sc_na_1,
                   #object{ioa = 999, value = true, qualifier = Execute}),
    #asdu{cot = unknown_ioa, negative = true} = recv_asdu(S, 2),
    _ = iec60870_interop_slave:expect(Slave, "CMD 1 999 1 execute rejected").

peer_outside_group_refused(Config) ->
    Slave = start_slave(Config),
    S = connect(Slave, ?IP3),
    {error, closed} = gen_tcp:recv(S, 0, 2000).

standby_gets_no_events(Config) ->
    Slave = start_slave(Config),
    {A, B} = active_and_standby(Slave),
    ok = iec60870_interop_slave:spontaneous(Slave, 100, true),
    #asdu{cot = spontaneous} = recv_asdu(A, 0),
    %% the standby link is alive, and the first thing on it is the TESTFR reply
    ok = send_frame(B, {u, testfr_act}),
    {u, testfr_con} = recv_frame(B).

%% STARTDT on the standby while the other link is still started: lib60870
%% closes the old one.
abrupt_switchover_closes_old(Config) ->
    Slave = start_slave(Config),
    {A, B} = active_and_standby(Slave),
    ok = startdt(B),
    {error, closed} = gen_tcp:recv(A, 0, 2000).

%% STOPDT first: the old link stays up as the new standby.
orderly_switchover_keeps_old(Config) ->
    Slave = start_slave(Config),
    {A, B} = active_and_standby(Slave),
    ok = send_frame(A, {u, stopdt_act}),
    {u, stopdt_con} = recv_frame(A),
    ok = startdt(B),
    ok = send_frame(A, {u, testfr_act}),
    {u, testfr_con} = recv_frame(A).

%% The group's queue belongs to both clients: an event the first one never
%% acknowledged goes to the second.
unacked_event_replayed(Config) ->
    Slave = start_slave(Config),
    {A, B} = active_and_standby(Slave),
    ok = iec60870_interop_slave:spontaneous(Slave, 101, true),
    ok = iec60870_interop_slave:spontaneous(Slave, 102, true),
    #asdu{objects = [#object{ioa = 101}]} = recv_asdu(A, 0),
    #asdu{objects = [#object{ioa = 102}]} = recv_asdu(A, 1),
    ok = startdt(B),
    #asdu{objects = [#object{ioa = 101}]} = recv_asdu(B, 0),
    #asdu{objects = [#object{ioa = 102}]} = recv_asdu(B, 1).

conn_interrogate(Config) ->
    Slave = start_slave(Config),
    C = open_conn(Slave, ?IP2),
    ok = start_conn(C),
    _ = iec60870_interop_slave:expect(Slave, "EVENT activated 127.0.0.2"),
    ok = conn_interrogation(C, 1).

%% Stop and start again on one connection: both ends must go on counting.
conn_restart_keeps_sequence(Config) ->
    Slave = start_slave(Config),
    C = open_conn(Slave, ?IP1),
    ok = start_conn(C),
    ok = conn_interrogation(C, 1),
    ok = stop_conn(C),
    ok = iec60870_interop_slave:spontaneous(Slave, 101, true),
    ok = start_conn(C),
    #asdu{objects = [#object{ioa = 101}]} = conn_asdu(C),
    ok = conn_interrogation(C, 2).

%% The first event is still unacknowledged when STOPDT is due (w and t2 are far
%% away). It must be acknowledged then, so the other link gets only the second.
conn_orderly_switchover(Config) ->
    Slave = start_slave(Config),
    A = open_conn(Slave, ?IP1),
    B = open_conn(Slave, ?IP2),
    ok = start_conn(A),
    ok = iec60870_interop_slave:spontaneous(Slave, 101, true),
    #asdu{objects = [#object{ioa = 101}]} = conn_asdu(A),
    ok = stop_conn(A),
    ok = iec60870_interop_slave:spontaneous(Slave, 102, true),
    ok = start_conn(B),
    #asdu{objects = [#object{ioa = 102}]} = conn_asdu(B),
    #{state := connected} = iec60870_104_conn:info(A).

conn_outside_group_closed(Config) ->
    Slave = start_slave(Config),
    {ok, C} = start_conn_process(Slave, ?IP3),
    receive
        {iec60870, C, {closed, _}} -> ok
    after 5000 -> ct:fail(not_closed)
    end.

client_interrogates(Config) ->
    Slave = start_slave(Config),
    ok = start_client(?FUNCTION_NAME, iec60870_interop_slave:port(Slave)),
    ok = iec60870_client_test_cb:activated(),
    [{{1, 100}, true}, {{1, 200}, 3.5}] = iec60870_client_test_cb:interrogated(1),
    ok = iec60870_interop_slave:spontaneous(Slave, 101, true),
    {points, [{{1, 101}, #{type := m_sp_na_1, value := true}}], #{cot := spontaneous}} =
        iec60870_client_test_cb:next().

%% The event is queued while there is no connection, and comes after it is back.
client_reconnects(Config) ->
    Slave = start_slave(Config),
    {ok, Proxy} = iec60870_test_proxy:start_link(
                    #{port => iec60870_interop_slave:port(Slave)}),
    ok = start_client(?FUNCTION_NAME, iec60870_test_proxy:port(Proxy)),
    ok = iec60870_client_test_cb:activated(),
    _ = iec60870_client_test_cb:interrogated(1),
    ok = iec60870_test_proxy:down(Proxy),
    {down, peer_closed} = iec60870_client_test_cb:next(),
    ok = iec60870_interop_slave:spontaneous(Slave, 101, true),
    ok = iec60870_test_proxy:up(Proxy),
    Calls = client_calls_until({interrogation, 1, 20, ok}),
    true = lists:member(activated, Calls),
    [_] = [event || {points, [{{1, 101}, _}], #{cot := spontaneous}} <- Calls].

client_rejected_station(Config) ->
    Slave = start_slave(Config),
    ok = start_client(?FUNCTION_NAME, iec60870_interop_slave:port(Slave)),
    ok = iec60870_client_test_cb:activated(),
    _ = iec60870_client_test_cb:interrogated(1),
    ok = iec60870_client:interrogate(?FUNCTION_NAME, 2),
    {interrogation, 2, 20, {error, {rejected, act_con}}} = iec60870_client_test_cb:next().

client_commands(Config) ->
    Slave = active_client(?FUNCTION_NAME, Config),
    Cmd = #{type => c_sc_na_1, coa => 1, ioa => 100, value => true},
    ok = iec60870_client:command(?FUNCTION_NAME, Cmd),
    _ = iec60870_interop_slave:expect(Slave, "CMD 1 100 1 execute ok"),
    ok = iec60870_client:command(?FUNCTION_NAME, Cmd#{mode => select_and_execute,
                                                      value => false}),
    _ = iec60870_interop_slave:expect(Slave, "CMD 1 100 0 select ok"),
    _ = iec60870_interop_slave:expect(Slave, "CMD 1 100 0 execute ok"),
    {error, {rejected, unknown_ioa}} =
        iec60870_client:command(?FUNCTION_NAME, Cmd#{ioa => 999}),
    {error, {select_failed, {rejected, unknown_ioa}}} =
        iec60870_client:command(?FUNCTION_NAME, Cmd#{ioa => 999, mode => select_and_execute}),
    %% a type the slave does not handle
    {error, {rejected, unknown_type_id}} =
        iec60870_client:command(?FUNCTION_NAME, Cmd#{type => c_dc_na_1, value => 2}).

client_system_functions(Config) ->
    Slave = active_client(?FUNCTION_NAME, Config),
    ok = iec60870_client:counter_interrogate(?FUNCTION_NAME, 1),
    _ = iec60870_interop_slave:expect(Slave, "CI 1 5"),
    {points, [{{1, 300}, #{value := 42}}], #{cot := interrogated_counter}} =
        iec60870_client_test_cb:next(),
    {ok, #{type := m_me_nc_1, value := 3.5}} = iec60870_client:read(?FUNCTION_NAME, 1, 200),
    {error, {rejected, unknown_ioa}} = iec60870_client:read(?FUNCTION_NAME, 1, 201),
    ok = iec60870_client:clock_sync(?FUNCTION_NAME, 1),
    _ = iec60870_interop_slave:expect(Slave, "CLOCK 1"),
    ok = iec60870_client:test(?FUNCTION_NAME, 1),
    ok = iec60870_client:set_parameter(?FUNCTION_NAME,
                                       #{type => p_me_nc_1, coa => 1, ioa => 200,
                                         value => 1.5, kind => threshold_value}),
    _ = iec60870_interop_slave:expect(Slave, "PARAM 1 200 1.5").

%% The link of the started client address dies without the slave noticing: it
%% still takes that connection for the active one when STARTDT comes on the other.
client_fails_over(Config) ->
    Slave = start_slave(Config),
    {Active, Standby, Proxies} = redundant_client(?FUNCTION_NAME, Slave),
    #{Active := Proxy} = Proxies,
    ok = iec60870_test_proxy:freeze(Proxy),
    ok = iec60870_interop_slave:spontaneous(Slave, 101, true),
    {down, Active, t1_timeout} = iec60870_client_test_cb:next(),
    {activated, Standby} = iec60870_client_test_cb:next(),
    Calls = client_calls_until({interrogation, 1, 20, ok}),
    [_] = [event || {points, [{{1, 101}, _}], #{cot := spontaneous}} <- Calls].

%% Both links survive a switch there and back, and no event is lost or repeated.
client_switches(Config) ->
    Slave = start_slave(Config),
    {A, B, _} = redundant_client(?FUNCTION_NAME, Slave),
    [begin
         ok = iec60870_client:switch(?FUNCTION_NAME, To),
         {deactivated, From} = iec60870_client_test_cb:next(),
         {activated, To} = iec60870_client_test_cb:next(),
         _ = client_calls_until({interrogation, 1, 20, ok}),
         ok = iec60870_interop_slave:spontaneous(Slave, Ioa, true),
         {points, [{{1, Ioa}, _}], #{cot := spontaneous}} = iec60870_client_test_cb:next()
     end || {From, To, Ioa} <- [{A, B, 101}, {B, A, 102}]],
    [active, connected] =
        lists:sort([S || #{state := S} <- iec60870_client:info(?FUNCTION_NAME)]).

%% Two clients with one address each, as on two nodes. Leadership goes there and
%% back, with an event while nobody has it; the slave closes neither link.
client_hands_over(Config) ->
    Slave = start_slave(Config),
    Port = iec60870_interop_slave:port(Slave),
    Clients = [{?FUNCTION_NAME, ?IP1}, {{?FUNCTION_NAME, other}, ?IP2}],
    [A, B] =
        [begin
             E = #{host => ?IP1, port => Port, local_ip => Ip},
             {ok, _} = iec60870:start_client(
                         Name, #{endpoints => [E], common_addresses => [1],
                                 role => standby,
                                 reconnect => #{min => 60000, max => 60000},
                                 callback => {iec60870_client_test_cb,
                                              {endpoints, self()}}}),
             init = iec60870_client_test_cb:next(),
             {connected, E, _} = iec60870_client_test_cb:next(),
             {Name, E}
         end || {Name, Ip} <- Clients],
    _ = client_leads(A),
    [begin
         ok = iec60870_client:set_role(From, standby),
         {deactivated, FromE} = iec60870_client_test_cb:next(),
         ok = iec60870_interop_slave:spontaneous(Slave, Ioa, true),
         Calls = client_leads(To),
         [_] = [event || {points, [{{1, I}, _}], #{cot := spontaneous}} <- Calls,
                         I =:= Ioa],
         [#{state := connected}] = iec60870_client:info(From)
     end || {{From, FromE}, To, Ioa} <- [{A, B, 101}, {B, A, 102}]],
    ok = iec60870_client_test_cb:quiet().

%%%===================================================================
%%% Helpers
%%%===================================================================

%% A slave, and a client that has interrogated it.
active_client(Name, Config) ->
    Slave = start_slave(Config),
    ok = start_client(Name, iec60870_interop_slave:port(Slave)),
    ok = iec60870_client_test_cb:activated(),
    _ = iec60870_client_test_cb:interrogated(1),
    Slave.

start_client(Name, Port) ->
    {ok, _} = iec60870:start_client(
                Name, #{endpoints => [#{host => {127, 0, 0, 1}, port => Port,
                                        local_ip => ?IP1}],
                        common_addresses => [1],
                        reconnect => #{min => 50, max => 200},
                        callback => {iec60870_client_test_cb, self()}}),
    init = iec60870_client_test_cb:next(),
    ok.

client_leads({Name, Endpoint}) ->
    ok = iec60870_client:set_role(Name, active),
    {activated, Endpoint} = iec60870_client_test_cb:next(),
    client_calls_until({interrogation, 1, 20, ok}).

%% A client with two addresses in the slave's group, each behind a proxy, once it
%% has interrogated: `{Active, Standby, #{Endpoint => Proxy}}'.
redundant_client(Name, Slave) ->
    Proxies = maps:from_list(
                [begin
                     {ok, Proxy} = iec60870_test_proxy:start_link(
                                     #{port => iec60870_interop_slave:port(Slave),
                                       local_ip => Ip}),
                     {#{host => ?IP1, port => iec60870_test_proxy:port(Proxy)}, Proxy}
                 end || Ip <- [?IP1, ?IP2]]),
    {ok, _} = iec60870:start_client(
                Name, #{endpoints => maps:keys(Proxies),
                        common_addresses => [1],
                        %% no attempt to reopen a link within a case
                        reconnect => #{min => 60000, max => 60000},
                        params => #{t1 => 1000, t2 => 300, t3 => 500},
                        callback => {iec60870_client_test_cb, {endpoints, self()}}}),
    Calls = client_calls_until({interrogation, 1, 20, ok}),
    [Active] = [E || {activated, E} <- Calls],
    [Standby] = maps:keys(Proxies) -- [Active],
    case [E || {connected, E, _} <- Calls, E =:= Standby] of
        [_] -> ok;
        [] -> {connected, Standby, _} = iec60870_client_test_cb:next()
    end,
    {Active, Standby, Proxies}.

client_calls_until(Last) ->
    case iec60870_client_test_cb:next() of
        Last -> [];
        Call -> [Call | client_calls_until(Last)]
    end.

start_conn_process(Slave, LocalIp) ->
    iec60870_104_conn:start_link(
      #{owner => self(), host => {127, 0, 0, 1},
        port => iec60870_interop_slave:port(Slave), local_ip => LocalIp}).

open_conn(Slave, LocalIp) ->
    {ok, C} = start_conn_process(Slave, LocalIp),
    {connected, _} = conn_msg(C),
    C.

start_conn(C) ->
    ok = iec60870_104_conn:startdt(C),
    activated = conn_msg(C),
    ok.

stop_conn(C) ->
    ok = iec60870_104_conn:stopdt(C),
    deactivated = conn_msg(C),
    ok.

conn_interrogation(C, Tag) ->
    ok = iec60870_104_conn:send_asdu(
           C, #asdu{type = c_ic_na_1, cot = act, coa = 1,
                    objects = [#object{ioa = 0, value = 20}]}, Tag),
    #asdu{type = c_ic_na_1, cot = act_con, negative = false} = conn_asdu(C),
    #asdu{type = m_sp_na_1, cot = interrogated_station} = conn_asdu(C),
    #asdu{type = m_me_nc_1, cot = interrogated_station} = conn_asdu(C),
    #asdu{type = c_ic_na_1, cot = act_term} = conn_asdu(C),
    receive
        {iec60870, C, {released, Tag}} -> ok
    after 5000 -> ct:fail(not_released)
    end.

conn_asdu(C) ->
    {asdu, Asdu} = conn_msg(C),
    Asdu.

%% The next message of the connection; `released' is awaited separately.
conn_msg(C) ->
    receive
        {iec60870, C, Payload} when element(1, Payload) =/= released -> Payload;
        {iec60870, C, Payload} when is_atom(Payload) -> Payload
    after 5000 -> ct:fail(no_message)
    end.

start_slave(Config) ->
    iec60870_interop_slave:start(?config(driver, Config), [["127.0.0.1", "127.0.0.2"]]).

%% Two links from the two client addresses, the first one started.
active_and_standby(Slave) ->
    A = connect(Slave, ?IP1),
    B = connect(Slave, ?IP2),
    ok = startdt(A),
    _ = iec60870_interop_slave:expect(Slave, "EVENT activated 127.0.0.1"),
    %% a TESTFR reply proves the slave has taken the standby on
    ok = send_frame(B, {u, testfr_act}),
    {u, testfr_con} = recv_frame(B),
    {A, B}.

connect(Slave, LocalIp) ->
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, iec60870_interop_slave:port(Slave),
                              [binary, {ip, LocalIp}, {active, false}], 2000),
    S.

startdt(S) ->
    ok = send_frame(S, {u, startdt_act}),
    {u, startdt_con} = recv_frame(S),
    ok.

send_asdu(S, NS, NR, Type, Object) ->
    Asdu = #asdu{type = Type, cot = act, coa = 1, objects = [Object]},
    send_frame(S, {i, NS, NR, iec60870_asdu:encode(Asdu)}).

send_frame(S, Frame) ->
    gen_tcp:send(S, iec60870_104_apci:encode(Frame)).

%% The next I-frame, which must carry N(S) = `NS'; S-frames are skipped.
recv_asdu(S, NS) ->
    case recv_frame(S) of
        {s, _} ->
            recv_asdu(S, NS);
        {i, NS, _NR, Bin} ->
            {ok, Asdu, <<>>} = iec60870_asdu:decode(Bin),
            Asdu
    end.

recv_frame(S) ->
    {ok, <<16#68, Len>>} = gen_tcp:recv(S, 2, 5000),
    {ok, Body} = gen_tcp:recv(S, Len, 5000),
    {ok, Frame, <<>>} = iec60870_104_apci:decode(<<16#68, Len, Body/binary>>),
    Frame.
