-module(iec60870_endpoint).
-moduledoc """
Which connection of a client's redundancy group to start, and how long to wait
before opening one again (`docs/DESIGN.md` section 14). Pure; connecting,
supervising and the STARTDT itself are the caller's job.
""".

-export([choose/3, backoff/3]).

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

-doc """
How long to wait before reconnecting, in milliseconds: `{Wait, NextDelay}`.
`Delay` is `min` at first and the `NextDelay` of the previous call after that,
so the wait doubles up to `max`.

`StableMs` is how long the lost connection had been in its last state, either
data transfer started or standing by; 0 if it never opened or was lost while
STARTDT was unconfirmed. Only one that lasted at least `max` resets the delay:
a station that closes each connection soon after STARTDT, for example because
another controlling station takes over, must not be hammered.
""".
-spec backoff(Delay, StableMs :: non_neg_integer(), Limits) -> {Delay, Delay} when
      Delay :: pos_integer(),
      Limits :: #{min := pos_integer(), max := pos_integer()}.
backoff(_Delay, StableMs, #{min := Min, max := Max}) when StableMs >= Max ->
    {Min, min(2 * Min, Max)};
backoff(Delay, _StableMs, #{max := Max}) ->
    {Delay, min(2 * Delay, Max)}.
