-module(beryl_timer_test_ffi).
-export([with_timer_trace/2, next_timer/3, next_presence_timer/3, pending_timer/1,
         deadline_barrier/2, queued_tick_count/3, queued_presence_tick_count/3,
         trace_caller_exit_cleanup/0]).

-define(TIMER_MFA, {'gleam@erlang@process', send_after, 3}).

-type subject() :: {subject, pid(), term()} | {named_subject, atom()}.

%% Only for an isolated test VM, with no concurrent/nested trace scopes.
%% Trace an already-started actor BEFORE triggering the scheduling turn.
%% The caller is the tracer, never the tracee; this scope owns no actors or
%% timers. Gleam send_after arguments are [Subject, Delay, Message], and its
%% return is the native reference, not a wrapper or reconstructed Subject.
%% OTP 27+ sessions own all trace settings. Only this caller holds the session
%% handle: caller death releases it and cleans settings even if after cannot run.
-spec with_timer_trace(pid(), fun(() -> A)) -> A.
with_timer_trace(Pid, Action)
        when is_pid(Pid), Pid =/= self(), node(Pid) =:= node(),
             is_function(Action, 0) ->
    {module, 'gleam@erlang@process'} =
        code:ensure_loaded('gleam@erlang@process'),
    {flags, []} = erlang:trace_info(Pid, flags),
    {traced, false} = erlang:trace_info(?TIMER_MFA, traced),
    Session = trace:session_create(beryl_timer_test, self(), []),
    try
        1 = trace:function(Session, ?TIMER_MFA,
                           [{'_', [], [{return_trace}]}], [local]),
        1 = trace:process(Session, Pid, true, [call]),
        Action()
    after
        true = trace:session_destroy(Session),
        Barrier = trace:delivered(Session, Pid),
        receive
            {trace_delivered, Pid, Barrier} -> drain_trace(Pid)
        after 1000 ->
            error({timer_trace_cleanup_timeout, Pid})
        end
    end.

%% Native self-check for the isolated-caller timeout path. The killed tracer's
%% after cannot run; its DOWN must precede checking cleanup and a fresh scope.
%% No strong session handle escapes the killed caller.
-spec trace_caller_exit_cleanup() -> nil.
trace_caller_exit_cleanup() ->
    {module, 'gleam@erlang@process'} =
        code:ensure_loaded('gleam@erlang@process'),
    [] = trace:session_info(?TIMER_MFA),
    {Pid, ActorMonitor} = spawn_monitor(fun trace_fixture/0),
    try
        {Caller, CallerMonitor} = spawn_monitor(fun() ->
            with_timer_trace(Pid, fun() ->
                [_] = trace:session_info(?TIMER_MFA),
                exit(self(), kill)
            end)
        end),
        receive
            {'DOWN', CallerMonitor, process, Caller, killed} -> ok;
            {'DOWN', CallerMonitor, process, Caller, Reason} ->
                error({timer_trace_caller_exit, Reason})
        after 1000 ->
            exit(Caller, kill),
            receive
                {'DOWN', CallerMonitor, process, Caller, _} -> ok
            after 1000 -> error(timer_trace_caller_cleanup_timeout)
            end,
            error(timer_trace_caller_exit_timeout)
        end,
        [] = trace:session_info(?TIMER_MFA),
        [] = trace:session_info(Pid),
        {traced, false} = erlang:trace_info(?TIMER_MFA, traced),
        {flags, []} = erlang:trace_info(Pid, flags),
        Subject = {subject, Pid, make_ref()},
        nil = with_timer_trace(Pid, fun() ->
            Pid ! {schedule, Subject, 60000, work_recovery_tick},
            {ok, {Subject, Timer, 60000}} =
                next_timer(Pid, work_recovery_tick, 1000),
            false =/= erlang:cancel_timer(Timer) orelse error(timer_already_expired),
            nil
        end),
        [] = trace:session_info(?TIMER_MFA),
        [] = trace:session_info(Pid),
        nil
    after
        exit(Pid, kill),
        receive
            {'DOWN', ActorMonitor, process, Pid, _} -> ok
        after 1000 -> error(timer_trace_actor_cleanup_timeout)
        end
    end.

trace_fixture() ->
    receive
        {schedule, Subject, Delay, Message} ->
            'gleam@erlang@process':send_after(Subject, Delay, Message),
            trace_fixture()
    end.

