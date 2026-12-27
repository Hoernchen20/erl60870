-module(iec60870_client_request).
-moduledoc """
What a client asks of a station and waits for: commands and system functions
(`docs/DESIGN.md` section 14).

Pure. `new/3` checks what the application has given and builds the ASDUs to
send, so that nothing reaches the connection that cannot be encoded. `reply/2`
follows the station's answers, `result/2` puts a failure into the words of
`t:iec60870_client:request_error/0`. Timers, the connection and the caller are
the business of `m:iec60870_client_ctl`.
""".

-include_lib("iec60870/include/iec60870_asdu.hrl").

-export([new/3, key/1, asdu/1, timeout/1, reply/2, data_cot/1, result/2]).

-export_type([request/0, operation/0, env/0, key/0]).

-type operation() :: command | counter_interrogation | read | clock_sync | test
                  | set_parameter | activate_parameter.

-doc """
What the client adds to a request: its protocol parameters, the time now in ms
since the Unix epoch, and a number for the test command.
""".
-type env() :: #{params := map(), timeout := pos_integer(), now := integer(),
                 tsc := 0..65535}.

-doc """
`rest` are the ASDUs to send once this one is confirmed: the execute after a
select. `until` tells which answer completes the last one.
""".
-opaque request() :: #{asdu := #asdu{}, rest := [#asdu{}],
                       until := confirmed | terminated, confirmed := boolean(),
                       timeout := pos_integer()}.

-doc "Requests with the same key could not tell their answers apart.".
-type key() :: {iec60870_asdu:type_name(), 0..65535, non_neg_integer()}.

-define(IS_POS(N), (is_integer(N) andalso N > 0)).
%% 2000-01-01 and 2100-01-01: the time tag has a year of two digits.
-define(YEAR_2000, 946684800000).
-define(YEAR_2100, 4102444800000).

%%%===================================================================
%%% API
%%%===================================================================

-spec new(operation(), map(), env()) ->
          {ok, request()} | {error, iec60870_client_config:reason()}.
new(Function, Spec, #{params := Params, timeout := Timeout} = Env) ->
    CoaSize = maps:get(coa_size, Params, 2),
    IoaMax = (1 bsl (8 * maps:get(ioa_size, Params, 3))) - 1,
    {Required, Optional} = keys(Function),
    try
        ok = known(maps:keys(Spec) -- [coa, timeout | Required ++ Optional]),
        ok = present([coa | Required], Spec),
        ok = check(coa, Spec, fun(V) -> iec60870_client_config:is_station_address(V, CoaSize) end),
        ok = check(ioa, Spec, fun(V) -> is_integer(V) andalso V >= 0 andalso V =< IoaMax end),
        ok = check(timeout, Spec, fun(V) -> ?IS_POS(V) end),
        ok = check(until, Spec, fun(V) -> lists:member(V, [confirmed, terminated]) end),
        {Until, [{_, Type, Object} | _] = Steps} = steps(Function, Spec, Env),
        ok = encodable(Type, Object, Spec),
        [First | Rest] =
            [#asdu{type = Type, cot = Cot, coa = maps:get(coa, Spec),
                   orig_addr = maps:get(orig_addr, Params, 0), objects = [StepObject]}
             || {Cot, _, StepObject} <- Steps],
        {ok, #{asdu => First, rest => Rest, until => Until, confirmed => false,
               timeout => maps:get(timeout, Spec, Timeout)}}
    catch
        throw:Reason -> {error, Reason}
    end.

