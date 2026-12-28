%%% A client (`iec60870_client') over TLS (docs/DESIGN.md sections 11 and 14),
%%% against this library's own server with its default options, or against a
%%% `gen_tcp' station that never gets through the handshake. The certificates
%%% are made once per suite: `right' is a pair that trusts each other, with a
%%% station certificate for 127.0.0.1; the one of `other_host' is for another
%%% name, and neither trusts the other pair.
-module(iec60870_client_tls_SUITE).

-include_lib("common_test/include/ct.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1,
         init_per_testcase/2, end_per_testcase/2]).
-export([works_over_tls13/1, works_over_tls12/1, fails_over_and_switches/1,
         frozen_link_fails_over/1,
         unknown_ca_refused/1, other_host_refused/1, other_host_named/1,
         weak_cipher_refused/1, client_without_certificate/1,
         client_without_certificate_tls12/1, missing_file_reported/1,
         silent_station/1, plain_station/1]).

-import(iec60870_client_test_cb, [next/0]).

-define(IP, {127, 0, 0, 1}).
-define(PARAMS, #{t1 => 5000, t2 => 2000, t3 => 20000}).
-define(OTHER_NAME, "rtu7.example").

suite() ->
    [{timetrap, {seconds, 30}}].

all() ->
    [works_over_tls13, works_over_tls12, fails_over_and_switches, frozen_link_fails_over,
     unknown_ca_refused, other_host_refused, other_host_named, weak_cipher_refused,
     client_without_certificate, client_without_certificate_tls12,
     missing_file_reported, silent_station, plain_station].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(iec60870),
    [{right, certs({iPAddress, <<127, 0, 0, 1>>})},
     {other_host, certs({dNSName, ?OTHER_NAME})} | Config].

end_per_suite(_Config) ->
    ok.

init_per_testcase(TC, Config) ->
    [{name, TC} | Config].

end_per_testcase(_TC, Config) ->
    Name = ?config(name, Config),
    _ = iec60870:stop_client(Name),
    _ = iec60870:stop_server(Name),
    ok.

%% `{StationOptions, ClientOptions}'
certs(StationName) ->
    %% The default digest is SHA-1, which TLS 1.2 peers do not accept.
    Key = [{key, {rsa, 2048, 65537}}, {digest, sha256}],
    %% The records of public_key.hrl are untyped, which our erl_opts refuse: this
    %% is a subjectAltName, not critical.
    San = {'Extension', {2, 5, 29, 17}, false, [StationName]},
    #{server_config := Station, client_config := Client} =
        public_key:pkix_test_data(
          #{server_chain => #{root => Key, intermediates => [],
                              peer => [{extensions, [San]} | Key]},
            client_chain => #{root => Key, intermediates => [], peer => Key}}),
    {Station, Client}.

%%%===================================================================
%%% Working connections
%%%===================================================================

works_over_tls13(Config) ->
    works_over('tlsv1.3', Config).

works_over_tls12(Config) ->
    works_over('tlsv1.2', Config).

works_over(Version, Config) ->
    {Station, Client} = ?config(right, Config),
    Name = ?config(name, Config),
    Port = start_server(Config, [{versions, [Version]} | Station]),
    ok = start_client(Config, [Port], Client),
    Endpoint = endpoint(Port),
    [{connected, Endpoint, {?IP, Port}}, {activated, Endpoint} | _] = until_interrogated(),
    ok = iec60870_client:test(Name, 1),
    ok = iec60870_server:update(Name, {1, 300}, #{type => m_sp_na_1, value => true}),
    {points, [{{1, 300}, #{value := true}}], #{cot := spontaneous}} = next().

fails_over_and_switches(Config) ->
    {Active, Standby, Proxies} = start_two(Config, #{}),
    ok = iec60870_client:switch(?config(name, Config), Standby),
    [{deactivated, Active}, {activated, Standby} | _] = until_interrogated(),
    ok = iec60870_test_proxy:down(maps:get(Standby, Proxies)),
    {down, Standby, _} = next(),
    {activated, Active} = next().

%% Closing a TLS connection sends something, which must not hold up the rest.
frozen_link_fails_over(Config) ->
    Name = ?config(name, Config),
    {Active, Standby, Proxies} =
        start_two(Config, #{params => #{t1 => 300, t2 => 100, t3 => 300}}),
    Sup = iec60870_registry:whereis_name({client_conn_sup, Name}),
    ok = iec60870_test_proxy:freeze(maps:get(Active, Proxies)),
    Monitors = [monitor(process, Pid) || {_, Pid, _, _} <- supervisor:which_children(Sup)],
    {down, Active, t1_timeout} = next(),
    {activated, Standby} = next(),
    receive
        {'DOWN', Mon, process, _, normal} -> true = lists:member(Mon, Monitors)
    after 2000 -> ct:fail(connection_not_closed)
    end.

%%%===================================================================
%%% Refused
%%%===================================================================

unknown_ca_refused(Config) ->
    {Station, _} = ?config(right, Config),
    {_, Client} = ?config(other_host, Config),
    Port = start_server(Config, Station),
    ok = start_client(Config, [Port], Client),
    {connect_failed, {tls_alert, {unknown_ca, _}}} = refused(Port).

%% The right CA, but a certificate issued to another station.
%% The alert depends on the OTP release: handshake_failure in 28.0.1,
%% bad_certificate in later ones. The reason is in the text.
other_host_refused(Config) ->
    {Station, Client} = ?config(other_host, Config),
    Port = start_server(Config, Station),
    ok = start_client(Config, [Port], Client),
    {connect_failed, {tls_alert, {_Alert, Text}}} = refused(Port),
    {match, _} = re:run(Text, "hostname_check_failed").

other_host_named(Config) ->
    {Station, Client} = ?config(other_host, Config),
    Port = start_server(Config, Station),
    ok = start_client(Config, [Port], [{server_name_indication, ?OTHER_NAME} | Client]),
    [_, {activated, _} | _] = until_interrogated().

%% Has forward secrecy, but is a CBC cipher: not in the client's default list.
weak_cipher_refused(Config) ->
    {Station, Client} = ?config(right, Config),
    Port = start_server(Config, [{versions, ['tlsv1.2']},
                                 {ciphers, ["ECDHE-RSA-AES256-SHA384"]} | Station]),
    ok = start_client(Config, [Port], Client),
    {connect_failed, {tls_alert, {insufficient_security, _}}} = refused(Port).

%% In TLS 1.3 the client has finished its handshake before the station sees that
%% there is no certificate, so it may have been told `connected'. It must notice
%% the refusal without waiting for a timer.
client_without_certificate(Config) ->
    {Station, Client} = ?config(right, Config),
    Port = start_server(Config, Station),
    ok = start_client(Config, [Port], without_certificate(Client)),
    Reason = case next() of
                 {connected, _, _} -> {down, _, R} = next(), R;
                 {down, _, R} -> R
             end,
    false = lists:member(Reason, [t0_timeout, t1_timeout]).

client_without_certificate_tls12(Config) ->
    {Station, Client} = ?config(right, Config),
    Port = start_server(Config, [{versions, ['tlsv1.2']} | Station]),
    ok = start_client(Config, [Port], without_certificate(Client)),
    {connect_failed, {tls_alert, _}} = refused(Port).

%% `ssl' reads it only once the TCP connection is open. It is tried again each
%% time, so it works once the file is there.
missing_file_reported(Config) ->
    File = filename:join(?config(priv_dir, Config), "missing.pem"),
    {_Listener, Port} = listen(),
    ok = start_client(Config, [Port], [{cacertfile, File}]),
    {connect_failed, {options, {cacertfile, _, {error, enoent}}}} = refused(Port),
    {connect_failed, {options, _}} = refused(Port).

%% Accepts the connection but does not answer the handshake: t0 covers this too.
silent_station(Config) ->
    {_, Client} = ?config(right, Config),
    {Listener, Port} = listen(),
    ok = start_client(Config, [Port], Client, #{params => #{t0 => 300}}),
    {ok, S} = gen_tcp:accept(Listener, 5000),
    t0_timeout = refused(Port),
    ok = until_closed(S).

%% An unencrypted station, which closes on what it cannot parse.
plain_station(Config) ->
    {_, Client} = ?config(right, Config),
    {ok, _} = iec60870:start_server(?config(name, Config),
                                    server_config({tcp, [{ip, ?IP}, {port, 0}]})),
    Port = iec60870_server:listener_port(?config(name, Config)),
    ok = start_client(Config, [Port], Client),
    {connect_failed, _} = refused(Port).

%%%===================================================================
%%% Helpers
%%%===================================================================

start_server(Config, Options) ->
    Name = ?config(name, Config),
    Transport = {tls, [{ip, ?IP}, {port, 0} | Options]},
    {ok, _} = iec60870:start_server(Name, server_config(Transport)),
    iec60870_server:listener_port(Name).

server_config(Transport) ->
    #{transport => Transport,
      common_addresses => [1],
      redundancy => #{mode => single},
      data_model => {iec60870_dm_ets,
                     #{points => [{{1, 100}, #{type => m_sp_na_1, value => true}}]}},
      callback => {iec60870_client_test_station, self()},
      params => ?PARAMS}.

start_client(Config, Ports, Options) ->
    start_client(Config, Ports, Options, #{}).

start_client(Config, Ports, Options, Overrides) ->
    Defaults = #{endpoints => [endpoint(Port) || Port <- Ports],
                 transport => {tls, Options},
                 common_addresses => [1],
                 reconnect => #{min => 200, max => 200},
                 params => ?PARAMS,
                 callback => {iec60870_client_test_cb, {endpoints, self()}}},
    {ok, _} = iec60870:start_client(?config(name, Config), maps:merge(Defaults, Overrides)),
    init = next(),
    ok.

endpoint(Port) ->
    #{host => ?IP, port => Port}.

%% Two ways to one server, each through its own proxy, both open:
%% `{Active, Standby, #{Endpoint => Proxy}}'.
start_two(Config, Overrides) ->
    {Station, Client} = ?config(right, Config),
    Port = start_server(Config, Station),
    Proxies = [begin
                   {ok, P} = iec60870_test_proxy:start_link(#{port => Port}),
                   P
               end || _ <- [1, 2]],
    Ports = [iec60870_test_proxy:port(P) || P <- Proxies],
    ok = start_client(Config, Ports, Client,
                      Overrides#{reconnect => #{min => 60000, max => 60000}}),
    Calls = until_interrogated(),
    [Active] = [E || {activated, E} <- Calls],
    [Standby] = [endpoint(P) || P <- Ports] -- [Active],
    case [E || {connected, E, _} <- Calls, E =:= Standby] of
        [Standby] -> ok;
        [] -> {connected, Standby, _} = next()
    end,
    {Active, Standby, maps:from_list(lists:zip([endpoint(P) || P <- Ports], Proxies))}.

without_certificate(Client) ->
    [{cacerts, proplists:get_value(cacerts, Client)}].

%% The reason why the connection could not be opened.
refused(Port) ->
    Endpoint = endpoint(Port),
    {down, Endpoint, Reason} = next(),
    Reason.

until_interrogated() ->
    case next() of
        {interrogation, 1, 20, ok} -> [];
        {down, _, _} = Call -> ct:fail(Call);
        Call -> [Call | until_interrogated()]
    end.

listen() ->
    {ok, L} = gen_tcp:listen(0, [binary, {ip, ?IP}, {active, false}]),
    {ok, Port} = inet:port(L),
    {L, Port}.

until_closed(S) ->
    case gen_tcp:recv(S, 0, 2000) of
        {ok, _ClientHello} -> until_closed(S);
        {error, closed} -> ok
    end.
