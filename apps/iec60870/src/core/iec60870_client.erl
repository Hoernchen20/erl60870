-module(iec60870_client).
-moduledoc """
User-facing client API and callback behaviour: a controlling station for
IEC 60870-5-104 (`docs/DESIGN.md` section 14).

A client is a supervision subtree. Start it under the library with
`iec60870:start_client/2`, or under your own supervisor with `start_link/1`:

```erlang
{ok, _} = iec60870:start_client(rtu7, #{
    endpoints        => [#{host => {10, 0, 0, 5}}],
    common_addresses => [1],
    callback         => {my_scada, #{}}
}).
```

It connects, starts data transfer and interrogates each common address. When
the connection is lost it does the same again, so after every
`{activated, _}` the values are brought up to date by themselves. A client that
cannot reach its station is not an error: it keeps trying, and
`c:connection_event/2` is told about each attempt.

## Configuration

| Key | Default | |
|---|---|---|
| `endpoints` | required | a list of `t:iec60870_client_config:endpoint/0`, each different; `port` defaults to 2404, with TLS to 19998. See below for more than one |
| `common_addresses` | required | the stations to interrogate; the global address is not supported |
| `callback` | required | `{Module, Args}`, a module with this behaviour |
| `transport` | `tcp` | or `{tcp, Options}` for `gen_tcp:connect/3`, or `{tls, Options}`, see below |
| `role` | `active` | or `standby`: open the connections, but do not start data transfer until `set_role/2`. See "Several nodes" |
| `on_activated` | `[interrogation]` | `[]` to do no interrogation by itself |
| `interrogation_timeout` | 30000 | ms without any answer or data belonging to the interrogation |
| `command_timeout` | 10000 | ms to wait for each answer to a command or system function |
| `reconnect` | `#{min => 1000, max => 30000}` | ms before the next attempt, doubled after each failure |
| `params` | `#{}` | `k`, `w`, `t0` to `t3`, `max_outbox`, `cot_size`, `coa_size`, `ioa_size` (see `t:iec60870_104_conn:params/0`), and `orig_addr`, the originator address sent |

Unknown keys and bad values are refused at the start.

## TLS

`{tls, Options}` takes the options of `ssl:connect/3`. The defaults are those of
the server, meant for IEC 62351-3: TLS 1.2 and 1.3, forward-secret AEAD ciphers
and `verify_peer`.

```erlang
transport => {tls, [{certfile, "client.pem"}, {keyfile, "client.key"},
                    {cacertfile, "ca.pem"}]}
```

- `cacertfile` or `cacerts` is required, unless you give `{verify, verify_none}`,
  which accepts any station and is for lab use only.
- Give a certificate of the client too: a station with mutual authentication
  refuses it otherwise. With TLS 1.3 it can do so only after the connection is
  open, so `connected` may come before `down`.
- The station's certificate must be issued for the `host` of the endpoint, name or
  IP address. If it carries another name, state it with
  `{server_name_indication, "rtu7.example"}`. `{server_name_indication, disable}`
  turns the comparison off; any certificate of that CA is then accepted.
- The options apply to all endpoints.
- What only `ssl` can check, such as a missing file, is reported on every attempt,
  as `{down, _, {connect_failed, Reason}}`.
- The handshake counts towards `t0`.

## Several endpoints

The endpoints are redundant ways to the same station: connections of one
redundancy group. They may differ in the remote address, in the local one, or in
both:

```erlang
endpoints => [#{host => {10, 0, 0, 5}, local_ip => {10, 0, 0, 1}},
              #{host => {10, 0, 0, 5}, local_ip => {10, 0, 0, 2}}]
```

All of them are kept open, but data transfer is started on one only. At the
start this is the one that opens first. When it is lost, another open one takes
over at once, and the station is interrogated again. The client does not return
by itself to the one used before; `switch/2` changes over on request.

## Several nodes

In a redundant control centre a client runs on every node, each with its own
address in the same redundancy group of the station. Only one of them may start
data transfer. Which one is up to your application, for example by a leader
election; the library offers the change with `set_role/2`:

```erlang
%% on every node
{ok, _} = iec60870:start_client(rtu7, Config#{role => standby}),

%% planned: on the old leader, and when this has returned on the new one
ok = iec60870_client:set_role(rtu7, standby),
ok = iec60870_client:set_role(rtu7, active),
```

- A standby keeps its connections open and supervised, so that it can take over
  without connecting first. It receives no data, and commands get
  `{error, not_active}`.
- If the old leader's node is gone, just set the new one `active`. The station
  sends it the events that were not acknowledged, as far as its buffer goes; some
  may have been processed by the old one already.
- A node that loses its leadership must be set to `standby`, also when it can no
  longer reach the others. **The library does not notice two active clients.** The
  station sends its events to one of them only. Some, such as lib60870, close the
  other connection; that client connects and takes over again, and so on in turns.
- The role holds until the next `set_role/2`, also when processes of the client
  crash. Only when the client as a whole is started again does it begin with the
  configured one, hence `standby` above. To set it each time the client starts,
  call `set_role/2` in `c:init/1`.

## Callbacks

The callbacks run in one process of the client, one after the other and in the
order things were received. Data is acknowledged to the station before the
callback has seen it, so a crash can lose events; the interrogation that follows
brings back current values only. If a callback crashes, the client starts over
with `c:init/1` on the same connection. After repeated crashes it stops for
good, unless your own supervisor restarts it.

## Commands and system functions

`command/2`, `counter_interrogate/2,3`, `read/3`, `clock_sync/2,3`, `test/2`,
`set_parameter/2` and `activate_parameter/2` send one request and return its
outcome:

```erlang
ok = iec60870_client:command(rtu7, #{type => c_sc_na_1, coa => 1, ioa => 100,
                                     value => true}).
```

- Nothing is kept for later: without data transfer the answer is
  `{error, not_active}`, and no command is ever repeated by the library.
- They block the caller, but not the client. Several processes may use them at
  the same time, except for two requests of the same type to the same address:
  the second gets `{error, busy}`, as the answers could not be told apart.
- They must not be called from a callback, which runs in the process that has
  to receive the answer; the call exits with `calling_self`. Start a process
  there, for example to set the clock in `c:connection_event/2`:

```erlang
connection_event({activated, _}, State) ->
    _ = spawn(fun() -> iec60870_client:clock_sync(rtu7, 1) end),
    {ok, State};
```

See `t:request_error/0` for what an error says about whether a command has been
executed. Every request takes a `timeout` that overrides `command_timeout`,
except `read/3` and `test/2`.
""".

