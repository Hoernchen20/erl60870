# iec60870

[![CI](https://github.com/Hoernchen20/erl60870/actions/workflows/ci.yml/badge.svg)](https://github.com/Hoernchen20/erl60870/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

An Erlang/OTP library for the **IEC 60870-5** telecontrol protocol family:
an **IEC 60870-5-104 server** (controlled station / RTU side) and **client**
(controlling station / SCADA side).

> **Status: 0.3.2, early release.** The 104 server and client are complete and
> tested against a third-party implementation
> ([lib60870](https://github.com/mz-automation/lib60870)). The client is newer
> than 0.3.2 and not in a release yet, see [Installation](#installation).
> The public API may still change before 1.0. IEC 60870-5-101 (serial) is not
> implemented yet (see [Roadmap](#roadmap)).

## Features

Server and client:

- **ASDU codec** for the whole v1 type set: single, double, and step
  position points; normalized, scaled, and float measurands; integrated
  totals; commands; system and parameter types. COT, common address, and
  IOA field widths are configurable. See [docs/CONFORMANCE.md](docs/CONFORMANCE.md)
  for the full table.
- **104 transport**: APCI state machine with k/w flow control and t1/t2/t3
  timers, built on [ranch](https://github.com/ninenines/ranch).
- **TLS** with IEC 62351-3 defaults: TLS 1.2/1.3, mutual authentication, and
  AEAD cipher suites with forward secrecy.

Server:

- **Station, group, and counter interrogation**, plus spontaneous and
  background-scan transmission. Updates are batched into SQ=0 or SQ=1 ASDUs.
- **Commands**: single, double, and regulating-step commands and set-points,
  either direct execute or select-before-operate (with a select timeout).
  Callbacks can confirm asynchronously.
- **System functions**: clock synchronization, read command, test command,
  end of initialization, and parameter of measured value.
- **Redundancy groups**: one group per connection, one shared group, or
  groups selected by peer IP. Buffered events are replayed on switchover.
- **Pluggable data model**: implement the `iec60870_data_model` behaviour,
  or use the built-in ETS implementation.

Client:

- **Data by callback**: it connects, starts data transfer, interrogates the
  station, and does so again after every lost connection.
- **Commands and system functions** as calls that return the outcome. An error
  tells whether the command may have been executed; none is ever repeated by
  the library.
- **Redundant connections** to a station, with failover and planned switch, from
  one node or several.

## Installation

The library isn't on Hex yet. Add it as a git dependency in `rebar.config`.
The OTP application lives in `apps/iec60870`, so use `git_subdir`:

```erlang
{deps, [
    {iec60870, {git_subdir, "https://github.com/Hoernchen20/erl60870.git",
                {tag, "v0.3.2"}, "apps/iec60870"}}
]}.
```

The client is not in v0.3.2. Until the next release, use `{branch, "main"}`
instead of the tag to get it.

Requires **Erlang/OTP 27 or newer**. The only runtime dependency is `ranch`
2.x.

## Quick start: server

Start a server on port 2404 with common address 1 and one single-point
value, then change that value. The change goes out to connected masters as
a spontaneous ASDU:

```erlang
{ok, _} = application:ensure_all_started(iec60870),
{ok, _} = iec60870:start_server(my_rtu, #{
    transport => {tcp, [{port, 2404}]},
    common_addresses => [1],
    data_model => {iec60870_dm_ets, #{
        points => [{{1, 100}, #{type => m_sp_na_1, value => false}}]
    }},
    callback => {my_rtu_callback, #{}}
}),
ok = iec60870_server:update(my_rtu, {1, 100}, #{type => m_sp_na_1, value => true}).
```

`my_rtu_callback` implements the `iec60870_server` behaviour. It decides
whether to accept commands, clock sync, parameter writes, and so on. Only
`init/1` is required. If the callback doesn't handle commands, they're
rejected; clock sync is accepted by default.

```erlang
-module(my_rtu_callback).
-behaviour(iec60870_server).
-export([init/1, execute/2]).

init(Args) -> {ok, Args}.

execute(#{type := c_sc_na_1, coa := Coa, ioa := Ioa, value := V}, State) ->
    %% drive the real output here, then reflect the new state
    ok = iec60870_server:update(my_rtu, {Coa, Ioa}, #{type => m_sp_na_1, value => V}),
    {ok, State};
execute(_Command, State) ->
    {error, unknown_ioa, State}.
```

For a complete runnable example with a simulated measurand and a switch that
supports select-before-operate, see [examples/simple_rtu](examples/simple_rtu)
and [examples/README.md](examples/README.md).

## Quick start: client

Connect to a station with common address 1:

```erlang
{ok, _} = application:ensure_all_started(iec60870),
{ok, _} = iec60870:start_client(rtu7, #{
    endpoints => [#{host => {127, 0, 0, 1}}],
    common_addresses => [1],
    callback => {my_scada, #{}}
}).
```

`start_client/2` returns before the connection is open. The client keeps trying
until the station can be reached, then interrogates it. `my_scada` implements
the `iec60870_client` behaviour and receives the data; only `init/1` and
`points/3` are required:

```erlang
-module(my_scada).
-behaviour(iec60870_client).
-export([init/1, points/3, connection_event/2]).

init(Args) -> {ok, Args}.

points(Points, #{cot := Cot}, State) ->
    [io:format("~p: ~p (~p)~n", [Address, Value, Cot])
     || {Address, #{value := Value}} <- Points],
    {ok, State}.

connection_event(Event, State) ->
    io:format("~p~n", [Event]),
    {ok, State}.
```

Commands wait for the station's answer. Call them from any process but not
from a callback:

```erlang
case iec60870_client:command(rtu7, #{type => c_sc_na_1, coa => 1, ioa => 100,
                                     value => true}) of
    ok -> executed;
    {error, {rejected, Cot}} -> {refused, Cot};
    {error, not_active} -> not_sent;
    {error, Other} -> {see_request_error, Other}
end.
```

After some errors, such as `timeout`, the command may have been executed all the
same. The type `iec60870_client:request_error()` lists which.

The documentation of `iec60870_client` covers the whole configuration, the other
requests (counters, read, clock, parameters), and redundant connections. If you
run a client on **several nodes** for the same station, read "Several nodes"
there first: only one of them may be active, and your application decides which.

[examples/simple_scada](examples/simple_scada) is a complete controlling station
for the server example above.

## TLS

Server and client take the `tls` transport with the usual `ssl` options. Options you
leave out get defaults meant for IEC 62351-3, including port 19998 and
`verify_peer`:

```erlang
transport => {tls, [{certfile, "server.pem"}, {keyfile, "server.key"},
                    {cacertfile, "ca.pem"}]}
```

The client also checks that the station's certificate was issued for the `host`
of the endpoint; "TLS" in the documentation of `iec60870_client` tells what to do
if it carries another name. TLS is tested between this library's own server and
client, not against lib60870.

## Documentation

- **API reference**: written inline as `-moduledoc` / `-doc` attributes.
  In an Erlang shell, use `h(iec60870_server)` or `h(iec60870_client)`. To build the HTML version,
  run `rebar3 ex_doc`; output goes to `apps/iec60870/doc/`.
- **[docs/DESIGN.md](docs/DESIGN.md)**: architecture, supervision tree,
  connection state machine, callback contract, and the reasoning behind
  design decisions.
- **[docs/CONFORMANCE.md](docs/CONFORMANCE.md)**: supported type IDs, field
  widths, timer defaults, redundancy modes, and TLS defaults.

## Development

```sh
rebar3 compile
rebar3 check      # compile + eunit + xref + dialyzer
rebar3 ct         # common_test suites
rebar3 ex_doc     # HTML docs (OTP 27, or 28.1+)
```

Run `rebar3 ct` on its own, not as part of the `check` alias. CI runs every
step separately on OTP 27 and 28.

### Interop test

`iec60870_interop_SUITE` tests the server against lib60870's real CS104
master instead of a hand-written socket client. `iec60870_client_interop_SUITE`
tests the client against lib60870's CS104 slave. On the first run they
download and build a pinned lib60870 release into a local cache. This
needs `git`, `cmake`, `make`, `gcc`, and network access. If any of those is
missing, the suites are skipped:

```sh
rebar3 ct --suite=apps/iec60870/test/iec60870_interop_SUITE
```

## Roadmap

- [x] IEC 60870-5-104 **server**, including TLS and redundancy groups (0.1.0)
- [x] Point removal at runtime: `iec60870_server:remove/2` (0.2.0)
- [x] Connection peer and state: `connected` event, `iec60870_104_conn:info/1` (0.3.0)
- [x] IEC 60870-5-104 **client** (controlling station), including TLS and
      redundant connections (not released yet)
- [ ] IEC 60870-5-101 (serial link layer on top of the same ASDU layer)
- [ ] Apply the clock-sync offset to generated timestamps
- [ ] Publish on Hex

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
