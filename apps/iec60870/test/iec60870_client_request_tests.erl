%%% Unit tests for the client's requests (docs/DESIGN.md section 14).
-module(iec60870_client_request_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("iec60870/include/iec60870_asdu.hrl").

-define(NOW, 1_725_000_000_123).
-define(M, iec60870_client_request).

%%%===================================================================
%%% What is sent
%%%===================================================================

%% type, VSQ, COT, originator, common address (2), object address (3), object
encoded_test_() ->
    [{lists:flatten(io_lib:format("~p", [{Function, Spec}])),
      ?_assertEqual(Expected, sent(Function, Spec))}
     || {Function, Spec, Expected} <-
            [{command, single(), <<45, 1, 6, 9, 1, 0, 100, 0, 0, 16#01>>},
             {command, (single())#{mode => select}, <<45, 1, 6, 9, 1, 0, 100, 0, 0, 16#81>>},
             {command, (single())#{mode => cancel}, <<45, 1, 8, 9, 1, 0, 100, 0, 0, 16#81>>},
             {command, (single())#{qu => 3, value => false},
              <<45, 1, 6, 9, 1, 0, 100, 0, 0, 16#0C>>},
             {command, (single())#{type => c_dc_na_1, value => 2},
              <<46, 1, 6, 9, 1, 0, 100, 0, 0, 16#02>>},
             {command, (single())#{type => c_rc_na_1, value => 1},
              <<47, 1, 6, 9, 1, 0, 100, 0, 0, 16#01>>},
             {command, (single())#{type => c_se_na_1, value => -2, ql => 5},
              <<48, 1, 6, 9, 1, 0, 100, 0, 0, 16#FE, 16#FF, 5>>},
             {command, (single())#{type => c_se_nb_1, value => 258},
              <<49, 1, 6, 9, 1, 0, 100, 0, 0, 2, 1, 0>>},
             {command, (single())#{type => c_se_nc_1, value => 1.5, mode => select},
              <<50, 1, 6, 9, 1, 0, 100, 0, 0, 0, 0, 16#C0, 16#3F, 16#80>>},
             {counter_interrogation, #{coa => 1}, <<101, 1, 6, 9, 1, 0, 0, 0, 0, 5>>},
             {counter_interrogation, #{coa => 1, group => 2, freeze => freeze_reset},
              <<101, 1, 6, 9, 1, 0, 0, 0, 0, 16#82>>},
             {read, #{coa => 1, ioa => 200}, <<102, 1, 5, 9, 1, 0, 200, 0, 0>>},
             {clock_sync, #{coa => 1},
              <<103, 1, 6, 9, 1, 0, 0, 0, 0, (time_tag(?NOW))/binary>>},
             {clock_sync, #{coa => 1, time => ?NOW + 60000},
              <<103, 1, 6, 9, 1, 0, 0, 0, 0, (time_tag(?NOW + 60000))/binary>>},
             {test, #{coa => 1},
              <<107, 1, 6, 9, 1, 0, 0, 0, 0, 7, 0, (time_tag(?NOW))/binary>>},
             {set_parameter, #{type => p_me_nb_1, coa => 1, ioa => 100, value => 1,
                               kind => low_limit},
              <<111, 1, 6, 9, 1, 0, 100, 0, 0, 1, 0, 3>>},
             {set_parameter, #{type => p_me_nb_1, coa => 1, ioa => 100, value => 1, kind => 4,
                               in_operation => false, local_change => true},
              <<111, 1, 6, 9, 1, 0, 100, 0, 0, 1, 0, 16#C4>>},
             {activate_parameter, #{coa => 1, ioa => 100,
                                    qualifier => act_deact_persistent_cyclic},
              <<113, 1, 6, 9, 1, 0, 100, 0, 0, 2>>},
             {activate_parameter, #{coa => 1, ioa => 100, action => deactivate,
                                    qualifier => act_deact_parameter},
              <<113, 1, 8, 9, 1, 0, 100, 0, 0, 1>>}]].

clock_sync_with_record_test() ->
    Time = #cp56{year = 24, month = 7, hour = 14, summer_time = true},
    #asdu{objects = [#object{timestamp = Time}]} =
        ?M:asdu(new(clock_sync, #{coa => 1, time => Time})).

%% Nothing the encoder cannot take may get to the connection.
refused_test_() ->
    P = #{type => p_me_nc_1, coa => 1, ioa => 1, value => 1.0, kind => low_limit},
    A = #{coa => 1, ioa => 1, qualifier => act_deact_parameter},
    [{lists:flatten(io_lib:format("~p", [{Function, Spec}])),
      ?_assertEqual({error, Reason}, ?M:new(Function, Spec, env()))}
     || {Function, Spec, Reason} <-
            [{command, maps:remove(coa, single()), {missing, coa}},
             {command, maps:remove(value, single()), {missing, value}},
             {command, (single())#{vlaue => 1}, {unknown_key, vlaue}},
             {command, (single())#{ql => 1}, {unknown_key, ql}},
             {command, (single())#{type => c_se_nb_1, value => 1, qu => 1}, {unknown_key, qu}},
             {command, (single())#{until => done}, {bad_value, until, done}},
             {counter_interrogation, #{coa => 1, group => 5}, {bad_value, group, 5}},
             {counter_interrogation, #{coa => 1, freeze => true}, {bad_value, freeze, true}},
             {read, #{coa => 1, ioa => -1}, {bad_value, ioa, -1}},
             {clock_sync, #{coa => 65535}, {bad_value, coa, 65535}},
             {clock_sync, #{coa => 1, time => 0}, {bad_value, time, 0}},
             {clock_sync, #{coa => 1, time => now}, {bad_value, time, now}},
             {clock_sync, #{coa => 1, time => #cp56{hour = 24}},
              {bad_value, time, #cp56{hour = 24}}},
             {set_parameter, P#{type => c_sc_na_1}, {bad_value, type, c_sc_na_1}},
             {set_parameter, P#{kind => 64}, {bad_value, kind, 64}},
             {set_parameter, P#{value => infinity}, {bad_value, value, infinity}},
             {set_parameter, P#{in_operation => 1}, {bad_value, in_operation, 1}},
             {activate_parameter, A#{qualifier => 128}, {bad_value, qualifier, 128}},
             {activate_parameter, A#{action => stop}, {bad_value, action, stop}}]
            ++ [{command, (single())#{Key => Value}, {bad_value, Key, Value}}
                || {Key, Value} <- [{type, m_sp_na_1}, {coa, 65535}, {coa, "1"},
                                    {ioa, 16#1000000}, {value, 1}, {mode, sbo},
                                    {qu, 32}, {timeout, 0}]]
            ++ [{command, (single())#{type => Type, value => Value}, {bad_value, value, Value}}
                || {Type, Value} <- [{c_dc_na_1, 0}, {c_dc_na_1, 3}, {c_dc_na_1, true},
                                     {c_rc_na_1, 0}, {c_rc_na_1, 3},
                                     {c_se_na_1, 32768}, {c_se_nb_1, 1.5},
                                     {c_se_nc_1, nan}, {c_se_nc_1, 1.0e300},
                                     {c_se_nc_1, -1.0e39}, {c_se_nc_1, 1 bsl 2000}]]].

%% With narrow fields the address would otherwise be cut off.
narrow_fields_test() ->
    Env = (env())#{params := #{coa_size => 1, ioa_size => 1}},
    ?assertEqual({error, {bad_value, coa, 255}},
                 ?M:new(command, (single())#{coa => 255}, Env)),
    ?assertEqual({error, {bad_value, ioa, 256}},
                 ?M:new(command, (single())#{ioa => 256}, Env)).

timeout_test() ->
    ?assertEqual(1000, ?M:timeout(new(command, single()))),
    ?assertEqual(5, ?M:timeout(new(command, (single())#{timeout => 5}))).

%%%===================================================================
%%% What is answered
%%%===================================================================

execute_test() ->
    R = new(command, single()),
    %% belongs to an earlier one
    ?assertEqual(nomatch, answer(R, act_term, false)),
    ?assertEqual(nomatch, answer(R, act_term, true)),
    ?assertEqual({done, {error, {rejected, act_con}}}, answer(R, act_con, true)),
    ?assertEqual({done, {error, {rejected, unknown_ioa}}}, answer(R, unknown_ioa, true)),
    ?assertEqual({error, timeout}, ?M:result(R, timeout)),
    {wait, Confirmed} = answer(R, act_con, false),
    ?assertEqual({done, ok}, answer(Confirmed, act_term, false)),
    ?assertEqual({done, {error, failed}}, answer(Confirmed, act_term, true)),
    %% must not look like "not executed"
    ?assertEqual({done, {error, failed}}, answer(Confirmed, act_con, true)),
    ?assertEqual({error, not_terminated}, ?M:result(Confirmed, timeout)),
    ?assertEqual({error, outcome_unknown}, ?M:result(Confirmed, outcome_unknown)).

until_confirmed_test() ->
    R = new(command, (single())#{until => confirmed}),
    ?assertEqual({done, ok}, answer(R, act_con, false)).

select_and_cancel_test() ->
    ?assertEqual({done, ok}, answer(new(command, (single())#{mode => select}), act_con, false)),
    Cancel = new(command, (single())#{mode => cancel}),
    ?assertEqual({done, ok}, answer(Cancel, deact_con, false)),
    ?assertEqual({done, {error, {rejected, deact_con}}}, answer(Cancel, deact_con, true)).

select_and_execute_test() ->
    R = new(command, (single())#{mode => select_and_execute}),
    ?assertMatch(#asdu{objects = [#object{qualifier = #{select := true}}]}, ?M:asdu(R)),
    ?assertEqual({done, {error, {select_failed, {rejected, act_con}}}}, answer(R, act_con, true)),
    ?assertEqual({error, {select_failed, timeout}}, ?M:result(R, timeout)),
    {send, Execute} = answer(R, act_con, false),
    ?assertMatch(#asdu{cot = act, objects = [#object{qualifier = #{select := false}}]},
                 ?M:asdu(Execute)),
    ?assertEqual(?M:key(R), ?M:key(Execute)),
    %% the confirmation of the select again is not one of the execute
    ?assertEqual(nomatch, ?M:reply(Execute, (?M:asdu(R))#asdu{cot = act_con})),
    ?assertEqual({error, timeout}, ?M:result(Execute, timeout)),
    {wait, Confirmed} = answer(Execute, act_con, false),
    ?assertEqual({done, ok}, answer(Confirmed, act_term, false)).

%% Neither of these has a termination.
confirmation_is_enough_test_() ->
    [?_assertEqual({done, ok}, answer(new(Function, Spec), act_con, false))
     || {Function, Spec} <-
            [{clock_sync, #{coa => 1}}, {test, #{coa => 1}},
             {set_parameter, #{type => p_me_nc_1, coa => 1, ioa => 1, value => 0.1,
                               kind => low_limit}},
             {activate_parameter, #{coa => 1, ioa => 1, qualifier => act_deact_parameter}}]].

read_test() ->
    R = new(read, #{coa => 1, ioa => 200}),
    Data = #asdu{type = m_me_nc_1, cot = request, coa = 1,
                 objects = [iec60870_asdu:measured_value_short(200, 1.5)]},
    ?assertMatch({done, {ok, #{type := m_me_nc_1, value := 1.5, quality := []}}},
                 ?M:reply(R, Data)),
    ?assertEqual({done, {error, {rejected, unknown_ioa}}}, answer(R, unknown_ioa, true)).

counter_data_test() ->
    ?assertEqual(interrogated_counter, ?M:data_cot(new(counter_interrogation, #{coa => 1}))),
    ?assertEqual({interrogated_counter_group, 3},
                 ?M:data_cot(new(counter_interrogation, #{coa => 1, group => 3}))),
    ?assertEqual(undefined, ?M:data_cot(new(command, single()))).

%%%===================================================================
%%% Helpers
%%%===================================================================

single() -> #{type => c_sc_na_1, coa => 1, ioa => 100, value => true}.

env() -> #{params => #{orig_addr => 9}, timeout => 1000, now => ?NOW, tsc => 7}.

new(Function, Spec) ->
    {ok, Request} = ?M:new(Function, Spec, env()),
    Request.

sent(Function, Spec) ->
    iec60870_asdu:encode(?M:asdu(new(Function, Spec))).

time_tag(Ms) -> iec60870_cp56:to_binary(iec60870_cp56:from_timestamp(Ms)).

%% The mirror of what was sent last, as decoded.
answer(Request, Cot, Negative) ->
    Mirror = iec60870_command:mirror(?M:asdu(Request), Cot, Negative),
    {ok, Asdu, <<>>} = iec60870_asdu:decode(iec60870_asdu:encode(Mirror)),
    ?M:reply(Request, Asdu).