-export([start_link/1, interrogate/2, interrogate/3, switch/2, set_role/2, info/1]).
-export([command/2, counter_interrogate/2, counter_interrogate/3, read/3,
         clock_sync/2, clock_sync/3, test/2, set_parameter/2, activate_parameter/2]).

-export_type([client_ref/0, conn_event/0, interrogation_error/0, point_info/0, info/0,
              command/0, counter_opts/0, parameter/0, parameter_activation/0,
              request_error/0, switch_error/0, role_error/0]).

-include_lib("iec60870/include/iec60870_asdu.hrl").

-doc "The client's name, or the pid of its supervisor on this node.".
-type client_ref() :: term() | pid().

-doc """
Connection lifecycle, as passed to `c:connection_event/2`: `connected` when the
connection is open, `activated` once the station has confirmed STARTDT,
`deactivated` when data transfer was stopped by `switch/2` or `set_role/2` and the connection
stays open, and `down` when the connection is lost or could not be opened. An
active connection that is lost goes `down` without `deactivated`.

With several endpoints each has its own events, so `down` alone does not mean
that the station cannot be reached: another endpoint may be active.
""".
-type conn_event() ::
        {connected, iec60870_client_config:endpoint(), iec60870_104_conn:peer()}
      | {activated, iec60870_client_config:endpoint()}
      | {deactivated, iec60870_client_config:endpoint()}
      | {down, iec60870_client_config:endpoint(),
         iec60870_104_conn:closed_reason() | {connection_crashed, term()}}.

