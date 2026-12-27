%%% The link-failure proxy itself, against a plain TCP socket pair: the
%%% failover suites are only as trustworthy as the failures it produces.
-module(iec60870_test_proxy_SUITE).

-include_lib("common_test/include/ct.hrl").

-export([suite/0, all/0, init_per_testcase/2, end_per_testcase/2]).
-export([forwards_both_ways/1, uses_local_ip/1, cut_closes_but_accepts/1,
         down_refuses_until_up/1, freeze_holds_data_until_thaw/1]).

suite() ->
    [{timetrap, {seconds, 15}}].

all() ->
    [forwards_both_ways, uses_local_ip, cut_closes_but_accepts,
     down_refuses_until_up, freeze_holds_data_until_thaw].

init_per_testcase(_TC, Config) ->
    {ok, L} = gen_tcp:listen(0, [binary, {ip, {127, 0, 0, 1}}, {active, false}]),
    {ok, Port} = inet:port(L),
    {ok, Proxy} = iec60870_test_proxy:start_link(#{port => Port,
                                                   local_ip => {127, 0, 0, 2}}),
    [{listener, L}, {proxy, Proxy} | Config].

end_per_testcase(_TC, _Config) ->
    ok.

forwards_both_ways(Config) ->
    {Client, Server} = pair(Config),
    ok = gen_tcp:send(Client, <<"ping">>),
    {ok, <<"ping">>} = gen_tcp:recv(Server, 4, 1000),
    ok = gen_tcp:send(Server, <<"pong">>),
    {ok, <<"pong">>} = gen_tcp:recv(Client, 4, 1000),
    ok = gen_tcp:close(Client),
    {error, closed} = gen_tcp:recv(Server, 0, 1000).

uses_local_ip(Config) ->
    {_Client, Server} = pair(Config),
    {ok, {{127, 0, 0, 2}, _}} = inet:peername(Server).

cut_closes_but_accepts(Config) ->
    {Client, Server} = pair(Config),
    ok = iec60870_test_proxy:cut(?config(proxy, Config)),
    {error, closed} = gen_tcp:recv(Client, 0, 1000),
    {error, closed} = gen_tcp:recv(Server, 0, 1000),
    {_, _} = pair(Config).

down_refuses_until_up(Config) ->
    Proxy = ?config(proxy, Config),
    {Client, _Server} = pair(Config),
    ok = iec60870_test_proxy:down(Proxy),
    {error, closed} = gen_tcp:recv(Client, 0, 1000),
    {error, econnrefused} = connect(Config),
    ok = iec60870_test_proxy:up(Proxy),
    {_, _} = pair(Config).

freeze_holds_data_until_thaw(Config) ->
    Proxy = ?config(proxy, Config),
    {Client, Server} = pair(Config),
    ok = iec60870_test_proxy:freeze(Proxy),
    ok = gen_tcp:send(Client, <<"one">>),
    ok = gen_tcp:send(Client, <<"two">>),
    {error, timeout} = gen_tcp:recv(Server, 0, 200),
    {error, timeout} = gen_tcp:recv(Client, 0, 0),
    ok = iec60870_test_proxy:thaw(Proxy),
    {ok, <<"onetwo">>} = gen_tcp:recv(Server, 6, 1000).

pair(Config) ->
    {ok, Client} = connect(Config),
    {ok, Server} = gen_tcp:accept(?config(listener, Config), 1000),
    {Client, Server}.

connect(Config) ->
    gen_tcp:connect({127, 0, 0, 1}, iec60870_test_proxy:port(?config(proxy, Config)),
                    [binary, {active, false}], 1000).
