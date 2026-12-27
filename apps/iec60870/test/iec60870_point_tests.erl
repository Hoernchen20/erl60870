-module(iec60870_point_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("iec60870/include/iec60870_asdu.hrl").

%%%===================================================================
%%% spec_to_point
%%%===================================================================

spec_defaults_test() ->
    ?assertEqual(#{type => m_sp_na_1, value => true, quality => [],
                   ts => undefined, group => undefined},
                 iec60870_point:spec_to_point(#{type => m_sp_na_1, value => true})).

spec_sorts_quality_test() ->
    P = iec60870_point:spec_to_point(
          #{type => m_me_nc_1, value => 1.0, quality => [invalid, blocked]}),
    ?assertEqual([blocked, invalid], maps:get(quality, P)).

spec_step_position_default_qualifier_test() ->
    P = iec60870_point:spec_to_point(#{type => m_st_na_1, value => 3, transient => true}),
    ?assertEqual(#{transient => true}, maps:get(qualifier, P)).

spec_explicit_qualifier_wins_test() ->
    P = iec60870_point:spec_to_point(
          #{type => m_st_na_1, value => 3, transient => true,
            qualifier => #{transient => false}}),
    ?assertEqual(#{transient => false}, maps:get(qualifier, P)).

%%%===================================================================
%%% to_object
%%%===================================================================

to_object_plain_test() ->
    P = iec60870_point:spec_to_point(#{type => m_sp_na_1, value => true,
                                       quality => [invalid]}),
    ?assertEqual(#object{ioa = 7, value = true, quality = [invalid]},
                 iec60870_point:to_object(m_sp_na_1, 7, P)).

to_object_timestamped_from_ts_test() ->
    Ts = 1_700_000_000_123,
    P = iec60870_point:spec_to_point(#{type => m_sp_tb_1, value => false, ts => Ts}),
    Obj = iec60870_point:to_object(m_sp_tb_1, 9, P),
    ?assertMatch(#object{ioa = 9, value = false, timestamp = #cp56{}}, Obj),
    ?assertEqual(Ts, iec60870_cp56:to_timestamp(Obj#object.timestamp)).

to_object_timestamped_without_ts_uses_now_test() ->
    Before = erlang:system_time(millisecond),
    P = iec60870_point:spec_to_point(#{type => m_me_tf_1, value => 1.5}),
    #object{timestamp = T} = iec60870_point:to_object(m_me_tf_1, 1, P),
    After = erlang:system_time(millisecond),
    Got = iec60870_cp56:to_timestamp(T),
    ?assert(Got >= Before - 1000 andalso Got =< After + 1000).

to_object_step_position_carries_transient_test() ->
    P = iec60870_point:spec_to_point(#{type => m_st_na_1, value => -5, transient => true}),
    ?assertEqual(#object{ioa = 2, value = -5, quality = [],
                         qualifier = #{transient => true}},
                 iec60870_point:to_object(m_st_na_1, 2, P)).

%%%===================================================================
%%% from_object
%%%===================================================================

from_object_plain_test() ->
    ?assertEqual(#{type => m_sp_na_1, value => true, quality => [],
                   ts => undefined, ts_flags => []},
                 iec60870_point:from_object(m_sp_na_1, #object{ioa = 7, value = true})).

%% Sorted as in a stored point; the codec yields wire order.
from_object_sorts_quality_test() ->
    P = iec60870_point:from_object(
          m_me_nc_1, #object{ioa = 1, value = 1.5,
                             quality = [overflow, blocked, not_topical, invalid]}),
    ?assertEqual([blocked, invalid, not_topical, overflow], maps:get(quality, P)).

from_object_qualifier_test() ->
    Step = #object{ioa = 1, value = -5, qualifier = #{transient => true}},
    ?assertMatch(#{value := -5, qualifier := #{transient := true}},
                 iec60870_point:from_object(m_st_na_1, Step)),
    Bcr = #{sequence => 3, carry => true, adjusted => false},
    ?assertMatch(#{value := 42, qualifier := Bcr},
                 iec60870_point:from_object(m_it_na_1,
                                            #object{ioa = 1, value = 42, qualifier = Bcr})).

%% 2024-02-29 12:34:56.789 from its octets, so not checked against our encoder.
from_object_time_test() ->
    ?assertEqual({1_709_210_096_789, []}, received_time(<<56789:16/little, 34, 12, 29, 2, 24>>)),
    %% day of week is informative
    ?assertEqual({1_709_210_096_789, []},
                 received_time(<<56789:16/little, 34, 12, (4 bsl 5 + 29), 2, 24>>)).

%% IV and SU are passed on; the time is the station's clock reading as sent.
from_object_time_flags_test() ->
    Ts = 1_709_210_096_789,
    ?assertEqual({Ts, [invalid]},
                 received_time(<<56789:16/little, (16#80 + 34), 12, 29, 2, 24>>)),
    ?assertEqual({Ts, [summer_time]},
                 received_time(<<56789:16/little, 34, (16#80 + 12), 29, 2, 24>>)),
    ?assertEqual({Ts, [invalid, summer_time]},
                 received_time(<<56789:16/little, (16#80 + 34), (16#80 + 12), 29, 2, 24>>)).

%% A station whose clock was never set may send anything, IV set or not.
from_object_impossible_time_test_() ->
    [{Title, ?_assertEqual({undefined, [invalid]}, received_time(Bin))}
     || {Title, Bin} <- [{"all zero", <<0:56>>},
                         {"all zero, IV", <<0, 0, 16#80, 0, 0, 0, 0>>},
                         {"30 February", <<0:16, 0, 0, 30, 2, 24>>},
                         {"month 13", <<0:16, 0, 0, 1, 13, 24>>},
                         {"year 100", <<0:16, 0, 0, 1, 1, 100>>},
                         {"hour 24", <<0:16, 0, 24, 1, 1, 24>>},
                         {"minute 60", <<0:16, 60, 0, 1, 1, 24>>},
                         {"60000 ms", <<60000:16/little, 0, 0, 1, 1, 24>>}]].

%% A received point can be written to a server's data model as it is.
from_object_is_a_point_spec_test() ->
    P = iec60870_point:from_object(m_st_na_1, #object{ioa = 1, value = 3,
                                                      qualifier = #{transient => true}}),
    ?assertMatch(#{type := m_st_na_1, value := 3, qualifier := #{transient := true}},
                 iec60870_point:spec_to_point(P)).

received_time(Cp56) ->
    Bin = <<30, 1, 3, 0, 1:16/little, 7:24/little, 1, Cp56/binary>>,
    {ok, #asdu{type = Type, objects = [Obj]}, <<>>} = iec60870_asdu:decode(Bin),
    #{ts := Ts, ts_flags := Flags} = iec60870_point:from_object(Type, Obj),
    {Ts, Flags}.

%%%===================================================================
%%% predicates
%%%===================================================================

is_timestamped_test() ->
    ?assert(iec60870_point:is_timestamped(m_me_td_1)),
    ?assertNot(iec60870_point:is_timestamped(m_me_na_1)).

untimed_test() ->
    ?assertEqual([m_sp_na_1, m_dp_na_1, m_me_na_1, m_me_nb_1, m_me_nc_1],
                 [iec60870_point:untimed(T)
                  || T <- [m_sp_tb_1, m_dp_tb_1, m_me_td_1, m_me_te_1, m_me_tf_1]]),
    %% untimed types unchanged; counters keep the time tag (allowed in C_CI replies)
    ?assertEqual(m_me_nc_1, iec60870_point:untimed(m_me_nc_1)),
    ?assertEqual(m_it_tb_1, iec60870_point:untimed(m_it_tb_1)).

interrogable_excludes_counters_and_commands_test() ->
    ?assert(iec60870_point:interrogable(m_sp_na_1)),
    ?assert(iec60870_point:interrogable(m_me_tf_1)),
    ?assertNot(iec60870_point:interrogable(m_it_na_1)),
    ?assertNot(iec60870_point:interrogable(c_sc_na_1)).

is_counter_test() ->
    ?assert(iec60870_point:is_counter(m_it_na_1)),
    ?assert(iec60870_point:is_counter(m_it_tb_1)),
    ?assertNot(iec60870_point:is_counter(m_sp_na_1)).