-doc """
Why an interrogation did not complete:

- `{rejected, Cot}` — refused by the station: `act_con` for a negative
  confirmation, or the reason given, such as `unknown_coa`.
- `failed` — confirmed, but terminated negatively.
- `timeout` — no answer and no data for `interrogation_timeout`.
- `interrupted` — the connection was lost, or data transfer stopped by `switch/2`
  or `set_role/2`, meanwhile.
- `not_active` — data transfer was not started; nothing was sent.
- `not_sent` — too many ASDUs were waiting to be sent, or `switch/2` or
  `set_role/2` was just stopping data transfer.
- `bad_address` — the global address, or one too large for `coa_size`.
""".
-type interrogation_error() :: {rejected, iec60870_cot:cot()} | failed | timeout
                             | interrupted | not_active | not_sent | bad_address.

-doc """
Why a command or system function did not succeed.

Not executed:

- `{missing, Key}`, `{unknown_key, Key}`, `{bad_value, Key, Value}` — a mistake in
  the request; nothing was sent. The global common address is a bad value too.
- `not_active` — data transfer was not started; nothing was sent.
- `busy` — another request of this type to this address is still running.
- `not_sent` — it could not be sent in time, or `switch/2` or `set_role/2` was just
  stopping data transfer.
- `{rejected, Cot}` — refused by the station: `act_con` or `deact_con` for a
  negative confirmation, or the reason given, such as `unknown_ioa`.
- `{select_failed, Reason}` — the select of `select_and_execute` failed for
  `Reason`; the execute was not sent.

Not known, the command may have been executed or may still be:

- `timeout` — no answer.
- `not_terminated` — confirmed, but its end was not reported in time. Some
  stations never do, see `until` in `t:command/0`.
- `outcome_unknown` — the connection was lost, data transfer stopped by `switch/2`
  or `set_role/2`, or the client stopped, before the answer.
- `failed` — confirmed, but then ended with a negative report.
""".
-type request_error() :: iec60870_client_config:reason()
                       | not_active | busy | not_sent | timeout | not_terminated
                       | outcome_unknown | failed
                       | {rejected, iec60870_cot:cot()}
                       | {select_failed, timeout | outcome_unknown | not_sent
                                         | {rejected, iec60870_cot:cot()}}.

-doc """
Why `switch/2` did not succeed:

- `unknown_endpoint` — not one of the configured endpoints.
- `not_connected` — it has no open connection. Nothing was changed.
- `standby` — the client has the role `standby`, or was given it before data
  transfer was started on the endpoint.
- `failed` — its connection was lost before data transfer had started. The client
  goes on with any endpoint that is open, usually the one used before.
""".
-type switch_error() :: unknown_endpoint | not_connected | standby | failed.

-doc """
Why `set_role/2` did not succeed:

- `superseded` — the role was set to `active` again before data transfer had
  stopped. It goes on, or starts again.
- `failed` — the client stopped, or its process crashed, meanwhile. If it still
  runs, set the role again.
""".
-type role_error() :: superseded | failed.

-doc """
A command to one information object.

`type` and `value`:

- `c_sc_na_1` — `true` (on) or `false`
- `c_dc_na_1` — 2 (on) or 1 (off)
- `c_rc_na_1` — 2 (higher) or 1 (lower)
- `c_se_na_1`, `c_se_nb_1` — normalized or scaled set point, the raw 16-bit
  integer
- `c_se_nc_1` — short float set point; NaN and infinity are refused

`mode`:

- `execute` (default) — execute, whether selected before or not
- `select` — only select; follow it with `execute` before the station's select
  timeout
- `cancel` — take back a select
- `select_and_execute` — both: execute as soon as the select is confirmed

`qu` (0 to 31, for the first three types) and `ql` (0 to 127, for set points) are
the qualifiers of the command, 0 by default.

`until => confirmed` returns `ok` once the station has accepted the command
(`act_con`) instead of waiting for the end of its execution (`act_term`), for
stations that do not report it.
""".
-type command() :: #{type := c_sc_na_1 | c_dc_na_1 | c_rc_na_1
                           | c_se_na_1 | c_se_nb_1 | c_se_nc_1,
                     coa := 0..65534,
                     ioa := non_neg_integer(),
                     value := boolean() | 1..2 | number(),
                     mode => execute | select | cancel | select_and_execute,
                     qu => 0..31,
                     ql => 0..127,
                     until => confirmed | terminated,
                     timeout => pos_integer()}.

