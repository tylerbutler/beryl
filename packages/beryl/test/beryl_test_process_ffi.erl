-module(beryl_test_process_ffi).
-export([limit_schedulers/1, mailbox_length/1, queue_memory_evidence/0,
         with_suspended/2, recovery_wake_counts/1,
         queue_call_lifecycle/0, publication_cleanup_races/0,
         stale_lifecycle_signals/3, monitored_by_count/1, monitor_count/1,
         suspend_process/1, resume_process/1, socket_queue/2,
         socket_actor/2, worker_report_pending/3, queue_ledger_bytes/1,
         socket_subject/2, socket_shutdown_snapshot/2,
         awaiting_stopping_worker/1, socket_control_counts/2]).

queue_ledger_bytes({Table, _, _, _, _, _, _}) ->
    [{state, State}] = ets:lookup(Table, state),
    erlang:external_size(maps:without([version, registry_epoch], State)).

limit_schedulers(Maximum) ->
    Online = erlang:system_info(schedulers_online),
    _ = erlang:system_flag(schedulers_online, min(Online, Maximum)),
    nil.

socket_queue(Router, SocketId) ->
    {registered_name, Name} = process_info(Router, registered_name),
    {ok, {Table, Router, _, _, _, _, _}} = beryl_work_queue_ffi:lookup(Name),
    [{{target, SocketId}, _Incarnation, Queue, _Status}] =
        ets:lookup(Table, {target, SocketId}),
    Queue.

socket_actor(Router, SocketId) ->
    {_, Owner, _, _, _, _, _} = socket_queue(Router, SocketId),
    Owner.

%% Regression-only inspection. Layout mismatches, missing actors, process exits
%% and system-message timeouts are test failures, not empty snapshots.
%% timer_subject is appended after role at element 25: earlier indices stay fixed.
runtime_state(Pid) ->
    State = sys:get_state(Pid, 1000),
    true = is_tuple(State)
        andalso tuple_size(State) =:= 26
        andalso element(1, State) =:= state,
    State.

%% Return the real Subject from SocketActorRef, never a reconstructed subject
%% or an identity conversion of a private record into an invented Gleam type.
-spec socket_subject(pid(), binary()) -> {subject, pid(), reference()}.
socket_subject(Router, SocketId) when is_binary(SocketId) ->
    State = runtime_state(Router),
    {router_role, Actors, Monitors, _StopReply, _StopFinalized} =
        element(25, State),
    true = is_map(Actors) andalso is_map(Monitors),
    {socket_actor_ref, Subject, Pid, ActorMonitor, AdmissionMonitor,
     _Admission, Close, _Queue, _Topics, _ConnectedAt} = maps:get(SocketId, Actors),
    true = is_pid(Pid) andalso is_reference(ActorMonitor)
        andalso is_reference(AdmissionMonitor) andalso is_function(Close, 0),
    {subject, Pid, Tag} = Subject,
    true = is_reference(Tag),
    Subject.

%% sys:get_state is a between-turn barrier: observing WorkerWait here proves
%% the actor has actually parked, rather than merely entered on_terminate.
%% Do not use this once synchronous stopping wait has begun; it cannot reply
%% to system messages until that turn finishes.
-spec socket_shutdown_snapshot(pid(), binary()) ->
    {boolean(), non_neg_integer(), boolean()}.
socket_shutdown_snapshot(SocketPid, SocketId) when is_binary(SocketId) ->
    State = runtime_state(SocketPid),
    Suspended = element(20, State),
    Queued = element(21, State),
    Stopping = element(23, State),
    true = is_map(Suspended) andalso is_map(Queued) andalso is_boolean(Stopping),
    IsWorkerWait = case maps:find(SocketId, Suspended) of
        {ok, {suspension, {worker_wait, _Topic, _Worker, _JoinRef,
                          _Reason, _Continuation}, _Timer, _Stack}} -> true;
        {ok, {suspension, {presence_wait, _OperationId, _Operation},
              _Timer, _Stack}} -> false;
        error -> false
    end,
    {IsWorkerWait, length(maps:get(SocketId, Queued, [])), Stopping}.

%% One bounded-depth VM stack sample, no sleeps or internal polling. The
%% caller owns the polling deadline and worker gate. A dead actor is not
%% waiting; observing true is only a point-in-time scheduling observation.
-spec awaiting_stopping_worker(pid()) -> boolean().
awaiting_stopping_worker(SocketPid) ->
    case process_info(SocketPid, current_stacktrace) of
        {current_stacktrace, Stack} ->
            lists:any(fun
                ({'beryl@runtime', await_worker_message, 4, _Location}) -> true;
                (_) -> false
            end, Stack);
        undefined -> false
    end.

