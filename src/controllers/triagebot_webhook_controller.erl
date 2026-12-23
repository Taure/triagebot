-module(triagebot_webhook_controller).
-moduledoc """
Nova controller for GitHub webhook deliveries.

Reads the raw body (needed for HMAC), verifies the signature against the
configured shared secret, parses the event, and hands off to
`triagebot_runner` for async processing.

Returns:
- 202 Accepted on a verified, supported event.
- 200 OK on a verified-but-unsupported event (we won't process it but
  GitHub shouldn't retry).
- 401 Unauthorized if the signature doesn't match.
- 400 Bad Request on malformed payloads.

Nova's `handle_status` does not accept a trailing `Req` in 3-tuple form;
that slot is `ExtraHeaders :: map()`. We use the bare `{status, Code}`
form to let Nova render with its own Req.
""".

-include_lib("kernel/include/logger.hrl").

-export([github_event/1]).

github_event(Req) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req),
    Sig = header(~"x-hub-signature-256", Req1),
    EventType = header(~"x-github-event", Req1),
    Delivery = header(~"x-github-delivery", Req1),
    Secret = triagebot_config:webhook_secret(),
    Valid =
        try
            gakudan_tickets_github:verify_signature(Secret, Sig, Body)
        catch
            Class:Reason:Stack ->
                ?LOG_ERROR(#{
                    event => verify_signature_crashed,
                    class => Class,
                    reason => Reason,
                    stacktrace => Stack,
                    delivery => Delivery,
                    github_event => EventType,
                    sig_byte_size => byte_size(Sig),
                    secret_byte_size => byte_size(Secret),
                    body_byte_size => byte_size(Body)
                }),
                false
        end,
    case Valid of
        false ->
            ?LOG_WARNING(#{
                event => webhook_signature_invalid,
                delivery => Delivery,
                github_event => EventType,
                secret_byte_size => byte_size(Secret),
                secret_fingerprint => fingerprint(Secret),
                body_byte_size => byte_size(Body),
                body_fingerprint => fingerprint(Body)
            }),
            {status, 401};
        true ->
            handle_verified(EventType, Body, Delivery)
    end.

%% First 8 hex chars of SHA-256(Bin). Lets us compare two binaries for
%% equality without leaking the underlying bytes.
header(Name, Req) ->
    case cowboy_req:header(Name, Req) of
        undefined -> ~"";
        Value -> Value
    end.

fingerprint(B) when is_binary(B) ->
    H = crypto:hash(sha256, B),
    binary:part(hex(H), 0, 8).

hex(Bin) ->
    iolist_to_binary([io_lib:format("~2.16.0b", [B]) || <<B>> <= Bin]).

handle_verified(EventType, Body, Delivery) ->
    case gakudan_tickets_github:parse_webhook(EventType, Body) of
        {ok, {Event, Ticket}} ->
            ?LOG_INFO(#{
                event => webhook_received,
                github_event => EventType,
                action => Event,
                delivery => Delivery,
                ticket_id => maps:get(id, Ticket)
            }),
            ok = triagebot_runner:dispatch(Event, Ticket),
            {status, 202};
        {error, {unsupported_event, _}} ->
            ?LOG_INFO(#{
                event => webhook_unsupported,
                github_event => EventType,
                delivery => Delivery
            }),
            {status, 200};
        {error, Reason} ->
            ?LOG_WARNING(#{
                event => webhook_bad_payload,
                reason => Reason,
                delivery => Delivery
            }),
            {status, 400}
    end.