-doc """
`group` is `all` (default) or a counter group. `freeze` is `read` (default, no
freeze), `freeze_no_reset`, `freeze_reset` or `reset`. `until` as in
`t:command/0`.
""".
-type counter_opts() :: #{group => all | 1..4,
                          freeze => read | freeze_no_reset | freeze_reset | reset,
                          until => confirmed | terminated,
                          timeout => pos_integer()}.

-doc """
A parameter of a measured value: `p_me_na_1` and `p_me_nb_1` with the raw 16-bit
integer, `p_me_nc_1` with a number. `in_operation` is `true` and `local_change`
`false` by default.
""".
-type parameter() :: #{type := p_me_na_1 | p_me_nb_1 | p_me_nc_1,
                       coa := 0..65534,
                       ioa := non_neg_integer(),
                       value := number(),
                       kind := not_used | threshold_value | smoothing_factor
                             | low_limit | high_limit | 0..63,
                       in_operation => boolean(),
                       local_change => boolean(),
                       timeout => pos_integer()}.

-doc "What `activate_parameter/2` activates (default) or deactivates.".
-type parameter_activation() :: #{coa := 0..65534,
                                  ioa := non_neg_integer(),
                                  qualifier := act_deact_parameter
                                             | act_deact_persistent_cyclic
                                             | not_used | 0..127,
                                  action => activate | deactivate,
                                  timeout => pos_integer()}.

-doc """
What the points of one `c:points/3` call have in common. `cot` tells why they
were sent: `spontaneous`, `interrogated_station`, `{interrogated_group, N}`,
`background`, `periodic`, and so on. With `test` true the station marked them as
test data, which must not be taken for the state of the process.
""".
-type point_info() :: #{cot := iec60870_cot:cot(), test := boolean()}.

-doc """
One entry per endpoint, in the order of the configuration. `state` is
`connecting`, `connected` (open, but data transfer not started, as for a
standby), `active`, or `waiting` for the next attempt. `detached`
exists only for a moment while the client starts. `peer` is there while a
connection is open.
""".
-type info() :: [#{endpoint := iec60870_client_config:endpoint(),
                   state := detached | connecting | connected | active | waiting,
                   peer => iec60870_104_conn:peer()}].

%%%===================================================================
%%% Callback behaviour
%%%===================================================================

-callback init(Args :: term()) -> {ok, CbState :: term()}.

-doc """
Data from the station, one call per ASDU: monitored values and counters, in the
order they were sent. The address `{Coa, Ioa}` is the one used with
`iec60870_server:update/3`. After a reconnect the station may repeat events.
""".
-callback points(Points :: [{{Coa :: 0..65535, Ioa :: non_neg_integer()},
                             iec60870_point:received()}, ...],
                 Info :: point_info(), CbState :: term()) ->
    {ok, CbState :: term()}.

-callback connection_event(conn_event(), CbState :: term()) ->
    {ok, CbState :: term()}.

-doc """
The end of an interrogation, whether asked for by `interrogate/3` or started by
the client itself. On `ok` all its values have been passed to `c:points/3`.
`Qoi` is 20 for the station, 21 to 36 for group 1 to 16.
""".
-callback interrogation(Coa :: 0..65535, Qoi :: 20..36,
                        Result :: ok | {error, interrogation_error()},
                        CbState :: term()) ->
    {ok, CbState :: term()}.

-doc """
A station has reported the end of its initialization (M_EI_NA_1). `cause` is
0 for local power on, 1 for local manual reset, 2 for remote reset;
`local_change` tells that local parameters were changed.

Its values may be outdated then. The client does not interrogate because of
this, as many stations send it on every STARTDT, where it does so anyway. If
yours can restart without the connection being lost, for example behind a
concentrator, call `interrogate/2` here.
""".
-callback end_of_init(Coa :: 0..65535,
                      Info :: #{cause := 0..127, local_change := boolean()},
                      CbState :: term()) ->
    {ok, CbState :: term()}.

