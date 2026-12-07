-module(beryl_pubsub_replay_test_ffi).
-export([with_fixture/3, with_replay/4, with_failed_replay/5]).

%% Like the existing pending-leave fixtures, use an isolated caller and links
%% so a failed assertion or caller timeout cannot leave fixture processes.
%% Unlike those fixtures, every generation here is a real OTP pg process.
with_fixture(Scope, Count, Action) ->
    undefined = whereis(Scope),
    undefined = ets:info(Scope),
    {ok, Pg} = pg:start_link(Scope),
    try
        {ok, {started, RegistryPid, Registry}} =
            'beryl@pubsub_membership':start(Scope),
        try
            {ok, nil} = 'beryl@pubsub_membership':ready(Registry),
            Owners = [spawn_link(fun owner_loop/0) || _ <- lists:seq(1, Count)],
            try Action(Registry, Owners)
            after lists:foreach(fun stop_owned/1, Owners)
            end
        after stop_owned(RegistryPid)
        end
    after stop_owned(Pg)
    end.

owner_loop() ->
    receive stop -> ok end.

with_replay(Registry, Scope, Partial, Action) ->
    RegistryPid = 'beryl@pubsub_membership':pid(Registry),
    with_replacement(RegistryPid, Scope, fun(Pg) ->
        seed_partial(Scope, Partial),
        with_trace(RegistryPid, Scope, none, fun(_Session) ->
            true = is_process_alive(Pg),
            true = erlang:resume_process(RegistryPid),
            Action()
        end)
    end).

with_failed_replay(Registry, Scope, DyingOwner, Partial, Action) ->
    RegistryPid = 'beryl@pubsub_membership':pid(Registry),
    with_replacement(RegistryPid, Scope, fun(BlockedPg) ->
        true = erlang:suspend_process(BlockedPg),
        Token = make_ref(),
        with_trace(RegistryPid, Scope, {self(), Token}, fun(_Session) ->
            true = erlang:resume_process(RegistryPid),
            receive {Token, RegistryPid, join_entered} -> ok
            after 2000 -> error(replay_did_not_enter_join)
            end,
            %% A call trace precedes the actual gen_server call. Confirm that
            %% the registry's exact join is queued in pg before killing it.
            await_join(BlockedPg, RegistryPid,
                erlang:monotonic_time(millisecond) + 2000),
            true = erlang:suspend_process(RegistryPid),
            try
                stop_owned(DyingOwner),
                stop_owned(BlockedPg),
                {ok, RetryPg} = pg:start_link(Scope),
                try
                    seed_partial(Scope, Partial),
                    true = erlang:resume_process(RegistryPid),
                    Action()
                after stop_owned(RetryPg)
                end
            after resume_owned(RegistryPid)
            end
        end)
    end).

with_replacement(RegistryPid, Scope, Action) ->
    OldPg = whereis(Scope),
    true = is_pid(OldPg),
    true = erlang:suspend_process(RegistryPid),
    try
        stop_owned(OldPg),
        {ok, Pg} = pg:start_link(Scope),
        try Action(Pg)
        after stop_owned(Pg)
        end
    after resume_owned(RegistryPid)
    end.

seed_partial(Scope, Partial) ->
    lists:foreach(fun({Topic, Owners}) ->
        ok = pg:join(Scope, Topic, Owners)
    end, Partial).

%% OTP 27 introduced isolated trace sessions. These patterns never replace
%% another test's tracing configuration. Only the registry is a tracee; pg,
%% owners, assertions, and fixture setup calls are not counted.
with_trace(RegistryPid, Scope, Gate, Action) ->
    Tracer = spawn_link(fun() ->
        collect(RegistryPid, Scope, Gate, none, [], none)
    end),
    try
        Session = trace:session_create(?MODULE, Tracer, []),
        try
            {module, pg} = code:ensure_loaded(pg),
            1 = trace:function(Session, {pg, get_local_members, 2},
                [{'_', [], [{return_trace}]}], [local]),
            1 = trace:function(Session, {pg, join, 3}, true, [local]),
            1 = trace:process(Session, RegistryPid, true, [call]),
            Action(Session),
            %% Ask the tracer itself for the delivery barrier. It consumes
            %% every preceding event before replying through a private alias.
            Alias = erlang:alias(),
            try
                Tracer ! {snapshot, Alias, Session},
                receive {Alias, Calls} -> Calls
                after 2000 -> error(trace_snapshot_timed_out)
                end
            after erlang:unalias(Alias)
            end
        after trace:session_destroy(Session)
        end
    after stop_owned(Tracer)
    end.

collect(RegistryPid, Scope, Gate, Query, Calls, Snapshot) ->
    receive
        {trace, RegistryPid, call, {pg, get_local_members, [Scope, Topic]}} ->
            none = Query,
            collect(RegistryPid, Scope, Gate, {some, Topic}, Calls, Snapshot);
        {trace, RegistryPid, return_from, {pg, get_local_members, 2}, Members}
                when is_list(Members) ->
            {some, Topic} = Query,
            collect(RegistryPid, Scope, Gate, none,
                [{Topic, length(Members), []} | Calls], Snapshot);
        {trace, RegistryPid, call, {pg, join, [Scope, Topic, Owners]}} ->
            NextGate = notify_join(Gate, RegistryPid),
            Call = case Owners of
                Pids when is_list(Pids) -> {Topic, -1, Pids};
                Pid when is_pid(Pid) -> {Topic, -2, [Pid]}
            end,
            collect(RegistryPid, Scope, NextGate, Query,
                [Call | Calls], Snapshot);
        {snapshot, Alias, Session} when Snapshot =:= none ->
            Ref = trace:delivered(Session, RegistryPid),
            collect(RegistryPid, Scope, Gate, Query, Calls, {Alias, Ref});
        {trace_delivered, RegistryPid, Ref} when Snapshot =/= none ->
            {Alias, Ref} = Snapshot,
            none = Query,
            Alias ! {Alias, lists:reverse(Calls)},
            collect(RegistryPid, Scope, Gate, Query, Calls, none)
    end.

notify_join(none, _RegistryPid) ->
    none;
notify_join({Caller, Token}, RegistryPid) ->
    Caller ! {Token, RegistryPid, join_entered},
    none.

await_join(Pg, RegistryPid, Deadline) ->
    {messages, Messages} = process_info(Pg, messages),
    Queued = lists:any(fun
        ({'$gen_call', {Caller, _Ref}, {join_local, _Topic, _Owners}})
                when Caller =:= RegistryPid -> true;
        (_) -> false
    end, Messages),
    case Queued of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> erlang:yield(), await_join(Pg, RegistryPid, Deadline);
                false -> error(replay_join_was_not_queued)
            end
    end.

resume_owned(Pid) ->
    %% Cleanup may follow process death or an earlier successful resume.
    %% Only badarg from these two lifecycle states is expected.
    try erlang:resume_process(Pid)
    catch error:badarg -> ok
    end.

stop_owned(Pid) ->
    Ref = monitor(process, Pid),
    try
        unlink(Pid),
        exit(Pid, kill),
        receive {'DOWN', Ref, process, Pid, _Reason} -> ok
        after 1000 -> error(owned_process_did_not_stop)
        end
    after erlang:demonitor(Ref, [flush])
    end.