-spec key(request()) -> key().
key(#{asdu := #asdu{type = Type, coa = Coa, objects = [#object{ioa = Ioa}]}}) ->
    {Type, Coa, Ioa}.

-doc "The ASDU to send now.".
-spec asdu(request()) -> #asdu{}.
asdu(#{asdu := Asdu}) -> Asdu.

-doc "How long to wait for each answer.".
-spec timeout(request()) -> pos_integer().
timeout(#{timeout := Timeout}) -> Timeout.

-doc """
What a received ASDU means for the request:

- `{send, Request}`: the select was confirmed, `asdu/1` is now the execute.
- `{wait, Request}`: confirmed, the termination is still to come.
- `{done, Result}`: finished.
- `nomatch`: not an answer to it. This includes a termination before the
  confirmation, which belongs to an earlier request.
""".
-spec reply(request(), #asdu{}) ->
          {send, request()} | {wait, request()}
        | {done, ok | {ok, iec60870_point:received()}
               | {error, iec60870_client:request_error()}}
        | nomatch.
reply(#{asdu := Asdu, rest := Rest, until := Until, confirmed := Confirmed} = Request, Reply) ->
    case iec60870_command:reply(Asdu, Reply) of
        nomatch -> nomatch;
        confirmed when Rest =/= [] ->
            {send, Request#{asdu := hd(Rest), rest := tl(Rest)}};
        confirmed when Until =:= confirmed -> {done, ok};
        confirmed -> {wait, Request#{confirmed := true}};
        terminated when Confirmed -> {done, ok};
        terminated -> nomatch;
        failed when Confirmed -> {done, {error, failed}};
        failed -> nomatch;
        %% After a positive confirmation it is no proof that nothing was done.
        {rejected, _} when Confirmed -> {done, {error, failed}};
        {rejected, _} = Rejected -> {done, result(Request, Rejected)};
        answered ->
            #asdu{type = Type, objects = [Object]} = Reply,
            {done, {ok, iec60870_point:from_object(Type, Object)}}
    end.

-doc """
The cause of transmission of the data a counter interrogation brings, or
`undefined`: such data shows that the station is still at work.
""".
-spec data_cot(request()) -> iec60870_cot:cot() | undefined.
data_cot(#{asdu := #asdu{type = c_ci_na_1, objects = [#object{value = Qcc}]}}) ->
    case Qcc of
        #{request := 5} -> interrogated_counter;
        #{request := Group} -> {interrogated_counter_group, Group}
    end;
data_cot(_) ->
    undefined.

-doc """
The result of a request that ends for `Reason`. If only the select was sent so
far, it says so: then nothing has been executed.
""".
-spec result(request(), timeout | outcome_unknown | not_sent | {rejected, iec60870_cot:cot()}) ->
          {error, iec60870_client:request_error()}.
result(#{rest := [_ | _]}, Reason) -> {error, {select_failed, Reason}};
result(#{confirmed := true}, timeout) -> {error, not_terminated};
result(_, Reason) -> {error, Reason}.

%%%===================================================================
%%% What to send
%%%===================================================================

%% {required, optional} besides `coa' and `timeout'
keys(command) -> {[type, ioa, value], [mode, qu, ql, until]};
keys(counter_interrogation) -> {[], [group, freeze, until]};
keys(read) -> {[ioa], []};
keys(clock_sync) -> {[], [time]};
keys(test) -> {[], []};
keys(set_parameter) -> {[type, ioa, value, kind], [in_operation, local_change]};
keys(activate_parameter) -> {[ioa, qualifier], [action]}.

%% `{Until, [{Cot, Type, Object}]}'
steps(command, #{type := Type, ioa := Ioa, value := Value} = Spec, _Env) ->
    ok = check(type, Spec, fun iec60870_command:is_command/1),
    ok = check(value, Spec, fun(V) -> is_command_value(Type, V) end),
    {Name, Max} = case is_setpoint(Type) of
                      true -> {ql, 127};
                      false -> {qu, 31}
                  end,
    ok = known([K || K <- [qu, ql], K =/= Name, is_map_key(K, Spec)]),
    ok = check(Name, Spec, fun(V) -> is_integer(V) andalso V >= 0 andalso V =< Max end),
    Step = fun(Cot, Select) ->
                   {Cot, Type, #object{ioa = Ioa, value = Value,
                                       qualifier = #{select => Select,
                                                     Name => maps:get(Name, Spec, 0)}}}
           end,
    Until = maps:get(until, Spec, terminated),
    case maps:get(mode, Spec, execute) of
        execute -> {Until, [Step(act, false)]};
        %% a select and its cancellation have no termination
        select -> {confirmed, [Step(act, true)]};
        cancel -> {confirmed, [Step(deact, true)]};
        select_and_execute -> {Until, [Step(act, true), Step(act, false)]};
        Mode -> throw({bad_value, mode, Mode})
    end;
steps(counter_interrogation, Spec, _Env) ->
    ok = check(group, Spec, fun(V) -> lists:member(V, [all, 1, 2, 3, 4]) end),
    ok = check(freeze, Spec, fun(V) -> lists:member(V, [read, freeze_no_reset,
                                                       freeze_reset, reset]) end),
    Request = case maps:get(group, Spec, all) of
                  all -> 5;
                  Group -> Group
              end,
    {maps:get(until, Spec, terminated),
     [{act, c_ci_na_1, iec60870_asdu:counter_interrogation(
                         #{request => Request, freeze => maps:get(freeze, Spec, read)})}]};
steps(read, #{ioa := Ioa}, _Env) ->
    {confirmed, [{request, c_rd_na_1, iec60870_asdu:read_command(Ioa)}]};
steps(clock_sync, Spec, #{now := Now}) ->
    {confirmed, [{act, c_cs_na_1, iec60870_asdu:clock_sync(time(Spec, Now))}]};
steps(test, _Spec, #{now := Now, tsc := Tsc}) ->
    {confirmed, [{act, c_ts_ta_1,
                  iec60870_asdu:test_command(Tsc, iec60870_cp56:from_timestamp(Now))}]};
%% Parameters are confirmed but have no termination: 7.3.5 of IEC 60870-5-101 does
%% not list COT 10 for them. Only P_AC_NA_1 can be deactivated.
steps(set_parameter, #{type := Type, ioa := Ioa, value := Value, kind := Kind} = Spec, _Env) ->
    ok = check(type, Spec, fun(V) -> lists:member(V, [p_me_na_1, p_me_nb_1, p_me_nc_1]) end),
    ok = check(value, Spec, fun is_number/1),
    ok = check(kind, Spec, fun is_kind/1),
    ok = check(in_operation, Spec, fun is_boolean/1),
    ok = check(local_change, Spec, fun is_boolean/1),
    {confirmed, [{act, Type, #object{ioa = Ioa, value = Value,
                                     qualifier = #{kind => Kind,
                                                   in_operation => maps:get(in_operation, Spec, true),
                                                   local_change => maps:get(local_change, Spec, false)}}}]};
steps(activate_parameter, #{ioa := Ioa, qualifier := Qpa} = Spec, _Env) ->
    ok = check(qualifier, Spec, fun is_qpa/1),
    Cot = case maps:get(action, Spec, activate) of
              activate -> act;
              deactivate -> deact;
              Action -> throw({bad_value, action, Action})
          end,
    {confirmed, [{Cot, p_ac_na_1, iec60870_asdu:parameter_activation(Ioa, Qpa)}]}.

%% 0 and 3 are "not permitted" in a double command (IEC 60870-5-101, 7.2.6.16)
%% and in a regulating step command (7.2.6.17).
is_command_value(c_sc_na_1, V) -> is_boolean(V);
is_command_value(Type, V) when Type =:= c_dc_na_1; Type =:= c_rc_na_1 -> V =:= 1 orelse V =:= 2;
%% also keeps out NaN and infinity
is_command_value(_, V) -> is_number(V).

is_setpoint(Type) -> lists:member(Type, [c_se_na_1, c_se_nb_1, c_se_nc_1]).

is_kind(Kind) when is_integer(Kind) -> Kind >= 0 andalso Kind =< 63;
is_kind(Kind) -> lists:member(Kind, [not_used, threshold_value, smoothing_factor,
                                     low_limit, high_limit]).

is_qpa(Qpa) when is_integer(Qpa) -> Qpa >= 0 andalso Qpa =< 127;
is_qpa(Qpa) -> lists:member(Qpa, [not_used, act_deact_parameter, act_deact_persistent_cyclic]).

time(#{time := #cp56{} = Time}, _Now) -> Time;
time(#{time := Ms}, _Now) when is_integer(Ms), Ms >= ?YEAR_2000, Ms < ?YEAR_2100 ->
    iec60870_cp56:from_timestamp(Ms);
time(#{time := Time}, _Now) -> throw({bad_value, time, Time});
time(_, Now) -> iec60870_cp56:from_timestamp(Now).

%%%===================================================================
%%% Checks
%%%===================================================================

known([]) -> ok;
known([Key | _]) -> throw({unknown_key, Key}).

present(Keys, Spec) ->
    case [Key || Key <- Keys, not is_map_key(Key, Spec)] of
        [] -> ok;
        [Key | _] -> throw({missing, Key})
    end.

check(Key, Spec, Valid) ->
    case Spec of
        #{Key := Value} -> Valid(Value) orelse throw({bad_value, Key, Value}), ok;
        _ -> ok
    end.

%% The encoder knows the ranges of the values and of the time. Everything else
%% has been checked before, so what fails here is one of the two. A number too
%% large for a short float does not fail but is encoded as infinity, hence the
%% look at what the station would get.
encodable(Type, Object, Spec) ->
    try
        Payload = iec60870_type:encode_payload(Type, Object),
        {#object{value = Value}, <<>>} = iec60870_type:decode_payload(Type, 0, Payload),
        false = iec60870_type:is_non_finite(Value),
        ok
    catch
        error:_ ->
            [Key | _] = [K || K <- [value, time], is_map_key(K, Spec)],
            throw({bad_value, Key, maps:get(Key, Spec)})
    end.
