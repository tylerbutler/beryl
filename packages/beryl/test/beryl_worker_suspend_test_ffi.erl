-module(beryl_worker_suspend_test_ffi).
-export([with_suspension/1, await_suspension/1]).
-export_type([suspension/0]).

-opaque suspension() :: {pid(), reference()}.

%% One worker per scope. The caller must use with_isolated_caller.
-spec with_suspension(fun((fun(() -> {pid(), suspension()})) -> T)) -> T.
with_suspension(Action) ->
    Caller = self(),
    Tag = make_ref(),
    Alias = erlang:alias(),
    {Guard, Monitor} = spawn_monitor(fun() -> guard(Caller, Tag, Alias) end),
    Arm = fun() -> arm(Guard, Tag, Alias) end,
    try Action(Arm)
    after
        true = erlang:unalias(Alias),
        Guard ! {Tag, stop},
        try
            receive
                {'DOWN', Monitor, process, Guard, normal} -> ok;
                {'DOWN', Monitor, process, Guard, Reason} ->
                    error({suspension_guard_failed, Reason})
            after 3000 ->
                error(suspension_guard_cleanup_timeout)
            end
        after
            erlang:demonitor(Monitor, [flush]),
            receive {[alias | Alias], ok} -> ok
            after 0 -> ok
            end
        end
    end.

arm(Guard, Tag, Alias) ->
    Worker = self(),
    Monitor = erlang:monitor(process, Guard),
    try
        %% gleam_erlang sends {SubjectTag, Message}; this unnamed actor owns
        %% the reference-tagged subject. Only this private worker receives
        %% worker_recovery_tick. Consume exactly its initial one-shot wake,
        %% forcing delivery before suspend without letting the actor handle it.
        %% No further recovery timer is scheduled until a tick is handled.
        receive
            {SubjectTag, worker_recovery_tick} when is_reference(SubjectTag) -> ok;
            {'DOWN', Monitor, process, Guard, Reason} ->
                error({suspension_guard_unavailable, Reason})
        after 1000 ->
            error(worker_recovery_tick_timeout)
        end,
        Guard ! {Tag, arm, Worker},
        receive
            {Tag, armed} -> {Worker, {Worker, Alias}};
            {'DOWN', Monitor, process, Guard, ArmReason} ->
                error({suspension_guard_unavailable, ArmReason})
        after 1000 ->
            error(suspension_arm_timeout)
        end
    after
        erlang:demonitor(Monitor, [flush])
    end.

-spec await_suspension(suspension()) -> nil.
await_suspension({Worker, Alias}) ->
    Monitor = erlang:monitor(process, Worker),
    try
        receive
            {[alias | Alias], ok} -> nil;
            {'DOWN', Monitor, process, Worker, Reason} ->
                error({worker_exited_before_suspension, Reason})
        after 1000 ->
            error(worker_suspension_timeout)
        end
    after
        erlang:demonitor(Monitor, [flush])
    end.

guard(Caller, Tag, Alias) ->
    CallerMonitor = erlang:monitor(process, Caller),
    try
        receive
            {Tag, arm, Worker} when is_pid(Worker) ->
                WorkerMonitor = erlang:monitor(process, Worker),
                try
                    %% Queue suspend before arm returns and the worker queues halt.
                    Worker ! {system, {Caller, [alias | Alias]}, suspend},
                    Worker ! {Tag, armed},
                    receive
                        {Tag, stop} -> ok;
                        {'DOWN', CallerMonitor, process, Caller, _} -> ok;
                        {'DOWN', WorkerMonitor, process, Worker, _} -> ok
                    end
                after
                    try resume_or_kill(Worker)
                    after
                        erlang:demonitor(WorkerMonitor, [flush])
                    end
                end;
            {Tag, stop} -> ok;
            {'DOWN', CallerMonitor, process, Caller, _} -> ok
        end
    after
        erlang:demonitor(CallerMonitor, [flush])
    end.

resume_or_kill(Worker) ->
    Monitor = erlang:monitor(process, Worker),
    Resume = make_ref(),
    try
        Worker ! {system, {self(), Resume}, resume},
        receive
            {Resume, ok} -> ok;
            {'DOWN', Monitor, process, Worker, _} -> ok
        after 1000 ->
            %% Cleanup only: never leave a suspended fixture behind.
            exit(Worker, kill),
            receive
                {'DOWN', Monitor, process, Worker, _} -> ok
            after 1000 ->
                error(suspended_worker_cleanup_timeout)
            end
        end
    after
        erlang:demonitor(Monitor, [flush])
    end.
