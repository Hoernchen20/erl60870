%%% Unit tests for the pure command helpers (docs/DESIGN.md section 7).
-module(iec60870_command_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("iec60870/include/iec60870_asdu.hrl").

%%%===================================================================
%%% is_command/1
%%%===================================================================

is_command_test_() ->
    Commands = [c_sc_na_1, c_dc_na_1, c_rc_na_1, c_se_na_1, c_se_nb_1, c_se_nc_1],
    [?_assert(iec60870_command:is_command(T)) || T <- Commands] ++
    [?_assertNot(iec60870_command:is_command(T))
     || T <- [m_sp_na_1, c_ic_na_1, c_cs_na_1]].

%%%===================================================================
%%% to_map/1
%%%===================================================================

to_map_single_command_direct_test() ->
    Obj = iec60870_asdu:single_command(5000, true, #{qu => 1}),
    Asdu = #asdu{type = c_sc_na_1, cot = act, coa = 1, orig_addr = 7,
                 test = true, objects = [Obj]},
    ?assertEqual(#{type => c_sc_na_1, coa => 1, ioa => 5000, value => true,
                   select => false, qualifier => #{select => false, qu => 1},
                   orig_addr => 7, test => true},
                 iec60870_command:to_map(Asdu)).

to_map_selects_test() ->
    Obj = iec60870_asdu:double_command(200, 1, #{select => true}),
    Asdu = #asdu{type = c_dc_na_1, cot = act, coa = 1, objects = [Obj]},
    Cmd = iec60870_command:to_map(Asdu),
    ?assertEqual(true, maps:get(select, Cmd)),
    ?assertEqual(1, maps:get(value, Cmd)).

to_map_setpoint_test() ->
    Obj = iec60870_asdu:setpoint_short(300, 3.5, #{ql => 2}),
    Asdu = #asdu{type = c_se_nc_1, cot = act, coa = 1, objects = [Obj]},
    Cmd = iec60870_command:to_map(Asdu),
    ?assertEqual(3.5, maps:get(value, Cmd)),
    ?assertEqual(#{select => false, ql => 2}, maps:get(qualifier, Cmd)).

%%%===================================================================
%%% matches/2
%%%===================================================================

matches_ignores_select_bit_test() ->
    Selected = cmd(c_sc_na_1, 1, 100, true, #{select => true, qu => 0}),
    Operate = cmd(c_sc_na_1, 1, 100, true, #{select => false, qu => 0}),
    ?assert(iec60870_command:matches(Selected, Operate)).

matches_false_on_value_mismatch_test() ->
    Selected = cmd(c_sc_na_1, 1, 100, true, #{select => true, qu => 0}),
    Operate = cmd(c_sc_na_1, 1, 100, false, #{select => false, qu => 0}),
    ?assertNot(iec60870_command:matches(Selected, Operate)).

matches_false_on_ioa_mismatch_test() ->
    Selected = cmd(c_sc_na_1, 1, 100, true, #{select => true, qu => 0}),
    Operate = cmd(c_sc_na_1, 1, 101, true, #{select => false, qu => 0}),
    ?assertNot(iec60870_command:matches(Selected, Operate)).

matches_false_on_qualifier_mismatch_test() ->
    Selected = cmd(c_sc_na_1, 1, 100, true, #{select => true, qu => 0}),
    Operate = cmd(c_sc_na_1, 1, 100, true, #{select => false, qu => 3}),
    ?assertNot(iec60870_command:matches(Selected, Operate)).

%%%===================================================================
%%% mirror/3
%%%===================================================================

mirror_test() ->
    Obj = iec60870_asdu:single_command(5000, true, #{qu => 1}),
    Asdu = #asdu{type = c_sc_na_1, cot = act, coa = 1, orig_addr = 7,
                 test = true, objects = [Obj]},
    Mirrored = iec60870_command:mirror(Asdu, act_con, true),
    ?assertEqual(act_con, Mirrored#asdu.cot),
    ?assertEqual(true, Mirrored#asdu.negative),
    ?assertEqual(1, Mirrored#asdu.coa),
    ?assertEqual(7, Mirrored#asdu.orig_addr),
    ?assertEqual(true, Mirrored#asdu.test),
    ?assertEqual([Obj], Mirrored#asdu.objects).

%%%===================================================================
%%% reply/2
%%%===================================================================

reply_outcome_test_() ->
    [{lists:flatten(io_lib:format("~p: ~p negative=~p", [ReqCot, Cot, Neg])),
      ?_assertEqual(Expected, begin
                                  R = request(ReqCot),
                                  iec60870_command:reply(R, received(R, Cot, Neg))
                              end)}
     || {ReqCot, Cot, Neg, Expected} <-
            [{act, act_con, false, confirmed},
             {act, act_con, true, {rejected, act_con}},
             {act, act_term, false, terminated},
             {act, act_term, true, failed},
             {deact, deact_con, false, confirmed},
             {deact, deact_con, true, {rejected, deact_con}},
             %% confirmations of the other request
             {act, deact_con, false, nomatch},
             {act, deact_con, true, nomatch},
             {deact, act_con, false, nomatch},
             {deact, act_con, true, nomatch},
             {deact, act_term, false, nomatch},
             {deact, act_term, true, nomatch},
             %% with or without the P/N bit
             {act, unknown_type_id, true, {rejected, unknown_type_id}},
             {act, unknown_cot, true, {rejected, unknown_cot}},
             {act, unknown_coa, true, {rejected, unknown_coa}},
             {act, unknown_ioa, true, {rejected, unknown_ioa}},
             {act, unknown_ioa, false, {rejected, unknown_ioa}},
             {deact, unknown_cot, true, {rejected, unknown_cot}},
             %% neither a confirmation nor a refusal
             {act, act, false, nomatch},
             {act, spontaneous, false, nomatch},
             {act, 48, false, nomatch},
             {act, 48, true, {rejected, 48}}]].

%% A late reply to an earlier command must not confirm this one.
reply_other_request_test_() ->
    Req = request(act),
    [Obj] = Req#asdu.objects,
    Con = received(Req, act_con, false),
    [{Title, ?_assertEqual(nomatch, iec60870_command:reply(Req, Reply))}
     || {Title, Reply} <-
            [{"type", Con#asdu{type = c_dc_na_1, objects = [Obj#object{value = 1}]}},
             {"common address", Con#asdu{coa = 2}},
             {"object address", Con#asdu{objects = [Obj#object{ioa = 1}]}},
             {"value", Con#asdu{objects = [Obj#object{value = false}]}},
             {"select", Con#asdu{objects = [Obj#object{qualifier = #{select => true,
                                                                    qu => 1}}]}},
             {"qualifier", Con#asdu{objects = [Obj#object{qualifier = #{select => false,
                                                                       qu => 2}}]}},
             {"test bit", Con#asdu{test = true}},
             {"originator", Con#asdu{orig_addr = 8}},
             {"no object", Con#asdu{objects = []}},
             {"two objects", Con#asdu{objects = [Obj, Obj]}}]].

%% Some stations, and every one with a one-octet COT, answer with originator 0.
reply_without_originator_test() ->
    Req = request(act),
    Con = received(Req, act_con, false),
    ?assertEqual(confirmed, iec60870_command:reply(Req, Con#asdu{orig_addr = 0})),
    ?assertEqual(confirmed, iec60870_command:reply(Req#asdu{orig_addr = 0}, Con)).

%% 0.1 comes back as 0.10000000149011612, an integer as a float, a missing
%% qualifier as its default.
reply_compares_what_was_sent_test_() ->
    [?_assertEqual(confirmed, iec60870_command:reply(Req, received(Req, act_con, false)))
     || Req <- [setpoint(0.1, #{select => false, ql => 0}),
                setpoint(3, #{select => false, ql => 0}),
                setpoint(1.5, undefined),
                setpoint(nan, #{select => false, ql => 0})]].

reply_non_finite_mismatch_test() ->
    Con = received(setpoint(nan, undefined), act_con, false),
    ?assertEqual(nomatch, iec60870_command:reply(setpoint(infinity, undefined), Con)).

%% The time in a clock synchronisation confirmation may be the station's own.
reply_clock_sync_test() ->
    T = #cp56{year = 24, month = 2, day_of_month = 29},
    Req = #asdu{type = c_cs_na_1, cot = act, coa = 1,
                objects = [iec60870_asdu:clock_sync(T)]},
    Con = Req#asdu{cot = act_con,
                   objects = [iec60870_asdu:clock_sync(T#cp56{minute = 5})]},
    ?assertEqual(confirmed, iec60870_command:reply(Req, Con)),
    ?assertEqual(nomatch, iec60870_command:reply(Req, Con#asdu{coa = 2})).

reply_interrogation_test() ->
    Req = #asdu{type = c_ic_na_1, cot = act, coa = 1,
                objects = [iec60870_asdu:interrogation(20)]},
    ?assertEqual(confirmed, iec60870_command:reply(Req, received(Req, act_con, false))),
    ?assertEqual(terminated, iec60870_command:reply(Req, received(Req, act_term, false))),
    Group = Req#asdu{cot = act_con, objects = [iec60870_asdu:interrogation(21)]},
    ?assertEqual(nomatch, iec60870_command:reply(Req, Group)).

%% A read is answered by the point itself, not by a confirmation.
reply_read_test() ->
    Req = #asdu{type = c_rd_na_1, cot = request, coa = 1, orig_addr = 7,
                objects = [iec60870_asdu:read_command(100)]},
    Data = #asdu{type = m_me_nc_1, cot = request, coa = 1, orig_addr = 7,
                 objects = [iec60870_asdu:measured_value_short(100, 1.5)]},
    ?assertEqual(answered, iec60870_command:reply(Req, Data)),
    ?assertEqual(nomatch, iec60870_command:reply(Req, Data#asdu{cot = spontaneous})),
    ?assertEqual(nomatch, iec60870_command:reply(Req, Data#asdu{coa = 2})),
    ?assertEqual(nomatch, iec60870_command:reply(
                            Req, Data#asdu{objects = [#object{ioa = 101, value = 1.5}]})),
    ?assertEqual({rejected, unknown_ioa},
                 iec60870_command:reply(Req, received(Req, unknown_ioa, true))).

%% The mirror of a request as the client gets it: through the codec.
received(Req, Cot, Negative) ->
    Mirror = iec60870_command:mirror(Req, Cot, Negative),
    {ok, Asdu, <<>>} = iec60870_asdu:decode(iec60870_asdu:encode(Mirror)),
    Asdu.

request(Cot) ->
    #asdu{type = c_sc_na_1, cot = Cot, coa = 1, orig_addr = 7,
          objects = [iec60870_asdu:single_command(100, true, #{qu => 1})]}.

setpoint(Value, Qualifier) ->
    #asdu{type = c_se_nc_1, cot = act, coa = 1,
          objects = [#object{ioa = 300, value = Value, qualifier = Qualifier}]}.

%%%===================================================================
%%% Helpers
%%%===================================================================

cmd(Type, Coa, Ioa, Value, Qualifier) ->
    #{type => Type, coa => Coa, ioa => Ioa, value => Value,
      select => maps:get(select, Qualifier), qualifier => Qualifier,
      orig_addr => 0, test => false}.
