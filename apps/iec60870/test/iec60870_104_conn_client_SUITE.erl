%%% `iec60870_104_conn' in the controlling role, driven over a real socket: the
%%% suite plays the controlled station with a raw `gen_tcp' listener.
-module(iec60870_104_conn_client_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("iec60870/include/iec60870_asdu.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).

-export([connects_from_local_ip/1, connect_refused/1, bad_option_reported/1,
         t0_aborts_connect/1, stop_while_connecting/1, owner_down_while_connecting/1,
         bad_params_rejected/1,
         startdt_activates/1, startdt_while_connecting/1, startdt_unconfirmed_closes/1,
         unasked_confirmations_ignored/1, peer_start_stop_ignored/1,
         asdus_follow_startdt_con/1, iframe_before_startdt_con_closes/1,
         stopdt_deactivates/1, stopdt_acks_first/1, asdu_during_stopdt_acked/1,
         stopdt_unconfirmed_closes/1, late_ack_after_stopdt_con/1,
         iframe_after_stopdt_con_closes/1, start_stop_start_in_order/1,
         not_sent_unless_active/1, not_sent_while_stopping/1,
         not_sent_when_stopped_or_closed/1, not_sent_on_overflow/1,
         released_after_ack/1, standby_answers_testfr/1,
         silent_standby_closed/1, silent_standby_closed_t3_below_t1/1]).

%% `ranch_transport' callbacks of a transport whose connect never returns
-export([messages/0, connect/3]).

-define(IP1, {127, 0, 0, 1}).
-define(IP2, {127, 0, 0, 2}).

%% t1 is short only where a case waits for it to expire.
-define(PARAMS, #{t1 => 5000, t2 => 2000, t3 => 20000, k => 3, w => 2}).

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [connects_from_local_ip, connect_refused, bad_option_reported,
     t0_aborts_connect, stop_while_connecting, owner_down_while_connecting,
     bad_params_rejected,
     startdt_activates, startdt_while_connecting, startdt_unconfirmed_closes,
     unasked_confirmations_ignored, peer_start_stop_ignored,
     asdus_follow_startdt_con, iframe_before_startdt_con_closes,
     stopdt_deactivates, stopdt_acks_first, asdu_during_stopdt_acked,
     stopdt_unconfirmed_closes, late_ack_after_stopdt_con,
     iframe_after_stopdt_con_closes, start_stop_start_in_order,
     not_sent_unless_active, not_sent_while_stopping,
     not_sent_when_stopped_or_closed, not_sent_on_overflow,
     released_after_ack, standby_answers_testfr,
     silent_standby_closed, silent_standby_closed_t3_below_t1].

init_per_testcase(_TC, Config) ->
    {ok, L} = gen_tcp:listen(0, [binary, {ip, ?IP1}, {active, false}]),
    {ok, Port} = inet:port(L),
    [{listener, L}, {port, Port} | Config].

end_per_testcase(_TC, Config) ->
    _ = gen_tcp:close(?config(listener, Config)),
    ok.

%%%===================================================================
%%% Opening the connection
%%%===================================================================

connects_from_local_ip(Config) ->
    Port = ?config(port, Config),
    {ok, C} = start(Config, #{local_ip => ?IP2}),
    S = accept(Config),
    {ok, {?IP2, _}} = inet:peername(S),
    {connected, {?IP1, Port}} = msg(C),
    #{state := connected, peer := {?IP1, Port}} = iec60870_104_conn:info(C).

connect_refused(Config) ->
    ok = gen_tcp:close(?config(listener, Config)),
    {ok, C} = start(Config, #{}),
    {closed, {connect_failed, econnrefused}} = msg(C).

bad_option_reported(Config) ->
    {ok, C} = start(Config, #{transport_opts => [{no_such_option, 1}]}),
    {closed, {connect_failed, _}} = msg(C).

t0_aborts_connect(Config) ->
    {C, Connector} = start_stuck(Config, self(), #{t0 => 100}),
    #{state := connecting} = iec60870_104_conn:info(C),
    {closed, t0_timeout} = msg(C),
    ok = expect_down(Connector),
    ok = expect_down(C).

stop_while_connecting(Config) ->
    {C, Connector} = start_stuck(Config, self(), #{}),
    ok = iec60870_104_conn:stop(C),
    ok = expect_down(Connector),
    ok = expect_down(C).

owner_down_while_connecting(Config) ->
    Owner = spawn(fun() -> receive stop -> ok end end),
    {C, Connector} = start_stuck(Config, Owner, #{}),
    Owner ! stop,
    ok = expect_down(Connector),
    ok = expect_down(C).

bad_params_rejected(Config) ->
    process_flag(trap_exit, true),
    {error, {bad_param, {timers, _}}} = start(Config, #{params => #{t0 => 0}}).

%%%===================================================================
%%% STARTDT
%%%===================================================================

startdt_activates(Config) ->
    {C, S} = open(Config),
    ok = iec60870_104_conn:startdt(C),
    {u, startdt_act} = recv_frame(S),
    #{state := connected} = iec60870_104_conn:info(C),
    ok = send_frame(S, {u, startdt_con}),
    activated = msg(C),
    #{state := active} = iec60870_104_conn:info(C).

startdt_while_connecting(Config) ->
    {ok, C} = start(Config, #{}),
    ok = iec60870_104_conn:startdt(C),
    S = accept(Config),
    {u, startdt_act} = recv_frame(S).

startdt_unconfirmed_closes(Config) ->
    {C, S} = open(Config, #{t1 => 200, t2 => 100}),
    ok = iec60870_104_conn:startdt(C),
    {u, startdt_act} = recv_frame(S),
    {closed, t1_timeout} = msg(C),
    {error, closed} = gen_tcp:recv(S, 0, 1000).

unasked_confirmations_ignored(Config) ->
    {C, S} = open(Config),
    ok = send_frame(S, {u, startdt_con}),
    ok = ping(S),
    #{state := connected} = iec60870_104_conn:info(C),
    ok = activate(C, S),
    ok = send_frame(S, {u, stopdt_con}),
    ok = ping(S),
    #{state := active} = iec60870_104_conn:info(C).

peer_start_stop_ignored(Config) ->
    {C, S} = open(Config),
    ok = send_frame(S, {u, startdt_act}),
    %% the next frame is the TESTFR_CON, not a STARTDT_CON
    ok = ping(S),
    #{state := connected} = iec60870_104_conn:info(C),
    ok = activate(C, S),
    ok = send_frame(S, {u, stopdt_act}),
    ok = ping(S),
    #{state := active} = iec60870_104_conn:info(C).

%% The confirmation and the first I-frames in one TCP segment.
asdus_follow_startdt_con(Config) ->
    {C, S} = open(Config),
    ok = iec60870_104_conn:startdt(C),
    {u, startdt_act} = recv_frame(S),
    ok = send_frames(S, [{u, startdt_con}, event(0, 0, 1), event(1, 0, 2)]),
    activated = msg(C),
    {asdu, #asdu{objects = [#object{ioa = 1}]}} = msg(C),
    {asdu, #asdu{objects = [#object{ioa = 2}]}} = msg(C),
    {s, 2} = recv_frame(S).

iframe_before_startdt_con_closes(Config) ->
    {C, S} = open(Config),
    ok = iec60870_104_conn:startdt(C),
    {u, startdt_act} = recv_frame(S),
    ok = send_frame(S, event(0, 0, 1)),
    {closed, {protocol_error, i_frame_while_stopped}} = msg(C).

%%%===================================================================
%%% STOPDT
%%%===================================================================

stopdt_deactivates(Config) ->
    {C, S} = open_active(Config),
    ok = iec60870_104_conn:stopdt(C),
    {u, stopdt_act} = recv_frame(S),
    #{state := active} = iec60870_104_conn:info(C),
    ok = send_frame(S, {u, stopdt_con}),
    deactivated = msg(C),
    ok = ping(S).

%% One unacknowledged I-frame, less than w: the S-frame does not wait for t2.
stopdt_acks_first(Config) ->
    {C, S} = open_active(Config),
    ok = send_frame(S, event(0, 0, 1)),
    {asdu, _} = msg(C),
    ok = iec60870_104_conn:stopdt(C),
    {s, 1} = recv_frame(S),
    {u, stopdt_act} = recv_frame(S).

asdu_during_stopdt_acked(Config) ->
    {C, S} = open_active(Config),
    ok = iec60870_104_conn:stopdt(C),
    {u, stopdt_act} = recv_frame(S),
    ok = send_frame(S, event(0, 0, 1)),
    {asdu, #asdu{}} = msg(C),
    {s, 1} = recv_frame(S, 1000),
    ok = send_frame(S, {u, stopdt_con}),
    deactivated = msg(C).

stopdt_unconfirmed_closes(Config) ->
    {C, S} = open_active(Config, #{t1 => 200, t2 => 100}),
    ok = iec60870_104_conn:stopdt(C),
    {u, stopdt_act} = recv_frame(S),
    {closed, t1_timeout} = msg(C).

late_ack_after_stopdt_con(Config) ->
    {C, S} = open_active(Config),
    ok = iec60870_104_conn:send_asdu(C, command(1), 1),
    ok = iec60870_104_conn:stopdt(C),
    {i, 0, 0, _} = recv_frame(S),
    {u, stopdt_act} = recv_frame(S),
    ok = send_frames(S, [{u, stopdt_con}, {s, 1}]),
    deactivated = msg(C),
    {released, 1} = msg(C).

iframe_after_stopdt_con_closes(Config) ->
    {C, S} = open_active(Config),
    ok = iec60870_104_conn:stopdt(C),
    {u, stopdt_act} = recv_frame(S),
    ok = send_frames(S, [{u, stopdt_con}, event(0, 0, 1)]),
    deactivated = msg(C),
    {closed, {protocol_error, i_frame_while_stopped}} = msg(C).

%% Requests made while a confirmation is outstanding are not lost or merged.
start_stop_start_in_order(Config) ->
    {C, S} = open(Config),
    ok = iec60870_104_conn:startdt(C),
    ok = iec60870_104_conn:stopdt(C),
    ok = iec60870_104_conn:startdt(C),
    {u, startdt_act} = recv_frame(S),
    ok = ping(S),
    ok = send_frame(S, {u, startdt_con}),
    activated = msg(C),
    {u, stopdt_act} = recv_frame(S),
    ok = ping(S),
    ok = send_frame(S, {u, stopdt_con}),
    deactivated = msg(C),
    {u, startdt_act} = recv_frame(S),
    ok = send_frame(S, {u, startdt_con}),
    activated = msg(C).

%%%===================================================================
%%% Sending: nothing is kept for a later activation
%%%===================================================================

not_sent_unless_active(Config) ->
    {C, S} = open(Config),
    ok = iec60870_104_conn:send_asdu(C, command(1), 1),
    {not_sent, 1} = msg(C),
    ok = iec60870_104_conn:startdt(C),
    ok = iec60870_104_conn:send_asdu(C, command(2)),
    {not_sent, undefined} = msg(C),
    {u, startdt_act} = recv_frame(S),
    ok = send_frame(S, {u, startdt_con}),
    activated = msg(C),
    ok = ping(S).

not_sent_while_stopping(Config) ->
    {C, S} = open_active(Config),
    ok = iec60870_104_conn:stopdt(C),
    ok = iec60870_104_conn:send_asdu(C, command(1), 1),
    {not_sent, 1} = msg(C),
    {u, stopdt_act} = recv_frame(S),
    ok = ping(S).

%% k = 3, so the fourth and fifth wait for the window.
not_sent_when_stopped_or_closed(Config) ->
    {C, S} = open_active(Config),
    ok = send_commands(C, 5),
    ok = iec60870_104_conn:stopdt(C),
    {not_sent, 4} = msg(C),
    {not_sent, 5} = msg(C),
    {C2, S2} = open_active(Config),
    ok = send_commands(C2, 4),
    [{i, N, 0, _} = recv_frame(S2) || N <- [0, 1, 2]],
    ok = gen_tcp:close(S2),
    {not_sent, 4} = msg(C2),
    {closed, _} = msg(C2),
    [{i, N, 0, _} = recv_frame(S) || N <- [0, 1, 2]],
    {u, stopdt_act} = recv_frame(S).

%% The newest is refused; the older ones keep their place.
not_sent_on_overflow(Config) ->
    {C, S} = open_active(Config, #{max_outbox => 1}),
    ok = send_commands(C, 5),
    {not_sent, 5} = msg(C),
    [{i, N, 0, _} = recv_frame(S) || N <- [0, 1, 2]],
    ok = send_frame(S, {s, 3}),
    {i, 3, 0, Bin} = recv_frame(S),
    {ok, #asdu{objects = [#object{ioa = 4}]}, <<>>} = iec60870_asdu:decode(Bin).

released_after_ack(Config) ->
    {C, S} = open_active(Config),
    ok = send_commands(C, 2),
    ok = send_frame(S, {s, 2}),
    {released, 2} = msg(C).

%%%===================================================================
%%% Supervision of a standby link
%%%===================================================================

standby_answers_testfr(Config) ->
    {_C, S} = open(Config),
    ok = ping(S).

silent_standby_closed(Config) ->
    {C, S} = open(Config, #{t1 => 200, t2 => 100, t3 => 300}),
    {u, testfr_act} = recv_frame(S),
    {closed, t1_timeout} = msg(C).

%% A second TESTFR_ACT must not restart t1.
silent_standby_closed_t3_below_t1(Config) ->
    {C, S} = open(Config, #{t1 => 400, t2 => 100, t3 => 150}),
    {u, testfr_act} = recv_frame(S),
    {closed, t1_timeout} = msg(C),
    {error, closed} = gen_tcp:recv(S, 0, 1000).

%%%===================================================================
%%% Transport whose connect never returns
%%%===================================================================

messages() ->
    {tcp, tcp_closed, tcp_error}.

connect(_Host, _Port, Opts) ->
    proplists:get_value(report_to, Opts) ! {connector, self()},
    receive after infinity -> ok end.

start_stuck(Config, Owner, Params) ->
    {ok, C} = start(Config, #{owner => Owner, params => Params, transport => ?MODULE,
                              transport_opts => [{report_to, self()}]}),
    receive
        {connector, Connector} -> {C, Connector}
    after 5000 -> ct:fail(no_connector)
    end.

%%%===================================================================
%%% Helpers
%%%===================================================================

start(Config, Opts) ->
    Defaults = #{owner => self(), host => ?IP1, port => ?config(port, Config),
                 params => ?PARAMS},
    iec60870_104_conn:start_link(maps:merge(Defaults, Opts)).

accept(Config) ->
    {ok, S} = gen_tcp:accept(?config(listener, Config), 5000),
    S.

open(Config) -> open(Config, #{}).

open(Config, Params) ->
    {ok, C} = start(Config, #{params => maps:merge(?PARAMS, Params)}),
    S = accept(Config),
    {connected, _} = msg(C),
    {C, S}.

open_active(Config) -> open_active(Config, #{}).

open_active(Config, Params) ->
    {C, S} = open(Config, Params),
    ok = activate(C, S),
    {C, S}.

activate(C, S) ->
    ok = iec60870_104_conn:startdt(C),
    {u, startdt_act} = recv_frame(S),
    ok = send_frame(S, {u, startdt_con}),
    activated = msg(C),
    ok.

%% The next message of the connection, whatever it is.
msg(C) ->
    receive
        {iec60870, C, Payload} -> Payload
    after 5000 -> ct:fail(no_message)
    end.

expect_down(Pid) ->
    Mon = monitor(process, Pid),
    receive
        {'DOWN', Mon, process, Pid, _} -> ok
    after 5000 -> ct:fail({still_alive, Pid})
    end.

%% Everything sent before is processed, and nothing else was answered.
ping(S) ->
    ok = send_frame(S, {u, testfr_act}),
    {u, testfr_con} = recv_frame(S),
    ok.

send_commands(C, N) ->
    lists:foreach(fun(I) -> ok = iec60870_104_conn:send_asdu(C, command(I), I) end,
                  lists:seq(1, N)).

send_frame(S, Frame) ->
    send_frames(S, [Frame]).

send_frames(S, Frames) ->
    gen_tcp:send(S, [iec60870_104_apci:encode(F) || F <- Frames]).

recv_frame(S) -> recv_frame(S, 5000).

recv_frame(S, Timeout) ->
    {ok, <<16#68, Len>>} = gen_tcp:recv(S, 2, Timeout),
    {ok, Body} = gen_tcp:recv(S, Len, Timeout),
    {ok, Frame, <<>>} = iec60870_104_apci:decode(<<16#68, Len, Body/binary>>),
    Frame.

event(NS, NR, Ioa) ->
    {i, NS, NR, iec60870_asdu:encode(
                  #asdu{type = m_sp_na_1, cot = spontaneous, coa = 1,
                        objects = [#object{ioa = Ioa, value = true, quality = []}]})}.

command(Ioa) ->
    #asdu{type = c_sc_na_1, cot = act, coa = 1,
          objects = [#object{ioa = Ioa, value = true,
                             qualifier = #{select => false, qu => 0}}]}.
