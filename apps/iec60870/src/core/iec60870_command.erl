-module(iec60870_command).
-moduledoc """
Command decode/match/mirror helpers (`docs/DESIGN.md` section 7).

Pure and transport-free, like `m:iec60870_point` and `m:iec60870_batch`: it
turns a decoded single-object `#asdu{}` into the public command map the
`select/2` / `execute/2` callbacks see, decides whether an operate matches an
outstanding select, and builds the mirror ASDU that answers it. For a
client, `reply/2` tells what a received ASDU says about a request. The
protocol mechanics (timers, callback dispatch, the connection owner) live in
`m:iec60870_server_ctl`.
""".

-include_lib("iec60870/include/iec60870_asdu.hrl").

-export([is_command/1, to_map/1, matches/2, mirror/3, reply/2]).

-export_type([command/0, reply/0]).

-doc """
The map handed to the `select/2` / `execute/2` callbacks (`docs/DESIGN.md`
section 7). `value` and `qualifier` follow the same per-type representation
as `#object{}` (see the `m:iec60870_type` moduledoc): boolean for single
command, `0..3` for double / regulating step, a raw i16 or float for
setpoints; `qualifier` is `#{select => boolean(), qu => 0..31}`
(single/double/step) or `#{select => boolean(), ql => 0..127}` (setpoints) —
`select` mirrors the S/E bit also broken out as the top-level `select` field.

A short float setpoint with NaN or infinity never reaches the callbacks: the
server rejects it.
""".
-type command() :: #{type := iec60870_asdu:type_name(),
                     coa := 0..65535,
                     ioa := non_neg_integer(),
                     value := boolean() | 0..3 | number(),
                     select := boolean(),
                     qualifier := map(),
                     orig_addr := 0..255,
                     test := boolean()}.

-doc """
What a received ASDU says about a request, see `reply/2`:

- `confirmed` — `act_con`, or `deact_con` for a deactivation.
- `terminated` — `act_term`: the activation is finished.
- `failed` — negative `act_term`: it had been confirmed, but did not succeed.
- `{rejected, Cot}` — refused. `Cot` is `act_con` / `deact_con` for a negative
  confirmation, otherwise the reason given, such as `unknown_ioa`.
- `answered` — the point asked for by a read command.
""".
-type reply() :: confirmed | terminated | failed | answered
               | {rejected, iec60870_cot:cot()}.

%%%===================================================================
%%% API
%%%===================================================================

-doc """
Whether a type id is one of the v1 command types (`docs/DESIGN.md`
section 10) — single, double, regulating step, and the three setpoints.
""".
-spec is_command(iec60870_asdu:type_name() | term()) -> boolean().
is_command(c_sc_na_1) -> true;
is_command(c_dc_na_1) -> true;
is_command(c_rc_na_1) -> true;
is_command(c_se_na_1) -> true;
is_command(c_se_nb_1) -> true;
is_command(c_se_nc_1) -> true;
is_command(_) -> false.