drain_trace(Pid) ->
    receive
        {trace, Pid, call, {'gleam@erlang@process', send_after, [_, _, _]}} ->
            drain_trace(Pid);
        {trace, Pid, return_from, ?TIMER_MFA, _} ->
            drain_trace(Pid)
    after 0 -> ok
    end.

%% Consume call/return pairs in order, INCLUDING calls for other messages:
%% selecting only a matching call could pair it with an earlier timer's Ref.
%% A timeout is terminal for this actor's capture stream; leave the scope
%% rather than retrying after a possibly consumed call without its return.
-spec next_timer(pid(), term(), non_neg_integer()) ->
    {ok, {subject(), reference(), non_neg_integer()}} | {error, nil}.
next_timer(Pid, Message, Timeout) when is_pid(Pid), is_integer(Timeout), Timeout >= 0 ->
    next_call(Pid, Message, deadline(Timeout)).

-spec next_presence_timer(pid(), binary(), non_neg_integer()) ->
    {ok, {subject(), reference(), non_neg_integer()}} | {error, nil}.
next_presence_timer(Pid, KindString, Timeout) ->
    next_timer(Pid, tick_message(KindString), Timeout).

next_call(Pid, Message, Deadline) ->
    receive
        {trace, Pid, call,
         {'gleam@erlang@process', send_after, [Subject, Delay, Sent]}} ->
            receive
                {trace, Pid, return_from, ?TIMER_MFA, TimerRef}
                        when is_reference(TimerRef) ->
                    case Sent =:= Message of
                        true -> {ok, {Subject, TimerRef, Delay}};
                        false -> next_call(Pid, Message, Deadline)
                    end
            after remaining(Deadline) -> {error, nil}
            end
    after remaining(Deadline) -> {error, nil}
    end.

-spec pending_timer(reference()) -> boolean().
pending_timer(TimerRef) when is_reference(TimerRef) ->
    erlang:read_timer(TimerRef) =/= false.

%% Does not cancel timers or consume any mailbox messages. false means the
%% timer is no longer active (expired OR cancelled), not a delivery barrier.
%% The fixture must keep the captured timer uncancelled when proving expiry.
-spec deadline_barrier(reference(), non_neg_integer()) ->
    {ok, nil} | {error, nil}.
deadline_barrier(TimerRef, Timeout)
        when is_reference(TimerRef), is_integer(Timeout), Timeout >= 0 ->
    await_deadline(TimerRef, deadline(Timeout)).

await_deadline(TimerRef, Deadline) ->
    case erlang:read_timer(TimerRef) of
        false -> {ok, nil};
        TimeLeft ->
            case remaining(Deadline) of
                0 -> {error, nil};
                Budget ->
                    receive after min(Budget, min(10, max(1, TimeLeft))) -> ok end,
                    await_deadline(TimerRef, Deadline)
            end
    end.

%% Non-consuming snapshot. Suspend Pid externally for a stable count.
%% Count only the exact native envelope, for named or pinned Subjects; a
%% dead target is a fixture failure, not an empty mailbox.
-spec queued_tick_count(pid(), subject(), term()) -> non_neg_integer().
queued_tick_count(Pid, {subject, _Owner, Tag}, Message) ->
    count_envelope(Pid, {Tag, Message});
queued_tick_count(Pid, {named_subject, Name}, Message) when is_atom(Name) ->
    count_envelope(Pid, {Name, Message}).

-spec queued_presence_tick_count(pid(), subject(), binary()) -> non_neg_integer().
queued_presence_tick_count(Pid, Subject, KindString) ->
    queued_tick_count(Pid, Subject, tick_message(KindString)).

-spec tick_message(binary()) ->
    broadcast_tick | work_recovery_tick | retirement_tick.
tick_message(<<"broadcast">>) -> broadcast_tick;
tick_message(<<"recovery">>) -> work_recovery_tick;
tick_message(<<"retirement">>) -> retirement_tick.

count_envelope(Pid, Envelope) ->
    {messages, Messages} = process_info(Pid, messages),
    length([ok || Queued <- Messages, Queued =:= Envelope]).

deadline(Timeout) ->
    erlang:monotonic_time(millisecond) + Timeout.

remaining(Deadline) ->
    max(0, Deadline - erlang:monotonic_time(millisecond)).
