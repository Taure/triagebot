-module(triagebot_app).
-moduledoc false.

-behaviour(application).

-export([start/2, prep_stop/1, stop/1]).

start(_StartType, _StartArgs) ->
    ok = triagebot_config:setup(),
    maybe_start_metrics_listener(),
    triagebot_sup:start_link().

%% OTP stops triagebot before nova, so without this its tree is gone while Nova still
%% accepts requests. Only on node shutdown: `nova:drain/0` leaves the listeners
%% stopped, which would break a suite that stops and restarts triagebot.
-spec prep_stop(term()) -> term().
prep_stop(State) ->
    case init:get_status() of
        {stopping, _} -> ok = nova:drain();
        _ -> ok
    end,
    State.

stop(_State) ->
    ok.

maybe_start_metrics_listener() ->
    case triagebot_config:metrics_port() of
        undefined ->
            ok;
        Port when is_integer(Port) ->
            {ok, _} = gakudan_metrics:start_listener(Port),
            ok
    end.
