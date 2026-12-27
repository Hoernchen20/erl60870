-module(iec60870_endpoint).
-moduledoc """
Which connection of a client's redundancy group to start (`docs/DESIGN.md`
section 14). Pure; connecting, supervising and the STARTDT itself are the
caller's job.
""".

-export([choose/3]).

-doc """
Choose the endpoint to send STARTDT on when none is started.

`Order` holds all endpoints as configured, `Healthy` those with an open
connection, `Last` the one started, or tried, most recently (`undefined` at
the start). The search begins after `Last` and wraps around, so `Last` itself
comes only when no other endpoint is healthy: a station that accepts
connections but never confirms STARTDT must not keep the client from the others.

There is no preference for the first endpoint beyond the initial choice, hence
no automatic failback.
""".
-spec choose([Endpoint], [Endpoint], Endpoint | undefined) -> {ok, Endpoint} | none.
choose(Order, Healthy, Last) ->
    Candidates = case lists:splitwith(fun(E) -> E =/= Last end, Order) of
                     {Before, [Last | After]} -> After ++ Before ++ [Last];
                     {Order, []} -> Order
                 end,
    case [E || E <- Candidates, lists:member(E, Healthy)] of
        [Endpoint | _] -> {ok, Endpoint};
        [] -> none
    end.