%% Inspect without consuming. Only the exact socket Subject tag and the two
%% nullary runtime control constructors count; unrelated mailbox traffic does
%% not. The caller must suspend the actor if it needs stable mailbox counts.
-spec socket_control_counts(pid(), {subject, pid(), reference()}) ->
    {non_neg_integer(), non_neg_integer()}.
socket_control_counts(SocketPid, {subject, SocketPid, Tag})
        when is_reference(Tag) ->
    {messages, Messages} = process_info(SocketPid, messages),
    lists:foldl(fun
        ({MessageTag, work_available}, {Wakes, Ticks}) when MessageTag =:= Tag ->
            {Wakes + 1, Ticks};
        ({MessageTag, work_recovery_tick}, {Wakes, Ticks}) when MessageTag =:= Tag ->
            {Wakes, Ticks + 1};
        (_, Counts) -> Counts
    end, {0, 0}, Messages).

worker_report_pending(Router, SocketId, Worker) ->
    {Table, _, _, _, _, _, _} = socket_queue(Router, SocketId),
    [{state, #{leases := Leases}}] = ets:lookup(Table, state),
    lists:any(fun
        ({pending, _, _, {worker_report, _, _, ReportWorker, _, _}})
                when ReportWorker =:= Worker -> true;
        (_) -> false
    end, maps:values(Leases)).

stale_lifecycle_signals(Router, SocketId, OldActor) ->
    {registered_name, Name} = process_info(Router, registered_name),
    Router ! {Name, {index_join, SocketId, OldActor, <<"room:ghost">>}},
    Router ! {Name, {index_leave, SocketId, OldActor, <<"room:a">>}},
    Router ! {Name, {socket_closed, SocketId, OldActor}},
    Parent = self(),
    Tag = make_ref(),
    Router ! {Name, {get_stats, fun(Stats) -> Parent ! {Tag, Stats}, nil end}},
    receive
        {Tag, {stats_snapshot, 1, 1, 1}} -> nil;
        {Tag, Other} -> error({stale_lifecycle_changed_replacement, Other})
    after 1000 -> error(stale_lifecycle_barrier_timeout)
    end.

with_suspended(Pid, Action) ->
    true = erlang:suspend_process(Pid),
    try Action()
    after erlang:resume_process(Pid)
    end.

%% Call from with_isolated_caller with a fresh, idle router whose queue admits
%% eight stats requests. The caller owns app shutdown; this helper always
%% resumes the router and removes its private reply alias and monitor.
recovery_wake_counts(Router) ->
    {registered_name, Name} = process_info(Router, registered_name),
    %% Queue wakes use the actor-published PID subject, not the named ingress.
    {ok, {{subject, Router, WakeTag}, Router}} = beryl_endpoint_ffi:lookup(Name),
    true = is_reference(WakeTag),
    {ok, Queue = {_, Router, _, _, _, _, _}} =
        beryl_work_queue_ffi:lookup(Name),
    Alias = erlang:alias(),
    Tag = make_ref(),
    Monitor = erlang:monitor(process, Router),
    try
        with_suspended(Router, fun() ->
            {ok, {occupancy, router_queue, 0, 0, _, _, _, _, _, _, _}} =
                beryl_work_queue_ffi:snapshot(Queue),
            0 = work_available_count(Router, WakeTag),
            lists:foreach(fun(_) ->
                Router ! {Name, work_recovery_tick}
            end, lists:seq(1, 4)),
            lists:foreach(fun(Index) ->
                Reply = fun(_) ->
                    Count = work_available_count(self(), WakeTag),
                    Alias ! {Tag, Index, Count},
                    nil
                end,
                {ok, _} = beryl_work_queue_ffi:publish_value(
                    Queue, {get_stats, Reply})
            end, lists:seq(1, 8)),
            %% All publications share the real queue's single notification.
            1 = work_available_count(Router, WakeTag)
        end),
        Deadline = erlang:monotonic_time(millisecond) + 1000,
        Counts = [receive
            {Tag, Index, Count} when is_integer(Count), Count >= 0 -> Count;
            {'DOWN', Monitor, process, Router, Reason} ->
                error({recovery_wake_router_down, Reason})
        after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
            error({recovery_wake_reply_timeout, Index})
        end || Index <- lists:seq(1, 8)],
        %% The final request's continuation was queued before its reply.
        %% This raw barrier therefore observes its reservation released.
        Router ! {Name, {get_stats, fun(_) ->
            Alias ! {Tag, barrier}, nil
        end}},
        receive
            {Tag, barrier} -> ok;
            {'DOWN', Monitor, process, Router, Reason} ->
                error({recovery_wake_router_down, Reason})
        after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
            error(recovery_wake_barrier_timeout)
        end,
        {ok, {occupancy, router_queue, 0, 0, _, _, _, _, _, _, _}} =
            beryl_work_queue_ffi:snapshot(Queue),
        Counts
    after
        erlang:unalias(Alias),
        erlang:demonitor(Monitor, [flush]),
        flush_recovery_wake_replies(Tag)
    end.

work_available_count(Pid, WakeTag) ->
    {messages, Messages} = process_info(Pid, messages),
    length([ok || {Tag, work_available} <- Messages, Tag =:= WakeTag]).

flush_recovery_wake_replies(Tag) ->
    receive
        {Tag, _, _} -> flush_recovery_wake_replies(Tag);
        {Tag, barrier} -> flush_recovery_wake_replies(Tag)
    after 0 -> ok
    end.

queue_call_lifecycle() ->
    Queue = beryl_work_queue_ffi:new(1, 128, router_queue, false, fun() -> nil end),
    {ok, Reservation} = beryl_work_queue_ffi:retain(Queue, nil),
    ok = case beryl_work_queue_ffi:attach_cleanup(Queue, Reservation,
        fun() -> self() ! provisional_cleaned, nil end) of {ok, nil} -> ok end,
    {error, request_timed_out} = beryl_work_queue_ffi:call_reserved(
        Queue, Reservation, 0, fun(Reply) -> Reply end),
    receive provisional_cleaned -> ok after 0 -> error(missing_cleanup) end,
    {ok, {occupancy, router_queue, 0, 0, _, _, _, _, _, 1, _}} =
        beryl_work_queue_ffi:snapshot(Queue),
    Parent = self(),
    Owner = spawn_link(fun() ->
        OwnerPid = self(),
        Target = beryl_work_queue_ffi:new(1, 128, router_queue, false,
            fun() -> OwnerPid ! consume, nil end),
        Parent ! {call_target, Target},
        receive consume -> ok end,
        {ok, {Id, Reply}} = beryl_work_queue_ffi:take(Target),
        Parent ! call_running,
        receive finish -> ok end,
        Reply(queue_late_reply),
        Reply(queue_late_reply),
        beryl_work_queue_ffi:release(Target, Id),
        Parent ! call_finished,
        receive stop -> ok end
    end),
    receive {call_target, Target} ->
        try
            {error, request_timed_out} = beryl_work_queue_ffi:call(
                Target, 100, fun(Reply) -> Reply end),
            receive call_running -> ok after 1000 -> error(call_not_running) end,
            {ok, {occupancy, router_queue, 1, _, _, _, _, _, _, 0, _}} =
                beryl_work_queue_ffi:snapshot(Target),
            Owner ! finish,
            receive call_finished -> ok after 1000 -> error(call_not_finished) end,
            {ok, {occupancy, router_queue, 0, 0, _, _, _, _, _, 0, _}} =
                beryl_work_queue_ffi:snapshot(Target),
            receive {Tag, queue_late_reply} when is_reference(Tag) ->
                error(late_alias_reply)
            after 0 -> nil end
        after
            unlink(Owner),
            exit(Owner, kill)
        end
    end.

publication_cleanup_races() ->
    Queue = beryl_work_queue_ffi:new(1, 128, socket_queue, false, fun() -> nil end),
    Parent = self(),
    lists:foreach(fun(_) ->
        Tag = make_ref(),
        {ok, Id} = beryl_work_queue_ffi:retain(Queue, nil),
        spawn(fun() -> Parent ! {Tag, published,
            beryl_work_queue_ffi:publish_reserved(Queue, Id, <<"report">>)} end),
        spawn(fun() ->
            beryl_work_queue_ffi:release_producer(Queue, Parent),
            Parent ! {Tag, released}
        end),
        receive {Tag, released} -> ok end,
        receive
            {Tag, published, {ok, Id}} ->
                {ok, {Id, <<"report">>}} = beryl_work_queue_ffi:take(Queue),
                beryl_work_queue_ffi:release(Queue, Id);
            {Tag, published, {error, closed}} -> ok
        end,
        {ok, {occupancy, socket_queue, 0, 0, _, _, _, _, _, _, _}} =
            beryl_work_queue_ffi:snapshot(Queue)
    end, lists:seq(1, 100)),
    nil.
mailbox_length(Pid) ->
    case erlang:process_info(Pid, message_queue_len) of
        {message_queue_len, Length} -> Length;
        undefined -> 0
    end.

queue_memory_evidence() ->
    Items = 8,
    PayloadBytes = 4096,
    Queue = beryl_work_queue_ffi:new(Items, Items * PayloadBytes, worker_queue,
        false, fun() -> self() ! queue_memory_wake, nil end),
    Empty = queue_diagnostics(Queue),
    %% Fixed fixture envelope: 128 words per lease covers its map entries,
    %% queue cells, references and binary headers, plus the source payloads.
    StorageLimit = maps:get(storage_words, Empty) + 128 * Items,
    ProcessLimit = maps:get(process_bytes, Empty) +
        Items * (PayloadBytes + 128 * erlang:system_info(wordsize)),
    Reservations = [begin
        {ok, Id} = beryl_work_queue_ffi:publish_value(
            Queue, binary:copy(<<Index>>, PayloadBytes)),
        Id
    end || Index <- lists:seq(1, Items)],
    Full = queue_diagnostics(Queue),
    true = maps:get(storage_words, Full) =< StorageLimit,
    Samples = lists:map(fun(Attempts) ->
        reject_attempts(Queue, binary:copy(<<0>>, PayloadBytes), Attempts),
        {ok, {occupancy, worker_queue, Items, Bytes, Items, Bytes,
              Items, Bytes, Rejected, 0, _Age}} = beryl_work_queue_ffi:snapshot(Queue),
        Bytes = Items * PayloadBytes,
        Sample = queue_diagnostics(Queue),
        true = maps:get(storage_words, Sample) =:= maps:get(storage_words, Full),
        true = maps:get(queued_binary_bytes, Sample) =:= Bytes,
        true = maps:get(mailbox_length, Sample) =< maps:get(mailbox_length, Empty) + 1,
        true = maps:get(process_bytes, Sample) =< ProcessLimit,
        Sample#{rejected => Rejected, items => Items, accounted_bytes => Bytes}
    end, [10, 1000, 10000]),
    lists:foreach(fun(Id) -> beryl_work_queue_ffi:release(Queue, Id) end, Reservations),
    receive queue_memory_wake -> ok after 0 -> error(missing_queue_wake) end,
    {ok, {occupancy, worker_queue, 0, 0, Items, _, Items, _, _, Items, _}} =
        beryl_work_queue_ffi:snapshot(Queue),
    Drained = queue_diagnostics(Queue),
    true = maps:get(storage_words, Drained) =:= maps:get(storage_words, Empty),
    0 = maps:get(queued_binary_bytes, Drained),
    iolist_to_binary(json:encode(#{
        runtime => list_to_binary(erlang:system_info(system_version)),
        word_bytes => erlang:system_info(wordsize),
        fixture_items => Items, payload_bytes => PayloadBytes,
        storage_limit_words => StorageLimit, process_limit_bytes => ProcessLimit,
        empty => Empty, full => Full, samples => Samples, cancelled => Drained
    })).

reject_attempts(_, _, 0) -> ok;
reject_attempts(Queue, Payload, Count) ->
    {error, {overloaded, worker_queue}} =
        beryl_work_queue_ffi:publish_value(Queue, Payload),
    reject_attempts(Queue, Payload, Count - 1).

queue_diagnostics({Table, Owner, _, _, _, _, _}) when Owner =:= self() ->
    true = erlang:garbage_collect(),
    {memory, Memory} = erlang:process_info(Owner, memory),
    {binary, Binaries} = erlang:process_info(Owner, binary),
    [{state, #{leases := Leases}}] = ets:lookup(Table, state),
    %% This fixture has only top-level binary publications.
    QueuedBytes = lists:sum([binary:referenced_byte_size(Payload) ||
        {pending, _, _, Payload} <- maps:values(Leases)]),
    #{storage_words => ets:info(Table, memory),
      process_bytes => Memory,
      mailbox_length => mailbox_length(Owner),
      process_binary_bytes => lists:sum([Size || {_, Size, _} <- Binaries]),
      queued_binary_bytes => QueuedBytes}.

monitored_by_count(Pid) ->
    case erlang:process_info(Pid, monitored_by) of
        {monitored_by, Monitors} -> length(Monitors);
        undefined -> 0
    end.

suspend_process(Pid) ->
    true = erlang:suspend_process(Pid),
    nil.

resume_process(Pid) ->
    erlang:resume_process(Pid),
    nil.

monitor_count(Pid) ->
    case erlang:process_info(Pid, monitors) of
        {monitors, Monitors} -> length(Monitors);
        undefined -> 0
    end.