-doc "Decode a single-object command ASDU into the public `t:command/0`.".
-spec to_map(#asdu{}) -> command().
to_map(#asdu{type = Type, coa = Coa, orig_addr = OrigAddr, test = Test,
             objects = [#object{ioa = Ioa, value = Value, qualifier = Ql}]}) ->
    #{type => Type, coa => Coa, ioa => Ioa, value => Value,
      select => is_select(Ql), qualifier => qualifier(Ql),
      orig_addr => OrigAddr, test => Test}.

-doc """
Whether `Operate` (S/E = 0) is the operate half of the select-before-operate
sequence started by `Selected` (S/E = 1): same type, common address,
information object address and value, and the same qualifier once the
`select` bit each carries is disregarded.
""".
-spec matches(command(), command()) -> boolean().
matches(Selected, Operate) ->
    maps:get(type, Selected) =:= maps:get(type, Operate) andalso
    maps:get(coa, Selected) =:= maps:get(coa, Operate) andalso
    maps:get(ioa, Selected) =:= maps:get(ioa, Operate) andalso
    maps:get(value, Selected) =:= maps:get(value, Operate) andalso
    qualifier_sans_select(maps:get(qualifier, Selected)) =:=
        qualifier_sans_select(maps:get(qualifier, Operate)).

-doc """
Build the mirror (`act_con`, `act_term`, `deact_con`) of a received command
ASDU: same common address, originator address, test bit and (single) object,
cause of transmission and P/N bit replaced.
""".
-spec mirror(#asdu{}, iec60870_cot:cot(), boolean()) -> #asdu{}.
mirror(#asdu{} = Asdu, Cot, Negative) when is_boolean(Negative) ->
    Asdu#asdu{cot = Cot, negative = Negative}.

-doc """
What `Reply`, received by a client, says about the `Request` it sent: a command,
parameter, or system command in control direction with exactly one object.
`nomatch` if it is not a reply to this request.

A station mirrors the request, so type, common address, test bit, and the
object must be the same. The object is compared as encoded, S/E bit included:
0.1 comes back as the nearest short float, and a late reply to an earlier
command for the same point must not confirm this one. Only an identical earlier
command cannot be told apart. For a clock synchronisation the time is not
compared, as the station may put its own there. The originator address counts
only if neither side has it at 0.

A request to the global common address (255 or 65535), answered by each station
with its own address, is not matched.
""".
-spec reply(#asdu{}, #asdu{}) -> reply() | nomatch.
reply(#asdu{coa = Coa, test = Test, orig_addr = OA1} = Request,
      #asdu{coa = Coa, test = Test, orig_addr = OA2} = Reply)
  when OA1 =:= OA2; OA1 =:= 0; OA2 =:= 0 ->
    case {Request, Reply} of
        {#asdu{type = c_rd_na_1, objects = [#object{ioa = Ioa}]},
         #asdu{type = Type, cot = request, negative = false,
               objects = [#object{ioa = Ioa}]}} when Type =/= c_rd_na_1 ->
            answered;
        {#asdu{type = Type, objects = [Sent]}, #asdu{type = Type, objects = [Got]}} ->
            case same_object(Type, Sent, Got) of
                true -> outcome(Request#asdu.cot, Reply#asdu.cot, Reply#asdu.negative);
                false -> nomatch
            end;
        _ ->
            nomatch
    end;
reply(#asdu{}, #asdu{}) ->
    nomatch.

%%%===================================================================
%%% Internal
%%%===================================================================

same_object(c_cs_na_1, #object{ioa = Ioa1}, #object{ioa = Ioa2}) ->
    Ioa1 =:= Ioa2;
same_object(Type, #object{ioa = Ioa1} = Sent, #object{ioa = Ioa2} = Got) ->
    Ioa1 =:= Ioa2 andalso
        iec60870_type:encode_payload(Type, Sent) =:= iec60870_type:encode_payload(Type, Got).

%% outcome(cause of the request, cause of the reply, P/N bit)
outcome(act, act_con, false) -> confirmed;
outcome(act, act_term, false) -> terminated;
outcome(act, act_term, true) -> failed;
outcome(act, deact_con, _) -> nomatch;
outcome(deact, deact_con, false) -> confirmed;
outcome(deact, Cot, _) when Cot =:= act_con; Cot =:= act_term -> nomatch;
outcome(_, Cot, _) when Cot =:= unknown_type_id; Cot =:= unknown_cot;
                        Cot =:= unknown_coa; Cot =:= unknown_ioa ->
    {rejected, Cot};
outcome(_, Cot, true) -> {rejected, Cot};
outcome(_, _, false) -> nomatch.

is_select(#{select := S}) -> S =:= true;
is_select(_) -> false.

qualifier(Ql) when is_map(Ql) -> Ql;
qualifier(_) -> #{}.

qualifier_sans_select(Ql) -> maps:remove(select, qualifier(Ql)).