-optional_callbacks([connection_event/2, interrogation/4, end_of_init/3]).

%%%===================================================================
%%% API
%%%===================================================================

-doc """
Start a client under the caller's supervisor. `Config` is described above and
must contain a `name`, unique among the clients on this node. Returns before the
connection is open. The application `iec60870` must be running.
""".
-spec start_link(map()) ->
          {ok, pid()} | {error, iec60870_client_config:reason() | term()}.
start_link(#{name := Name} = Config) ->
    iec60870_client_sup:start_link(Name, Config);
start_link(Config) when is_map(Config) ->
    {error, {missing, name}}.

-doc "Interrogate a station: `interrogate(Client, Coa, 20)`.".
-spec interrogate(client_ref(), 0..65535) -> ok.
interrogate(Client, Coa) ->
    interrogate(Client, Coa, 20).

-doc """
Interrogate the station (`Qoi` 20) or a group (21 to 36 for group 1 to 16) at a
common address. Returns at once; `c:interrogation/4` tells the outcome, also if
nothing could be sent. If one is running for the same address, this one is sent
after it.

May be called from a callback, then with the client's name rather than its pid.
""".
-spec interrogate(client_ref(), 0..65535, 20..36) -> ok.
interrogate(Client, Coa, Qoi)
  when is_integer(Coa), Coa >= 0, Coa =< 65535, is_integer(Qoi), Qoi >= 20, Qoi =< 36 ->
    iec60870_client_ctl:interrogate(process(Client, client_ctl, iec60870_client_ctl),
                                    Coa, Qoi).

-doc """
Send a command and wait until the station reports that it has been executed.

`timeout` counts for each answer, so a command may take up to twice as long, and
three times with `select_and_execute`. A drive that runs for a minute needs a
longer one, or `until => confirmed`.

A late answer to a command that timed out can be taken for the answer to an
identical one sent after it; the protocol has nothing to tell them apart.
""".
-spec command(client_ref(), command()) -> ok | {error, request_error()}.
command(Client, Command) when is_map(Command) ->
    simple(Client, command, Command).

-doc "Read all counters of a station: `counter_interrogate(Client, Coa, #{})`.".
-spec counter_interrogate(client_ref(), 0..65534) -> ok | {error, request_error()}.
counter_interrogate(Client, Coa) ->
    counter_interrogate(Client, Coa, #{}).

-doc """
Interrogate, freeze or reset counters. On `ok` all values the station sent for it
have been passed to `c:points/3`, with the cause `interrogated_counter` or
`{interrogated_counter_group, N}`. The timeout starts again with each of them.

If a station confirms a freeze but reports no end of it, use
`until => confirmed`.
""".
-spec counter_interrogate(client_ref(), 0..65534, counter_opts()) ->
          ok | {error, request_error()}.
counter_interrogate(Client, Coa, Opts) when is_map(Opts) ->
    simple(Client, counter_interrogation, Opts#{coa => Coa}).

-doc """
Read one information object. Like all data the point is also passed to
`c:points/3`, with the cause `request`, before this returns.
""".
-spec read(client_ref(), 0..65534, non_neg_integer()) ->
          {ok, iec60870_point:received()} | {error, request_error()}.
read(Client, Coa, Ioa) ->
    request(Client, read, #{coa => Coa, ioa => Ioa}).

-doc "Set the station's clock to the system time: `clock_sync(Client, Coa, #{})`.".
-spec clock_sync(client_ref(), 0..65534) -> ok | {error, request_error()}.
clock_sync(Client, Coa) ->
    clock_sync(Client, Coa, #{}).

-doc """
Set the station's clock. By default to the system time in UTC, taken when the
request is sent. For a station that runs on local time give `time`: ms since the
Unix epoch, sent as if it were UTC, or a `#cp56{}` record, which can also carry
the summer time flag. The time for transmission is not compensated.

A station that does not confirm clock synchronisation leads to
`{error, timeout}`.
""".
-spec clock_sync(client_ref(), 0..65534, #{time => integer() | #cp56{},
                                          timeout => pos_integer()}) ->
          ok | {error, request_error()}.
clock_sync(Client, Coa, Opts) when is_map(Opts) ->
    simple(Client, clock_sync, Opts#{coa => Coa}).

-doc """
Send a test command (C_TS_TA_1) and wait for its confirmation. Shows that the
station answers, not only the connection to it.
""".
-spec test(client_ref(), 0..65534) -> ok | {error, request_error()}.
test(Client, Coa) ->
    simple(Client, test, #{coa => Coa}).

-doc "Set a parameter of a measured value. `ok` once the station has confirmed it.".
-spec set_parameter(client_ref(), parameter()) -> ok | {error, request_error()}.
set_parameter(Client, Parameter) when is_map(Parameter) ->
    simple(Client, set_parameter, Parameter).

-doc "Activate or deactivate a parameter. `ok` once the station has confirmed it.".
-spec activate_parameter(client_ref(), parameter_activation()) ->
          ok | {error, request_error()}.
activate_parameter(Client, Activation) when is_map(Activation) ->
    simple(Client, activate_parameter, Activation).

-doc """
Move data transfer to another endpoint, given as in the configuration or as
returned by `info/1`. Stops it on the present one, waits for the confirmation and
starts it on the other, so that the station keeps both connections. Returns once
that is confirmed; `ok` at once if the endpoint is the active one already.

Each of the two confirmations may take up to `t1`. If the present connection does
not confirm it is closed, and the switch goes on. While the client is starting
or stopping data transfer anyway, the switch waits for that.

Commands still running end with `outcome_unknown` and interrogations with
`interrupted`; the station is interrogated again afterwards. Wait for important
commands before switching.
""".
-spec switch(client_ref(), iec60870_client_config:endpoint() | map()) ->
          ok | {error, switch_error()}.
switch(Client, Endpoint) when is_map(Endpoint) ->
    iec60870_client_group:switch(process(Client, client_group, iec60870_client_group),
                                 Endpoint).

-doc """
Set whether this client may start data transfer, see "Several nodes" above.

`standby` stops it and returns once the station has confirmed that; another node
may then start it. The connections stay open. If the station does not confirm
within `t1`, the connection is closed and opened again, and the answer is `ok` as
well. If data transfer is just being started, that is waited for first, up to
another `t1`. What still runs ends as with `switch/2`; a switch under way ends
with `{error, standby}`.

`active` returns at once, whether or not the station can be reached: data transfer
starts as soon as a connection is open, on the first open one in the order of the
configuration. `c:connection_event/2` tells when.

May be called from a callback, then with the client's name rather than its pid.
""".
-spec set_role(client_ref(), iec60870_client_config:role()) -> ok | {error, role_error()}.
set_role(Client, Role) when Role =:= active; Role =:= standby ->
    iec60870_client_group:set_role(process(Client, client_group, iec60870_client_group),
                                   Role).

-doc "A snapshot of the client's connections, for monitoring.".
-spec info(client_ref()) -> info().
info(Client) ->
    iec60870_client_group:info(process(Client, client_group, iec60870_client_group)).

%%%===================================================================
%%% Internal
%%%===================================================================

%% Everything but `read' has no value to return.
simple(Client, Function, Spec) ->
    case request(Client, Function, Spec) of
        ok -> ok;
        {error, _} = Error -> Error
    end.

request(Client, Function, Spec) ->
    Ctl = process(Client, client_ctl, iec60870_client_ctl),
    try
        iec60870_client_ctl:request(Ctl, Function, Spec)
    catch
        exit:{noproc, _} -> {error, not_active};
        %% The client stopped or its callback crashed while the request was under way.
        exit:{Reason, _} when Reason =/= calling_self -> {error, outcome_unknown}
    end.

%% On this node only: requests carry a monotonic time.
process(Sup, _Key, Module) when is_pid(Sup), node(Sup) =:= node() ->
    require(iec60870_client_sup:child(Sup, Module));
process(Name, Key, _Module) ->
    require(iec60870_registry:whereis_name({Key, Name})).

require(undefined) -> error(unknown_client);
require(Pid) -> Pid.
