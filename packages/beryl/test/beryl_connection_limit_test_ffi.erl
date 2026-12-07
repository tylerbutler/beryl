-module(beryl_connection_limit_test_ffi).
-export([measure/2, recover_queue/1, no_op_turns/1, publish_cancellation/1, sync/1]).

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
