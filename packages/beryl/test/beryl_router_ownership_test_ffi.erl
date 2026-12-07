-module(beryl_router_ownership_test_ffi).
-export([with_cleanup/2, guardian/2, with_suspended/2, topic_factory/2]).
-export([router_death/4, with_presence_sweep/3]).

%% Exceptions remain test failures; cleanup must also run on assertion failure.
with_cleanup(Action, Cleanup) ->
    try Action() after Cleanup() end.

guardian(Router, Socket) ->
    {monitored_by, RouterWatchers} = process_info(Router, monitored_by),
    {monitored_by, SocketWatchers} = process_info(Socket, monitored_by),
    case [Pid || Pid <- RouterWatchers,
                 Pid =/= self(),
                 lists:member(Pid, SocketWatchers),
                 monitors_exactly(Pid, Router, Socket)] of
        [Pid] -> {ok, Pid};
        _ -> {error, nil}
    end.

monitors_exactly(Pid, Router, Socket) ->
    case process_info(Pid, monitors) of
        {monitors, Monitors} ->
            lists:sort(Monitors) =:=
                lists:sort([{process, Router}, {process, Socket}]);
        undefined -> false
    end.

%% The socket links only its parent socket factory and its topic factory.
topic_factory(Socket, SocketFactory) ->
    {links, Links} = process_info(Socket, links),
    case Links -- [SocketFactory] of
        [Pid] when is_pid(Pid) -> {ok, Pid};
        _ -> {error, nil}
    end.

with_suspended(Pid, Action) ->
    true = erlang:suspend_process(Pid),
    try Action()
    after
        case is_process_alive(Pid) of
            true -> erlang:resume_process(Pid);
            false -> ok
        end
    end.

%% Return Gleam ExitReason values, not unvalidated Erlang exit reasons.
%% Only the cooperative scenario resumes the socket before awaiting its exit.
router_death(Router, Socket, Guardian, Cooperative) ->
    SocketMonitor = monitor(process, Socket),
    GuardianMonitor = monitor(process, Guardian),
    Begin = fun() ->
        await_guardian(Guardian, [{process, Router}, {process, Socket}],
                       erlang:monotonic_time(millisecond) + 1000),
        exit(Router, kill),
        %% Monitor removal alone is insufficient: DOWN can still be queued.
        %% Waiting with an empty mailbox proves the router DOWN was consumed.
        await_guardian(Guardian, [{process, Socket}],
                       erlang:monotonic_time(millisecond) + 1000)
    end,
    try
        SocketReason = case Cooperative of
            true ->
                with_suspended(Socket, Begin),
                await_exit(Socket, SocketMonitor);
            false ->
                with_suspended(Socket, fun() ->
                    Begin(),
                    await_exit(Socket, SocketMonitor)
                end)
        end,
        GuardianReason = await_exit(Guardian, GuardianMonitor),
        {gleam_erlang_ffi:cast_exit_reason(SocketReason),
         gleam_erlang_ffi:cast_exit_reason(GuardianReason)}
    after
        erlang:demonitor(SocketMonitor, [flush]),
        erlang:demonitor(GuardianMonitor, [flush])
    end.

await_guardian(Guardian, ExpectedMonitors, Deadline) ->
    case process_info(Guardian, [status, monitors, messages]) of
        undefined -> error(guardian_exited_before_handshake);
        [{status, waiting}, {monitors, Monitors}, {messages, []}]
          when length(Monitors) =:= length(ExpectedMonitors) ->
            case lists:sort(Monitors) =:= lists:sort(ExpectedMonitors) of
                true -> nil;
                false -> poll_guardian(Guardian, ExpectedMonitors, Deadline)
            end;
        _ -> poll_guardian(Guardian, ExpectedMonitors, Deadline)
    end.

poll_guardian(Guardian, ExpectedMonitors, Deadline) ->
    case erlang:monotonic_time(millisecond) < Deadline of
        true ->
            erlang:yield(),
            await_guardian(Guardian, ExpectedMonitors, Deadline);
        false -> error(guardian_handshake_timeout)
    end.

await_exit(Pid, Monitor) ->
    receive
        {'DOWN', Monitor, process, Pid, Reason} -> Reason
    after 2000 -> error({exit_timeout, Pid})
    end.

%% Cleanup is now a queue activation, not an UntrackRuntimeOwner send.
%% Trace the socket's actual sweep call with its exact handle and owner.
%% OTP 27+ sessions isolate this pattern from other tests and tracing tools.
with_presence_sweep(Socket, Presence, Action) ->
    Session = trace:session_create(?MODULE, self(), []),
    MFA = {beryl@presence, untrack_runtime_owner_async, 2},
    try
        1 = trace:function(Session, MFA, true, []),
        1 = trace:process(Session, Socket, true, [call]),
        Result = Action(),
        receive
            {trace, Socket, call,
             {beryl@presence, untrack_runtime_owner_async, [Presence, Socket]}} ->
                Result
        after 2000 -> error(runtime_presence_sweep_not_observed)
        end
    after
        try
            1 = trace:function(Session, MFA, false, []),
            Delivered = trace:delivered(Session, Socket),
            receive
                {trace_delivered, Socket, Delivered} -> ok
            after 2000 -> error(trace_delivery_timeout)
            end
        after
            trace:session_destroy(Session),
            drain_sweep_trace(Socket, Presence)
        end
    end.

drain_sweep_trace(Socket, Presence) ->
    receive
        {trace, Socket, call,
         {beryl@presence, untrack_runtime_owner_async, [Presence, Socket]}} ->
            drain_sweep_trace(Socket, Presence)
    after 0 -> ok
    end.
