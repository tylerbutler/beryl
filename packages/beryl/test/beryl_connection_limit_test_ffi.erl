-module(beryl_connection_limit_test_ffi).
-export([measure/2, measure_checkpoint/2, recover_queue/1, no_op_turns/1,
         publish_cancellation/1, checkpoint_boundary/2, sync/1]).

-define(TIMEOUT_MS, 5000).

%% gleam_erlang 1.3.0 represents NamedSubject(Name) as {named_subject, Name}
%% and envelopes its messages as {Name, Message}. Derive the existing atom
%% from this fixture's exact PID; never resolve a potentially replaced owner.
-spec recover_queue(pid()) -> nil.
recover_queue(Pid) when is_pid(Pid) ->
    {registered_name, Name} = process_info(Pid, registered_name),
    true = is_atom(Name),
    Pid ! {Name, {recover_queue, {named_subject, Name}}},
    %% Same-sender system request is handled between actor turns, after the
    %% recovery message. Failures and timeouts deliberately fail the test.
    sync(Pid).

%% Missing reservations deliberately exercise no-op actor turns. Use only
%% with rate limiting disabled, so Sweep does not schedule another timer.
-spec no_op_turns(pid()) -> nil.
no_op_turns(Pid) when is_pid(Pid) ->
    {registered_name, Name} = process_info(Pid, registered_name),
    true = is_atom(Name),
    Subject = {named_subject, Name},
    Ref = make_ref(),
    Token = 'rasa@atomic':new(),
    0 = 'rasa@atomic':exchange(Token, 2),
    Pid ! {Name, {release, Ref}},
    Pid ! {Name, {complete, Ref, Token}},
    Pid ! {Name, {sweep, Subject}},
    sync(Pid).

%% Test-only inspection of the exact five-field Gleam Permit representation.
%% Simulate interruption after durable publication, before Gleam changes the
%% authoritative atomic status or notifies the limiter. Do not coerce fields.
-spec publish_cancellation(
    {permit, term(), reference(), 'rasa@atomic':atomic(), ets:table()}
) -> nil.
publish_cancellation({permit, _Limiter, Ref, Token, Cancellations}) ->
    {ok, true} = beryl_connection_limit_ffi:cancel(Cancellations, Ref, Token),
    nil.

%% Settle this caller's preceding fixture messages outside the trace window.
%% This is not a barrier for messages sent by unrelated processes.
-spec sync(pid()) -> nil.
sync(Pid) when is_pid(Pid) ->
    _ = sys:get_state(Pid, 1000),
    nil.

%% The fixture killed the worker, claimed its private checkpoint, and now
%% owns it. Simulate only the interrupted row/token boundary, leaving rate
%% history and all other rows unchanged. Unexpected fixture shapes fail.
-spec checkpoint_boundary(ets:table(), binary()) -> nil.
checkpoint_boundary(Table, Mode) ->
    Owner = self(),
    Owner = ets:info(Table, owner),
    private = ets:info(Table, protection),
    case Mode of
        <<"invalid_marker">> ->
            true = ets:insert(Table, {checkpoint_ready, {saved_bucket, nil}});
        <<"invalid_row">> ->
            true = ets:insert(Table, {{bucket_key, <<"bad">>}, ready});
        _ ->
            {Status, Remove} = case Mode of
                <<"pending_before_row">> -> {0, true};
                <<"pending_after_row">> -> {0, false};
                <<"cancelled_before_delete">> -> {2, false};
                <<"cancelled_after_delete">> -> {2, true}
            end,
            [{Key, Token}] = [
                {Key, Token}
                || {Key = {reservation_key, _Ref},
                    {saved_reservation, {reservation, _IP, _Owner, _Monitor, Token}}}
                    <- ets:tab2list(Table)
            ],
            _Previous = 'rasa@atomic':exchange(Token, Status),
            case Remove of
                true -> true = ets:delete(Table, Key);
                false -> ok
            end
    end,
    nil.

%% Count checkpoint mutation attempts and the largest inserted value in words.
%% Only the exact limiter is traced. Full call arguments are needed for size;
%% use this with the bounded per-row checkpoint, not a full-state baseline.
%% The action runs in the Gleam caller; its preceding Release messages are
%% ordered by sync before disabling tracing. Unrelated senders need their own
%% acknowledgement in Action. No trace messages reach the caller's mailbox.
-spec measure_checkpoint(pid(), fun(() -> nil)) ->
    {non_neg_integer(), non_neg_integer(), non_neg_integer()}.
