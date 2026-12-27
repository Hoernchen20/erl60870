%%% TCP proxy standing in for the network between a client and a server, so a
%%% suite can break the link in ways neither end causes itself:
%%%
%%% - `cut/1'    closes every connection; new ones are accepted.
%%% - `down/1'   as `cut/1', and refuses new connections until `up/1'.
%%% - `freeze/1' passes nothing on (data or closes) while both sockets stay
%%%              open, like a dead route; `thaw/1' delivers what was held back.
%%%
%%% `local_ip' sets the source address towards the server, which a server
%%% matching redundancy groups by peer address sees instead of the client's.
-module(iec60870_test_proxy).
-behaviour(gen_server).

-export([start_link/1, port/1, cut/1, down/1, up/1, freeze/1, thaw/1, stop/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(state, {
    target           :: {inet:ip_address(), inet:port_number()},
    local_ip         :: inet:ip_address(),
    %% undefined while down
    listener         :: gen_tcp:socket() | undefined,
    port             :: inet:port_number(),
    %% each socket => the socket at the other side
    peers = #{}      :: #{gen_tcp:socket() => gen_tcp:socket()},
    frozen = false   :: boolean(),
    %% socket messages received while frozen, newest first
    held = []        :: [tuple()]
}).

start_link(#{port := _} = Opts) -> gen_server:start_link(?MODULE, Opts, []).
port(Proxy) -> gen_server:call(Proxy, port).
cut(Proxy) -> gen_server:call(Proxy, cut).
down(Proxy) -> gen_server:call(Proxy, down).
up(Proxy) -> gen_server:call(Proxy, up).
freeze(Proxy) -> gen_server:call(Proxy, freeze).
thaw(Proxy) -> gen_server:call(Proxy, thaw).
stop(Proxy) -> gen_server:stop(Proxy).

init(#{port := Port} = Opts) ->
    {ok, listen(#state{target = {maps:get(host, Opts, {127, 0, 0, 1}), Port},
                       local_ip = maps:get(local_ip, Opts, {127, 0, 0, 1}),
                       port = 0})}.

handle_call(port, _From, S) ->
    {reply, S#state.port, S};
handle_call(cut, _From, S) ->
    {reply, ok, close_all(S)};
handle_call(down, _From, #state{listener = undefined} = S) ->
    {reply, ok, S};
handle_call(down, _From, #state{listener = L} = S) ->
    ok = gen_tcp:close(L),
    {reply, ok, close_all(S#state{listener = undefined})};
handle_call(up, _From, #state{listener = undefined} = S) ->
    {reply, ok, listen(S)};
handle_call(up, _From, S) ->
    {reply, ok, S};
handle_call(freeze, _From, S) ->
    {reply, ok, S#state{frozen = true}};
handle_call(thaw, _From, #state{held = Held} = S) ->
    {reply, ok, lists:foldr(fun forward/2, S#state{frozen = false, held = []}, Held)}.

handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info({accepted, L, Client}, #state{listener = L} = S) ->
    {noreply, connect(Client, S)};
handle_info({accepted, _OldListener, Client}, S) ->
    ok = gen_tcp:close(Client),
    {noreply, S};
handle_info(Msg, #state{frozen = true, held = Held} = S) ->
    {noreply, S#state{held = [Msg | Held]}};
handle_info(Msg, S) ->
    {noreply, forward(Msg, S)}.

forward({tcp, Sock, Data}, #state{peers = Peers} = S) ->
    case Peers of
        #{Sock := Peer} -> _ = gen_tcp:send(Peer, Data), S;
        _ -> S
    end;
forward({tcp_closed, Sock}, S) ->
    close_pair(Sock, S);
forward({tcp_error, Sock, _Reason}, S) ->
    close_pair(Sock, S).

listen(#state{port = Port0} = S) ->
    {ok, L} = gen_tcp:listen(Port0, [binary, {ip, {127, 0, 0, 1}}, {active, false},
                                     {reuseaddr, true}, {nodelay, true}]),
    {ok, Port} = inet:port(L),
    Self = self(),
    _ = spawn_link(fun() -> accept_loop(L, Self) end),
    S#state{listener = L, port = Port}.

accept_loop(L, Proxy) ->
    case gen_tcp:accept(L) of
        {ok, Client} ->
            ok = gen_tcp:controlling_process(Client, Proxy),
            Proxy ! {accepted, L, Client},
            accept_loop(L, Proxy);
        {error, closed} ->
            ok
    end.

connect(Client, #state{target = {Ip, Port}, local_ip = Local, peers = Peers} = S) ->
    case gen_tcp:connect(Ip, Port, [binary, {ip, Local}, {active, true},
                                    {nodelay, true}], 1000) of
        {ok, Server} ->
            _ = inet:setopts(Client, [{active, true}]),
            S#state{peers = Peers#{Client => Server, Server => Client}};
        {error, _} ->
            ok = gen_tcp:close(Client),
            S
    end.

close_pair(Sock, #state{peers = Peers} = S) ->
    case Peers of
        #{Sock := Peer} ->
            ok = gen_tcp:close(Sock),
            ok = gen_tcp:close(Peer),
            S#state{peers = maps:without([Sock, Peer], Peers)};
        _ ->
            S
    end.

close_all(#state{peers = Peers} = S) ->
    lists:foreach(fun gen_tcp:close/1, maps:keys(Peers)),
    S#state{peers = #{}, held = []}.
