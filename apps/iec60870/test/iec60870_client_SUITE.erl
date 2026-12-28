%%% The client (`iec60870_client') end to end: against this library's own server
%%% behind `iec60870_test_proxy', and against a raw `gen_tcp' station where a
%%% case needs control over every frame.
-module(iec60870_client_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("iec60870/include/iec60870_asdu.hrl").

-export([suite/0, all/0, groups/0, init_per_suite/1, end_per_suite/1,
         init_per_group/2, end_per_group/2,
         init_per_testcase/2, end_per_testcase/2]).

-export([interrogates_when_activated/1, passes_events_on/1, reconnects_after_cut/1,
         keeps_trying/1, frozen_link_noticed/1, group_interrogation/1,
         unknown_station_rejected/1, ctl_crash_keeps_connection/1,
         crash_loop_stops_client/1,
         group_crash_reconnects/1, stop_and_start_again/1, embedded/1,
         bad_config/1, failing_callback/1, info_follows_state/1]).
-export([no_interrogation_wanted/1, interrogate_not_active/1,
         interrogation_times_out/1, data_extends_timeout/1,
         interrogation_interrupted/1, same_station_in_turn/1,
         other_station_not_held_up/1, stale_termination_ignored/1,
         failed_interrogation/1, bad_addresses/1, orig_addr_sent/1,
         end_of_init_reported/1, test_data_marked/1, startdt_unconfirmed/1,
         local_ip_used/1]).
-export([commands/1, command_rejected/1, select_then_execute/1, select_and_execute/1,
         select_then_cancel/1,
         select_refused/1, command_takes_time/1, command_fails/1, counters/1, reads/1,
         sets_clock/1, tests_station/1, parameters/1, parameter_deactivated/1,
         unknown_station_command/1]).
%% `iec60870_server' callbacks for parameter_deactivated/1
-export([init/1, deactivate_parameter/4]).
-export([command_not_active/1, command_times_out/1, command_not_terminated/1,
         command_connection_lost/1, select_unanswered/1, busy_until_answered/1,
         late_answer_ignored/1, bad_request_not_sent/1, held_up_not_sent/1,
         full_outbox_not_sent/1, cancel_select/1, counters_extend_timeout/1,
         read_passed_on/1, stop_during_command/1, called_from_callback/1]).

-import(iec60870_client_test_cb, [next/0, activated/0, interrogated/1, quiet/0]).

-define(IP1, {127, 0, 0, 1}).
-define(IP2, {127, 0, 0, 2}).
-define(PARAMS, #{t1 => 5000, t2 => 2000, t3 => 20000}).
-define(ALL_POINTS, [{{1, 100}, true}, {{1, 101}, false}, {{1, 200}, 3.5}]).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [{group, server}, {group, raw}].

groups() ->
    [{server, [interrogates_when_activated, passes_events_on, reconnects_after_cut,
               keeps_trying, frozen_link_noticed, group_interrogation,
               unknown_station_rejected, ctl_crash_keeps_connection,
               crash_loop_stops_client,
               group_crash_reconnects, stop_and_start_again, embedded, bad_config,
               failing_callback, info_follows_state,
               commands, command_rejected, select_then_execute, select_and_execute,
               select_then_cancel, select_refused, command_takes_time, command_fails, counters, reads,
               sets_clock, tests_station, parameters, parameter_deactivated,
               unknown_station_command]},
     {raw, [no_interrogation_wanted, interrogate_not_active, interrogation_times_out,
            data_extends_timeout, interrogation_interrupted, same_station_in_turn,
            other_station_not_held_up, stale_termination_ignored,
            failed_interrogation, bad_addresses, orig_addr_sent,
            end_of_init_reported, test_data_marked, startdt_unconfirmed,
            local_ip_used,
            command_not_active, command_times_out, command_not_terminated,
            command_connection_lost, select_unanswered, busy_until_answered,
            late_answer_ignored, bad_request_not_sent, held_up_not_sent,
            full_outbox_not_sent, cancel_select, counters_extend_timeout,
            read_passed_on, stop_during_command, called_from_callback]}].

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
            {ok, _} = iec60870:start_server(TC, server_config(TC)),
            {ok, Proxy} = iec60870_test_proxy:start_link(
                            #{port => iec60870_server:listener_port(TC)}),
            true = unlink(Proxy),
            [{name, TC}, {proxy, Proxy}, {port, iec60870_test_proxy:port(Proxy)} | Config];
        raw ->
            {ok, L} = gen_tcp:listen(0, [binary, {ip, ?IP1}, {active, false}]),
            {ok, Port} = inet:port(L),
            [{name, TC}, {listener, L}, {port, Port} | Config]
    end.

end_per_testcase(_TC, Config) ->
    Name = ?config(name, Config),
    ok = iec60870:stop_client(Name),
    case ?config(group, Config) of
        server ->
            ok = iec60870_test_proxy:stop(?config(proxy, Config)),
            ok = iec60870:stop_server(Name);
        raw ->
            _ = gen_tcp:close(?config(listener, Config)),
            ok
    end.

%% `iec60870_client_test_station' has no deactivate_parameter/4, on purpose: see
%% parameters/1.
server_config(parameter_deactivated) ->
    (server_config())#{callback => {?MODULE, self()}};
server_config(_TC) ->
    server_config().

server_config() ->
    #{transport => {tcp, [{ip, ?IP1}, {port, 0}]},
      common_addresses => [1],
      redundancy => #{mode => single},
      data_model =>
          {iec60870_dm_ets,
           #{points => [{{1, 100}, #{type => m_sp_na_1, value => true, group => 1}},
                        {{1, 101}, #{type => m_sp_na_1, value => false}},
                        {{1, 200}, #{type => m_me_nc_1, value => 3.5}},
                        {{1, 900}, #{type => m_it_na_1, value => 11, group => 1}},
                        {{1, 901}, #{type => m_it_na_1, value => 12, group => 2}}]}},
      callback => {iec60870_client_test_station, self()},
      params => ?PARAMS}.

%%%===================================================================
%%% Against our server
%%%===================================================================

interrogates_when_activated(Config) ->
    ok = start(Config),
    ok = activated(),
    ?ALL_POINTS = lists:sort(interrogated(1)).

passes_events_on(Config) ->
    ok = start_and_interrogate(Config),
    Ts = 1_725_000_000_000,
    ok = iec60870_server:update(?config(name, Config), {1, 300},
                                #{type => m_me_tf_1, value => 1.5, ts => Ts,
                                  quality => [not_topical]}),
    {points, [{{1, 300}, #{type := m_me_tf_1, value := 1.5, ts := Ts, ts_flags := [],
                           quality := [not_topical]}}],
     #{cot := spontaneous, test := false}} = next().

%% What changes while there is no connection comes back twice over: from the
%% server's buffer, and with the interrogation.
reconnects_after_cut(Config) ->
    ok = start_and_interrogate(Config),
    ok = iec60870_test_proxy:down(?config(proxy, Config)),
    {down, peer_closed} = next(),
    ok = iec60870_server:update(?config(name, Config), {1, 101},
                                #{type => m_sp_na_1, value => true}),
    ok = iec60870_test_proxy:up(?config(proxy, Config)),
    ok = until_connected(),
    activated = next(),
    Calls = until({interrogation, 1, 20, ok}),
    [spontaneous] = [Cot || {points, [{{1, 101}, #{value := true}}], #{cot := Cot}} <- Calls,
                            Cot =:= spontaneous],
    true = lists:member({{1, 101}, true},
                        [{Addr, V} || {points, Ps, #{cot := interrogated_station}} <- Calls,
                                      {Addr, #{value := V}} <- Ps]).

keeps_trying(Config) ->
    ok = iec60870_test_proxy:down(?config(proxy, Config)),
    ok = start(Config),
    [{down, {connect_failed, econnrefused}} = next() || _ <- [1, 2, 3]],
    ok = iec60870_test_proxy:up(?config(proxy, Config)),
    ok = until_connected(),
    activated = next(),
    ?ALL_POINTS = lists:sort(interrogated(1)).

frozen_link_noticed(Config) ->
    ok = start(Config, #{params => #{t1 => 300, t2 => 100, t3 => 300}}),
    ok = activated(),
    _ = interrogated(1),
    ok = iec60870_test_proxy:freeze(?config(proxy, Config)),
    {down, t1_timeout} = next().

group_interrogation(Config) ->
    ok = start_and_interrogate(Config),
    ok = iec60870_client:interrogate(?config(name, Config), 1, 21),
    {points, [{{1, 100}, #{value := true}}], #{cot := {interrogated_group, 1}}} = next(),
    {interrogation, 1, 21, ok} = next().

unknown_station_rejected(Config) ->
    ok = start_and_interrogate(Config),
    ok = iec60870_client:interrogate(?config(name, Config), 7),
    {interrogation, 7, 20, {error, {rejected, act_con}}} = next().

%% The callback module crashes on this address.
ctl_crash_keeps_connection(Config) ->
    ok = start_and_interrogate(Config),
    [Conn] = connections(Config),
    ok = iec60870_server:update(?config(name, Config), {1, 666},
                                #{type => m_it_na_1, value => 1}),
    init = next(),
    ok = activated(),
    ?ALL_POINTS = lists:sort(interrogated(1)),
    [Conn] = connections(Config).

%% With this point in the interrogation every restart crashes again. Only this
%% client is given up, not the other instances of the library.
crash_loop_stops_client(Config) ->
    Name = ?config(name, Config),
    ok = iec60870_server:update(Name, {1, 666}, #{type => m_sp_na_1, value => true}),
    Instances = whereis(iec60870_instances_sup),
    {ok, Sup} = iec60870:start_client(Name, client_config(Config)),
    Mon = monitor(process, Sup),
    receive {'DOWN', Mon, process, Sup, _} -> ok after 5000 -> ct:fail(still_running) end,
    [] = iec60870:which_clients(),
    Instances = whereis(iec60870_instances_sup),
    [{Name, _}] = iec60870:which_servers(),
    %% it can be started again once the cause is gone
    ok = iec60870_server:remove(Name, [{1, 666}]),
    _ = drop_calls(),
    ok = start_and_interrogate(Config).

group_crash_reconnects(Config) ->
    ok = start_and_interrogate(Config),
    [Conn] = connections(Config),
    Mon = monitor(process, Conn),
    true = exit(iec60870_registry:whereis_name({client_group, ?config(name, Config)}), kill),
    init = next(),
    receive {'DOWN', Mon, process, Conn, _} -> ok after 0 -> ct:fail(old_connection_open) end,
    ok = activated(),
    ?ALL_POINTS = lists:sort(interrogated(1)).

stop_and_start_again(Config) ->
    Name = ?config(name, Config),
    ok = start_and_interrogate(Config),
    [Conn] = connections(Config),
    {error, {already_registered, Name}} = iec60870:start_client(Name, client_config(Config)),
    %% the server of the same name is neither listed nor affected
    [{Name, _}] = iec60870:which_clients(),
    [{Name, _}] = iec60870:which_servers(),
    ok = iec60870:stop_client(Name),
    false = is_process_alive(Conn),
    [] = iec60870:which_clients(),
    [{Name, _}] = iec60870:which_servers(),
    ok = start_and_interrogate(Config).

embedded(Config) ->
    process_flag(trap_exit, true),
    {error, {missing, name}} = iec60870_client:start_link(client_config(Config)),
    ClientConfig = (client_config(Config))#{name => embedded_client},
    {ok, Sup} = iec60870_client:start_link(ClientConfig),
    init = next(),
    ok = activated(),
    _ = interrogated(1),
    [#{state := active}] = iec60870_client:info(Sup),
    ok = iec60870_client:interrogate(Sup, 1),
    ?ALL_POINTS = lists:sort(interrogated(1)),
    ok = iec60870_client:interrogate(embedded_client, 1),
    ?ALL_POINTS = lists:sort(interrogated(1)),
    {error, _} = iec60870_client:start_link(ClientConfig),
    [#{state := active}] = iec60870_client:info(embedded_client),
    true = exit(Sup, shutdown),
    receive {'EXIT', Sup, shutdown} -> ok after 5000 -> ct:fail(not_stopped) end,
    ok = quiet().

bad_config(Config) ->
    {error, {missing, callback}} =
        iec60870:start_client(?config(name, Config),
                              maps:remove(callback, client_config(Config))),
    [] = iec60870:which_clients().

failing_callback(Config) ->
    {error, _} = iec60870:start_client(
                   ?config(name, Config),
                   (client_config(Config))#{callback => {iec60870_client_test_cb, fail}}),
    [] = iec60870:which_clients(),
    ok = start_and_interrogate(Config).

info_follows_state(Config) ->
    Name = ?config(name, Config),
    Port = ?config(port, Config),
    ok = start(Config, #{reconnect => #{min => 60000, max => 60000}}),
    ok = activated(),
    Endpoint = #{host => ?IP1, port => Port},
    [#{endpoint := Endpoint, state := active, peer := {?IP1, Port}}] =
        iec60870_client:info(Name),
    _ = interrogated(1),
    ok = iec60870_test_proxy:cut(?config(proxy, Config)),
    {down, peer_closed} = next(),
    [#{endpoint := Endpoint, state := waiting} = Info] = iec60870_client:info(Name),
    false = is_map_key(peer, Info),
    ok = try iec60870_client:info(nobody) catch error:unknown_client -> ok end.

%% Every type gets there with its value and qualifier.
commands(Config) ->
    ok = start_and_interrogate(Config),
    [begin
         ok = command(Config, #{type => Type, ioa => 1000, value => Value, Key => Q}),
         {execute, #{type := Type, coa := 1, ioa := 1000, value := Value, select := false,
                     qualifier := #{Key := Q}}} = iec60870_client_test_station:next()
     end || {Type, Value, Key, Q} <- [{c_sc_na_1, true, qu, 1}, {c_sc_na_1, false, qu, 0},
                                      {c_dc_na_1, 2, qu, 2}, {c_rc_na_1, 1, qu, 31},
                                      {c_se_na_1, -32768, ql, 0}, {c_se_nb_1, 1234, ql, 127},
                                      {c_se_nc_1, 1.5, ql, 3}]],
    %% not a short float, so the station answers with another number
    ok = command(Config, #{type => c_se_nc_1, ioa => 1000, value => 0.1}).

command_rejected(Config) ->
    ok = start_and_interrogate(Config),
    {error, {rejected, unknown_ioa}} = command(Config, #{ioa => 6001}).

select_then_execute(Config) ->
    ok = start_and_interrogate(Config),
    ok = command(Config, #{mode => select}),
    {select, #{ioa := 1000}} = iec60870_client_test_station:next(),
    ok = iec60870_client_test_station:quiet(),
    ok = command(Config, #{mode => execute}),
    {execute, #{ioa := 1000}} = iec60870_client_test_station:next().

select_and_execute(Config) ->
    ok = start_and_interrogate(Config),
    ok = command(Config, #{mode => select_and_execute}),
    {select, #{ioa := 1000, select := true}} = iec60870_client_test_station:next(),
    {execute, #{ioa := 1000, select := false}} = iec60870_client_test_station:next(),
    ok = iec60870_client_test_station:quiet().

%% The other value would be rejected if the select were still armed.
select_then_cancel(Config) ->
    ok = start_and_interrogate(Config),
    {error, {rejected, deact_con}} = command(Config, #{value => true, mode => cancel}),
    ok = command(Config, #{value => true, mode => select}),
    {select, #{ioa := 1000}} = iec60870_client_test_station:next(),
    ok = command(Config, #{value => true, mode => cancel}),
    ok = iec60870_client_test_station:quiet(),
    ok = command(Config, #{value => false, mode => execute}),
    {execute, #{ioa := 1000, value := false}} = iec60870_client_test_station:next().

select_refused(Config) ->
    ok = start_and_interrogate(Config),
    {error, {select_failed, {rejected, act_con}}} =
        command(Config, #{ioa => 5001, mode => select_and_execute}),
    {select, _} = iec60870_client_test_station:next(),
    ok = command(Config, #{}),
    {execute, #{ioa := 1000}} = iec60870_client_test_station:next().

%% The caller waits for the end, others are served meanwhile.
command_takes_time(Config) ->
    ok = start_and_interrogate(Config),
    Caller = async(fun() -> command(Config, #{ioa => 7001}) end),
    {execute_async, _, Ref} = iec60870_client_test_station:next(),
    ok = command(Config, #{ioa => 1000}),
    {ok, _} = iec60870_client:read(?config(name, Config), 1, 100),
    ok = still_waiting(Caller),
    ok = command_result(Ref, ok),
    ok = result(Caller).

command_fails(Config) ->
    ok = start_and_interrogate(Config),
    Caller = async(fun() -> command(Config, #{ioa => 7001}) end),
    {execute_async, _, Ref} = iec60870_client_test_station:next(),
    ok = command_result(Ref, {error, act_term}),
    {error, failed} = result(Caller).

counters(Config) ->
    Name = ?config(name, Config),
    ok = start_and_interrogate(Config),
    ok = iec60870_client:counter_interrogate(Name, 1),
    %% already there when the call returns
    [{{1, 900}, 11}, {{1, 901}, 12}] = lists:sort(counter_points(interrogated_counter)),
    ok = iec60870_client:counter_interrogate(Name, 1, #{group => 2, freeze => freeze_reset}),
    [{{1, 901}, 12}] = counter_points({interrogated_counter_group, 2}),
    {ok, #{type := m_it_na_1, value := 0}} = iec60870_client:read(Name, 1, 901).

reads(Config) ->
    Name = ?config(name, Config),
    ok = start_and_interrogate(Config),
    {ok, #{type := m_me_nc_1, value := 3.5, quality := []}} =
        iec60870_client:read(Name, 1, 200),
    {error, {rejected, unknown_ioa}} = iec60870_client:read(Name, 1, 4711),
    {error, {rejected, unknown_coa}} = iec60870_client:read(Name, 2, 200).

sets_clock(Config) ->
    Name = ?config(name, Config),
    ok = start_and_interrogate(Config),
    Before = erlang:system_time(millisecond),
    ok = iec60870_client:clock_sync(Name, 1),
    After = erlang:system_time(millisecond),
    {clock_sync, 1, Time} = iec60870_client_test_station:next(),
    Set = iec60870_cp56:to_timestamp(Time),
    true = Before =< Set andalso Set =< After,
    Local = #cp56{year = 26, month = 7, day_of_month = 1, hour = 14, summer_time = true},
    ok = iec60870_client:clock_sync(Name, 1, #{time => Local}),
    {clock_sync, 1, Local} = iec60870_client_test_station:next().

tests_station(Config) ->
    Name = ?config(name, Config),
    ok = start_and_interrogate(Config),
    ok = iec60870_client:test(Name, 1),
    {error, {rejected, act_con}} = iec60870_client:test(Name, 2).

parameters(Config) ->
    Name = ?config(name, Config),
    ok = start_and_interrogate(Config),
    Parameter = #{type => p_me_nc_1, coa => 1, ioa => 200, value => 2.5, kind => high_limit},
    ok = iec60870_client:set_parameter(Name, Parameter),
    {set_parameter, 1, 200, 2.5, #{kind := high_limit, in_operation := true}} =
        iec60870_client_test_station:next(),
    Activation = #{coa => 1, ioa => 200, qualifier => act_deact_persistent_cyclic},
    ok = iec60870_client:activate_parameter(Name, Activation),
    {activate_parameter, 1, 200, act_deact_persistent_cyclic} =
        iec60870_client_test_station:next(),
    %% the station has no deactivate_parameter/4, and must not take it for an
    %% activation
    {error, {rejected, deact_con}} =
        iec60870_client:activate_parameter(Name, Activation#{action => deactivate}),
    ok = iec60870_client_test_station:quiet().

parameter_deactivated(Config) ->
    ok = start_and_interrogate(Config),
    ok = iec60870_client:activate_parameter(
           ?config(name, Config), #{coa => 1, ioa => 200, action => deactivate,
                                    qualifier => act_deact_persistent_cyclic}),
    {deactivate_parameter, 1, 200, act_deact_persistent_cyclic} =
        iec60870_client_test_station:next(),
    ok = iec60870_client_test_station:quiet().

init(Test) -> {ok, Test}.

deactivate_parameter(Coa, Ioa, Qpa, Test) ->
    Test ! {station, {deactivate_parameter, Coa, Ioa, Qpa}},
    {ok, Test}.

unknown_station_command(Config) ->
    ok = start_and_interrogate(Config),
    {error, {rejected, act_con}} = command(Config, #{coa => 7}),
    ok = iec60870_client_test_station:quiet().

%%%===================================================================
%%% Against a raw station
%%%===================================================================

no_interrogation_wanted(Config) ->
    S = start_active(Config, #{on_activated => []}),
    ok = ping(S),
    ok = iec60870_client:interrogate(?config(name, Config), 1, 36),
    {0, #asdu{coa = 1, objects = [#object{ioa = 0, value = 36}]}} = recv_request(S).

interrogate_not_active(Config) ->
    Name = ?config(name, Config),
    ok = start(Config),
    S = accept(Config),
    {u, startdt_act} = recv_frame(S),
    connected = next(),
    ok = iec60870_client:interrogate(Name, 1),
    {interrogation, 1, 20, {error, not_active}} = next(),
    ok = ping(S).

interrogation_times_out(Config) ->
    S = start_active(Config, #{interrogation_timeout => 200}),
    {0, _} = recv_request(S),
    {interrogation, 1, 20, {error, timeout}} = next(),
    %% the connection is not to blame
    ok = ack(S, 1),
    ok = ping(S).

%% Each step comes well within the timeout, all of them together do not. The
%% timers are what is tested here, hence the pauses.
data_extends_timeout(Config) ->
    S = start_active(Config, #{interrogation_timeout => 600}),
    {0, Request} = recv_request(S),
    ok = reply(S, 0, Request, act_con),
    [begin
         timer:sleep(300),
         ok = send_asdu(S, N, 1, point(1, interrogated_station, N)),
         {points, [{{1, N}, _}], _} = next()
     end || N <- [1, 2, 3]],
    ok = reply(S, 4, Request, act_term),
    {interrogation, 1, 20, ok} = next().

interrogation_interrupted(Config) ->
    S = start_active(Config, #{}),
    ok = iec60870_client:interrogate(?config(name, Config), 1, 21),
    {0, Request} = recv_request(S),
    ok = reply(S, 0, Request, act_con),
    ok = gen_tcp:close(S),
    {interrogation, 1, 20, {error, interrupted}} = next(),
    {interrogation, 1, 21, {error, not_active}} = next(),
    {down, _} = next(),
    %% only the one after STARTDT follows on the next connection
    S2 = accept_active(Config),
    {0, #asdu{objects = [#object{value = 20}]}} = recv_request(S2),
    ok = ping(S2).

same_station_in_turn(Config) ->
    S = start_active(Config, #{}),
    ok = iec60870_client:interrogate(?config(name, Config), 1, 21),
    {0, Station} = recv_request(S),
    ok = ping(S),
    ok = reply(S, 0, Station, act_con),
    ok = reply(S, 1, Station, act_term),
    {interrogation, 1, 20, ok} = next(),
    {1, #asdu{objects = [#object{value = 21}]}} = recv_request(S).

other_station_not_held_up(Config) ->
    S = start_active(Config, #{common_addresses => [1, 2]}),
    {0, #asdu{coa = 1}} = recv_request(S),
    {1, #asdu{coa = 2} = Second} = recv_request(S),
    ok = reply(S, 0, Second, act_con),
    ok = reply(S, 1, Second, act_term),
    {interrogation, 2, 20, ok} = next().

stale_termination_ignored(Config) ->
    S = start_active(Config, #{}),
    {0, Request} = recv_request(S),
    ok = reply(S, 0, Request, act_term),
    ok = reply(S, 1, Request, act_con),
    ok = send_asdu(S, 2, 1, point(1, interrogated_station, 5)),
    {points, [{{1, 5}, _}], _} = next(),
    ok = reply(S, 3, Request, act_term),
    {interrogation, 1, 20, ok} = next().

failed_interrogation(Config) ->
    S = start_active(Config, #{}),
    {0, Request} = recv_request(S),
    ok = reply(S, 0, Request, act_con),
    ok = send_asdu(S, 1, 1, Request#asdu{cot = act_term, negative = true}),
    {interrogation, 1, 20, {error, failed}} = next(),
    ok = iec60870_client:interrogate(?config(name, Config), 1),
    {1, Again} = recv_request(S),
    ok = send_asdu(S, 2, 2, Again#asdu{cot = unknown_coa, negative = true}),
    {interrogation, 1, 20, {error, {rejected, unknown_coa}}} = next().

%% With one octet, 300 would otherwise be sent as 44.
bad_addresses(Config) ->
    Name = ?config(name, Config),
    S = start_active(Config, #{on_activated => [], params => #{coa_size => 1}}),
    ok = iec60870_client:interrogate(Name, 300),
    {interrogation, 300, 20, {error, bad_address}} = next(),
    ok = iec60870_client:interrogate(Name, 255),
    {interrogation, 255, 20, {error, bad_address}} = next(),
    ok = ping(S).

orig_addr_sent(Config) ->
    S = start_active(Config, #{params => #{orig_addr => 9}}),
    {0, #asdu{orig_addr = 9}} = recv_request(S).

end_of_init_reported(Config) ->
    S = start_active(Config, #{}),
    {0, _} = recv_request(S),
    ok = send_asdu(S, 0, 1, #asdu{type = m_ei_na_1, cot = initialized, coa = 1,
                                  objects = [#object{ioa = 0, value = 2,
                                                     qualifier = #{local_change => true}}]}),
    {end_of_init, 1, #{cause := 2, local_change := true}} = next(),
    %% no second interrogation because of it
    ok = ping(S).

test_data_marked(Config) ->
    S = start_active(Config, #{}),
    {0, _} = recv_request(S),
    ok = send_asdu(S, 0, 1, (point(1, spontaneous, 5))#asdu{test = true}),
    {points, [{{1, 5}, _}], #{test := true}} = next().

startdt_unconfirmed(Config) ->
    ok = start(Config, #{params => #{t1 => 200, t2 => 100}}),
    S = accept(Config),
    {u, startdt_act} = recv_frame(S),
    connected = next(),
    {down, t1_timeout} = next(),
    _ = accept_active(Config),
    ok.

local_ip_used(Config) ->
    ok = start(Config, #{endpoints => [#{host => ?IP1, port => ?config(port, Config),
                                         local_ip => ?IP2}]}),
    {ok, {?IP2, _}} = inet:peername(accept(Config)).

%% Neither sent now nor after STARTDT is confirmed.
command_not_active(Config) ->
    ok = start(Config, #{on_activated => []}),
    S = accept(Config),
    {u, startdt_act} = recv_frame(S),
    connected = next(),
    {error, not_active} = command(Config, #{}),
    {error, not_active} = iec60870_client:read(?config(name, Config), 1, 1),
    ok = send_frame(S, {u, startdt_con}),
    activated = next(),
    ok = ping(S).

command_times_out(Config) ->
    S = start_silent(Config, #{command_timeout => 200}),
    {error, timeout} = command(Config, #{}),
    {0, #asdu{type = c_sc_na_1}} = recv_asdu(S),
    %% not repeated, and the connection is not to blame
    ok = ack(S, 1),
    ok = ping(S).

command_not_terminated(Config) ->
    S = start_silent(Config, #{command_timeout => 300}),
    Caller = async(fun() -> command(Config, #{}) end),
    {0, Request} = recv_asdu(S),
    ok = reply(S, 0, Request, act_con),
    {error, not_terminated} = result(Caller),
    Caller2 = async(fun() -> command(Config, #{until => confirmed}) end),
    {1, Request} = recv_asdu(S),
    ok = send_asdu(S, 1, 2, Request#asdu{cot = act_con}),
    ok = result(Caller2).

command_connection_lost(Config) ->
    S = start_silent(Config, #{}),
    Execute = async(fun() -> command(Config, #{ioa => 1}) end),
    {0, _} = recv_asdu(S),
    Select = async(fun() -> command(Config, #{ioa => 2, mode => select_and_execute}) end),
    {1, _} = recv_asdu(S),
    ok = gen_tcp:close(S),
    {error, outcome_unknown} = result(Execute),
    {error, {select_failed, outcome_unknown}} = result(Select),
    {down, _} = next(),
    %% nothing of it is sent on the next connection
    ok = ping(accept_active(Config)).

select_unanswered(Config) ->
    S = start_silent(Config, #{command_timeout => 200}),
    {error, {select_failed, timeout}} = command(Config, #{mode => select_and_execute}),
    {0, #asdu{objects = [#object{qualifier = #{select := true}}]} = Request} = recv_asdu(S),
    %% too late: must not lead to the execute
    ok = reply(S, 0, Request, act_con),
    ok = ping(S).

busy_until_answered(Config) ->
    S = start_silent(Config, #{}),
    Caller = async(fun() -> command(Config, #{ioa => 1}) end),
    {0, Request} = recv_asdu(S),
    {error, busy} = command(Config, #{ioa => 1, value => false}),
    Other = async(fun() -> command(Config, #{ioa => 2}) end),
    {1, _} = recv_asdu(S),
    ok = reply(S, 0, Request, act_con),
    ok = reply(S, 1, Request, act_term),
    ok = result(Caller),
    ok = still_waiting(Other),
    Again = async(fun() -> command(Config, #{ioa => 1, value => false}) end),
    {2, _} = recv_asdu(S),
    ok = still_waiting(Again).

late_answer_ignored(Config) ->
    S = start_silent(Config, #{command_timeout => 200}),
    {error, timeout} = command(Config, #{}),
    {0, Old} = recv_asdu(S),
    Caller = async(fun() -> command(Config, #{value => false, timeout => 5000}) end),
    {1, New} = recv_asdu(S),
    ok = reply(S, 0, Old, act_con),
    ok = reply(S, 1, Old, act_term),
    ok = ping(S),
    ok = still_waiting(Caller),
    ok = reply(S, 2, New, act_con),
    ok = reply(S, 3, New, act_term),
    ok = result(Caller).

bad_request_not_sent(Config) ->
    Name = ?config(name, Config),
    S = start_silent(Config, #{params => #{coa_size => 1}}),
    {error, {bad_value, value, 1.0e300}} =
        command(Config, #{type => c_se_nc_1, value => 1.0e300}),
    {error, {bad_value, coa, 300}} = command(Config, #{coa => 300}),
    {error, {unknown_key, colour}} =
        iec60870_client:counter_interrogate(Name, 1, #{colour => red}),
    ok = try iec60870_client:test(nobody, 1) catch error:unknown_client -> ok end,
    ok = ping(S).

%% A callback blocks the client for longer than the caller wants to wait.
held_up_not_sent(Config) ->
    S = start_silent(Config, #{}),
    ok = send_asdu(S, 0, 0, point(1, spontaneous, 667)),
    {held, Pid} = next(),
    Caller = async(fun() -> command(Config, #{timeout => 100}) end),
    %% the time has to pass, which is what is tested
    ok = queued(Pid),
    timer:sleep(150),
    Pid ! go_on,
    {error, not_sent} = result(Caller),
    ok = ping(S).

%% The window takes two, one waits for it, and the outbox has no room for another.
full_outbox_not_sent(Config) ->
    S = start_silent(Config, #{params => #{k => 2, w => 1, max_outbox => 1}}),
    Sent = [begin
                Pid = async(fun() -> command(Config, #{ioa => Ioa}) end),
                {N, _} = recv_asdu(S),
                Pid
            end || {N, Ioa} <- [{0, 1}, {1, 2}]],
    Callers = [async(fun() -> command(Config, #{ioa => Ioa}) end) || Ioa <- [3, 4]],
    Refused = receive {Pid, Result} -> {error, not_sent} = Result, Pid
              after 5000 -> ct:fail(no_result) end,
    [Waiting] = Callers -- [Refused],
    [ok = still_waiting(Pid) || Pid <- [Waiting | Sent]],
    ok = ack(S, 1),
    {2, #asdu{objects = [#object{ioa = Ioa}]}} = recv_asdu(S),
    Waiting = lists:nth(Ioa - 2, Callers).

cancel_select(Config) ->
    S = start_silent(Config, #{}),
    Caller = async(fun() -> command(Config, #{mode => cancel}) end),
    {0, #asdu{cot = deact, objects = [#object{qualifier = #{select := true}}]} = Request} =
        recv_asdu(S),
    ok = reply(S, 0, Request, deact_con),
    ok = result(Caller).

%% As in data_extends_timeout/1.
counters_extend_timeout(Config) ->
    S = start_silent(Config, #{command_timeout => 600}),
    Caller = async(fun() -> iec60870_client:counter_interrogate(?config(name, Config), 1) end),
    {0, Request} = recv_asdu(S),
    ok = reply(S, 0, Request, act_con),
    [begin
         timer:sleep(300),
         ok = send_asdu(S, N, 1, #asdu{type = m_it_na_1, cot = interrogated_counter, coa = 1,
                                       objects = [iec60870_asdu:integrated_total(N, N)]}),
         {points, [{{1, N}, _}], _} = next()
     end || N <- [1, 2, 3]],
    ok = reply(S, 4, Request, act_term),
    ok = result(Caller).

read_passed_on(Config) ->
    S = start_silent(Config, #{}),
    Caller = async(fun() -> iec60870_client:read(?config(name, Config), 1, 5) end),
    {0, #asdu{type = c_rd_na_1, cot = request}} = recv_asdu(S),
    %% an event of the same point is not the answer
    ok = send_asdu(S, 0, 1, point(1, spontaneous, 5)),
    {points, [{{1, 5}, _}], #{cot := spontaneous}} = next(),
    ok = still_waiting(Caller),
    ok = send_asdu(S, 1, 1, point(1, request, 5)),
    {ok, #{type := m_sp_na_1, value := true} = Point} = result(Caller),
    {points, [{{1, 5}, Point}], #{cot := request}} = next().

stop_during_command(Config) ->
    S = start_silent(Config, #{}),
    Caller = async(fun() -> command(Config, #{}) end),
    {0, _} = recv_asdu(S),
    ok = iec60870:stop_client(?config(name, Config)),
    {error, outcome_unknown} = result(Caller).

%% It could never be answered, so it must fail at once and not block for good.
called_from_callback(Config) ->
    S = start_silent(Config, #{}),
    ok = send_asdu(S, 0, 0, point(1, spontaneous, 668)),
    {called, {exit, calling_self}} = next(),
    ok = ping(S).

%%%===================================================================
%%% Helpers
%%%===================================================================

client_config(Config) ->
    #{endpoints => [#{host => ?IP1, port => ?config(port, Config)}],
      common_addresses => [1],
      reconnect => #{min => 50, max => 200},
      params => ?PARAMS,
      callback => {iec60870_client_test_cb, self()}}.

%% A single command on address 1000, except for what is given.
command(Config, Overrides) ->
    iec60870_client:command(?config(name, Config),
                            maps:merge(#{type => c_sc_na_1, coa => 1, ioa => 1000,
                                         value => true}, Overrides)).

%% The server binds the reference only after the callback has returned it.
command_result(Ref, Result) ->
    case iec60870_registry:command_owner(Ref) of
        undefined -> erlang:yield(), command_result(Ref, Result);
        _ -> iec60870_server:command_result(Ref, Result)
    end.

counter_points(Cot) ->
    receive
        {cb, {points, Points, #{cot := Cot}}} ->
            [{Addr, V} || {Addr, #{value := V}} <- Points] ++ counter_points(Cot)
    after 0 -> []
    end.

%% Run a blocking call in another process.
async(Fun) ->
    Test = self(),
    spawn_link(fun() -> Test ! {self(), Fun()} end).

result(Pid) ->
    receive {Pid, Result} -> Result after 5000 -> ct:fail(no_result) end.

still_waiting(Pid) ->
    receive {Pid, Result} -> ct:fail({unexpected, Result}) after 0 -> ok end.

%% Until the blocked client has the request in its mailbox.
queued(Pid) ->
    case process_info(Pid, message_queue_len) of
        {message_queue_len, 0} -> erlang:yield(), queued(Pid);
        _ -> ok
    end.

start(Config) -> start(Config, #{}).

start(Config, Overrides) ->
    {ok, _} = iec60870:start_client(?config(name, Config),
                                    maps:merge(client_config(Config), Overrides)),
    init = next(),
    ok.

start_and_interrogate(Config) ->
    ok = start(Config),
    ok = activated(),
    _ = interrogated(1),
    ok.

connections(Config) ->
    Sup = iec60870_registry:whereis_name({client_conn_sup, ?config(name, Config)}),
    [Pid || {_, Pid, _, _} <- supervisor:which_children(Sup)].

drop_calls() ->
    receive {cb, _} -> drop_calls() after 0 -> ok end.

%% Attempts may fail before the way is free.
until_connected() ->
    case next() of
        connected -> ok;
        {down, _} -> until_connected()
    end.

until(Last) ->
    case next() of
        Last -> [];
        Call -> [Call | until(Last)]
    end.

%% Start the client and confirm its STARTDT.
start_active(Config, Overrides) ->
    ok = start(Config, Overrides),
    accept_active(Config).

%% As start_active/2, without the interrogation.
start_silent(Config, Overrides) ->
    start_active(Config, Overrides#{on_activated => []}).

accept_active(Config) ->
    S = accept(Config),
    {u, startdt_act} = recv_frame(S),
    ok = send_frame(S, {u, startdt_con}),
    ok = activated(),
    S.

accept(Config) ->
    {ok, S} = gen_tcp:accept(?config(listener, Config), 5000),
    S.

%% Everything before is processed, and nothing else was sent.
ping(S) ->
    ok = send_frame(S, {u, testfr_act}),
    {u, testfr_con} = recv_frame(S),
    ok.

ack(S, NR) ->
    send_frame(S, {s, NR}).

point(Coa, Cot, Ioa) ->
    #asdu{type = m_sp_na_1, cot = Cot, coa = Coa,
          objects = [#object{ioa = Ioa, value = true}]}.

reply(S, NS, Request, Cot) ->
    send_asdu(S, NS, 1, Request#asdu{cot = Cot}).

send_asdu(S, NS, NR, Asdu) ->
    send_frame(S, {i, NS, NR, iec60870_asdu:encode(Asdu)}).

%% `{N(S), Asdu}' of the next frame, an interrogation command.
recv_request(S) ->
    {NS, #asdu{type = c_ic_na_1, cot = act} = Asdu} = recv_asdu(S),
    {NS, Asdu}.

%% `{N(S), Asdu}' of the next I-frame.
recv_asdu(S) ->
    case recv_frame(S) of
        {s, _} ->
            recv_asdu(S);
        {i, NS, _NR, Bin} ->
            {ok, Asdu, <<>>} = iec60870_asdu:decode(Bin),
            {NS, Asdu}
    end.

send_frame(S, Frame) ->
    gen_tcp:send(S, iec60870_104_apci:encode(Frame)).

recv_frame(S) ->
    {ok, <<16#68, Len>>} = gen_tcp:recv(S, 2, 5000),
    {ok, Body} = gen_tcp:recv(S, Len, 5000),
    {ok, Frame, <<>>} = iec60870_104_apci:decode(<<16#68, Len, Body/binary>>),
    Frame.