measure_checkpoint(Pid, Action) when is_pid(Pid), is_function(Action, 0) ->
    nil = sync(Pid),
    {Collector, Monitor} = spawn_monitor(fun() -> collect_checkpoint_session(Pid) end),
    try
        Session = trace:session_create(?MODULE, Collector, []),
        try
            1 = trace:function(
                Session, {beryl_heirloom_ffi, insert, 3}, true, [local]),
            1 = trace:function(
                Session, {beryl_connection_limit_ffi, remove_checkpoint_entry, 2},
                true, [local]),
            1 = trace:process(Session, Pid, true, [call]),
            nil = Action(),
            nil = sync(Pid),
            1 = trace:process(Session, Pid, false, [call]),
            Collector ! {finish, Session},
            receive
                {'DOWN', Monitor, process, Collector, {measurement, Counts}} ->
                    Counts;
                {'DOWN', Monitor, process, Collector, Reason} ->
                    erlang:error({checkpoint_trace_failed, Reason})
            after ?TIMEOUT_MS ->
                erlang:error(checkpoint_trace_timeout)
            end
        after
            trace:session_destroy(Session)
        end
    after
        exit(Collector, kill),
        erlang:demonitor(Monitor, [flush])
    end.

collect_checkpoint_session(Pid) ->
    receive
        {finish, Session} ->
            Delivery = trace:delivered(Session, Pid),
            collect_checkpoint(Pid, Delivery, 0, 0, 0)
    end.

collect_checkpoint(Pid, Delivery, Writes, Deletes, Largest) ->
    receive
        {trace, Pid, call, {beryl_heirloom_ffi, insert, [_Table, _Key, Value]}} ->
            Words = erts_debug:flat_size(Value),
            collect_checkpoint(Pid, Delivery, Writes + 1, Deletes, max(Largest, Words));
        {trace, Pid, call,
            {beryl_connection_limit_ffi, remove_checkpoint_entry, [_Table, _Key]}} ->
            collect_checkpoint(Pid, Delivery, Writes, Deletes + 1, Largest);
        {trace_delivered, Pid, Delivery} ->
            exit({measurement, {Writes, Deletes, Largest}})
    end.

%% Action runs in the calling Gleam test. It must finish with a synchronous
%% capped Acquire on this same limiter, ordering all preceding test work.
%% Counts include that barrier's calls and every reservation_token_active/1
%% call (including the direct Acquire check), not just holder traversal.
%% The raw tuple matches #(Int, Int); setup/action/trace failures fail the test.
-spec measure(pid(), fun(() -> term())) ->
    {non_neg_integer(), non_neg_integer()}.
measure(Pid, Action) when is_pid(Pid), is_function(Action, 0) ->
    %% OTP trace messages contain no session identifier. A private tracer
    %% mailbox isolates this session without draining the calling test's mail.
    {Collector, Monitor} = spawn_monitor(fun() -> collect_session(Pid) end),
    try
        Session = trace:session_create(?MODULE, Collector, []),
        try
            1 = trace:function(
                Session, {'beryl@connection_limit', persist, 1}, true, [local]),
            %% Each token check calls atomic.get, hence this exported FFI.
            %% The private reservation_token_active/1 may be optimized away.
            1 = trace:function(
                Session, {rasa_ffi, atomics_get, 1}, true, [local]),
            %% Do not copy checkpoint state or atomic handles into trace mail.
            1 = trace:process(Session, Pid, true, [call, arity]),
            _ = Action(),
            %% Freeze the counting window before requesting trace delivery.
            1 = trace:process(Session, Pid, false, [call]),
            Collector ! {finish, Session},
            receive
                {'DOWN', Monitor, process, Collector, {measurement, Counts}} ->
                    Counts;
                {'DOWN', Monitor, process, Collector, Reason} ->
                    erlang:error({connection_limit_trace_failed, Reason})
            after ?TIMEOUT_MS ->
                erlang:error(connection_limit_trace_timeout)
            end
        after
            trace:session_destroy(Session)
        end
    after
        %% Also runs when session setup fails or Action's assertions throw.
        %% All late trace/delivery messages belong to the private collector.
        exit(Collector, kill),
        erlang:demonitor(Monitor, [flush])
    end.

collect_session(Pid) ->
    receive
        {finish, Session} ->
            Delivery = trace:delivered(Session, Pid),
            collect(Pid, Delivery, 0, 0)
    end.

collect(Pid, Delivery, PersistCalls, HolderChecks) ->
    receive
        {trace, Pid, call, {'beryl@connection_limit', persist, 1}} ->
            collect(Pid, Delivery, PersistCalls + 1, HolderChecks);
        {trace, Pid, call, {rasa_ffi, atomics_get, 1}} ->
            collect(Pid, Delivery, PersistCalls, HolderChecks + 1);
        {trace_delivered, Pid, Delivery} ->
            %% Use the correlated monitor as the sole reply channel.
            exit({measurement, {PersistCalls, HolderChecks}})
    end.
