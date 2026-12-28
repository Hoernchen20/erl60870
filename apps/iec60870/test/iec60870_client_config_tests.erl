%%% Unit tests for the client configuration (docs/DESIGN.md section 14).
-module(iec60870_client_config_tests).

-include_lib("eunit/include/eunit.hrl").

minimal() ->
    #{endpoints => [#{host => {10, 0, 0, 5}}],
      common_addresses => [1],
      callback => {some_module, []}}.

defaults_test() ->
    ?assertEqual({ok, #{endpoints => [#{host => {10, 0, 0, 5}, port => 2404}],
                        transport => {tcp, []},
                        role => active,
                        params => #{},
                        common_addresses => [1],
                        on_activated => [interrogation],
                        interrogation_timeout => 30000,
                        command_timeout => 10000,
                        reconnect => #{min => 1000, max => 30000},
                        callback => {some_module, []}}},
                 iec60870_client_config:new(minimal())).

everything_test() ->
    Config = (minimal())#{name => rtu7,
                          endpoints => [#{host => "rtu7.example", port => 2405,
                                          local_ip => {10, 0, 0, 1}}],
                          transport => {tcp, [{buffer, 4096}]},
                          params => #{k => 6, w => 4, orig_addr => 3},
                          on_activated => [],
                          role => standby,
                          interrogation_timeout => 5000,
                          reconnect => #{max => 5000}},
    ?assertMatch({ok, #{endpoints := [#{host := "rtu7.example", port := 2405,
                                       local_ip := {10, 0, 0, 1}}],
                        transport := {tcp, [{buffer, 4096}]},
                        params := #{k := 6, w := 4, orig_addr := 3},
                        on_activated := [],
                        role := standby,
                        interrogation_timeout := 5000,
                        reconnect := #{min := 1000, max := 5000}}},
                 iec60870_client_config:new(Config)).

%% In the order given, and one server address may be there with two local ones.
several_endpoints_test() ->
    Endpoints = [#{host => {10, 0, 0, 5}, port => 2404, local_ip => {10, 0, 0, 2}},
                 #{host => {10, 0, 0, 5}, port => 2404, local_ip => {10, 0, 0, 1}},
                 #{host => {10, 0, 0, 4}, port => 2404}],
    {ok, #{endpoints := Checked}} =
        iec60870_client_config:new((minimal())#{endpoints => Endpoints}),
    ?assertEqual(Endpoints, Checked).

required_test_() ->
    [?_assertEqual({error, {missing, Key}},
                   iec60870_client_config:new(maps:remove(Key, minimal())))
     || Key <- [endpoints, common_addresses, callback]].

rejected_test_() ->
    [{lists:flatten(io_lib:format("~p", [{Key, Value}])),
      ?_assertEqual({error, {bad_value, Key, Value}},
                    iec60870_client_config:new((minimal())#{Key => Value}))}
     || {Key, Value} <-
            [{endpoints, []},
             {endpoints, [#{host => {10, 0, 0, 5}}, #{host => {10, 0, 0}}]},
             %% the same one twice, once with the default port left out
             {endpoints, [#{host => {10, 0, 0, 5}}, #{host => {10, 0, 0, 5}, port => 2404}]},
             {endpoints, #{host => {10, 0, 0, 5}}},
             {endpoints, [#{port => 2404}]},
             {endpoints, [#{host => {10, 0, 0}}]},
             {endpoints, [#{host => ""}]},
             {endpoints, [#{host => {10, 0, 0, 5}, port => 0}]},
             {endpoints, [#{host => {10, 0, 0, 5}, local_ip => "x"}]},
             {endpoints, [#{host => {10, 0, 0, 5}, prot => 2404}]},
             %% must not silently become plain TCP
             {transport, ssl},
             {transport, {tls, #{}}},
             {command_timeout, 0},
             {role, passive},
             {common_addresses, []},
             {common_addresses, [1, 1]},
             {common_addresses, [70000]},
             {common_addresses, [65535]},
             {on_activated, [clock_sync]},
             {interrogation_timeout, 0},
             {reconnect, #{min => 2000, max => 1000}},
             {reconnect, #{min => 0}},
             {reconnect, #{mix => 1}},
             {callback, some_module},
             {params, #{k => 0}},
             {params, #{t2 => 15000}},
             {params, #{coa_size => 3}},
             {params, #{orig_addr => 256}},
             {params, #{t4 => 1}}]].

tls_test() ->
    Endpoints = [#{host => {10, 0, 0, 5}}, #{host => {10, 0, 0, 5}, port => 2404}],
    {ok, #{endpoints := Checked, transport := {tls, Opts}}} =
        new_tls([{cacertfile, "ca.pem"}], #{endpoints => Endpoints}),
    ?assertEqual([19998, 2404], [Port || #{port := Port} <- Checked]),
    ?assertEqual(lists:sort(iec60870_tls:client_opts([{cacertfile, "ca.pem"}])),
                 lists:sort(Opts)).

tls_mistakes_test_() ->
    Ca = {cacerts, []},
    [?_assertEqual({error, {missing, cacertfile}}, new_tls([], #{})),
     ?_assertEqual({error, {missing, cacertfile}},
                   iec60870_client_config:new((minimal())#{transport => tls})),
     ?_assertMatch({ok, _}, new_tls([{verify, verify_none}], #{})),
     ?_assertEqual({error, {bad_value, port, 19998}}, new_tls([Ca, {port, 19998}], #{})),
     ?_assertEqual({error, {bad_value, fail_if_no_peer_cert, true}},
                   new_tls([Ca, {fail_if_no_peer_cert, true}], #{}))].

new_tls(Opts, Overrides) ->
    iec60870_client_config:new(maps:merge((minimal())#{transport => {tls, Opts}},
                                          Overrides)).

%% With one octet, 255 is the global address; anything above does not fit.
one_octet_address_test_() ->
    New = fun(Coa) -> iec60870_client_config:new(
                        (minimal())#{common_addresses => [Coa],
                                     params => #{coa_size => 1}}) end,
    [?_assertMatch({ok, _}, New(254)),
     ?_assertEqual({error, {bad_value, common_addresses, [255]}}, New(255)),
     ?_assertEqual({error, {bad_value, common_addresses, [256]}}, New(256)),
     ?_assertMatch({ok, _}, iec60870_client_config:new(
                              (minimal())#{common_addresses => [255]}))].

unknown_key_test() ->
    ?assertEqual({error, {unknown_key, common_adresses}},
                 iec60870_client_config:new((minimal())#{common_adresses => [1]})).
