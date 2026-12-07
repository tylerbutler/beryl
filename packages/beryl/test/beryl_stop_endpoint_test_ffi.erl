-module(beryl_stop_endpoint_test_ffi).
-export([with_send_gate/1, with_replacement/4, before_send/1]).

%% Test-only, serial fixture. No source rewriting or production hooks: discover
%% the executable Stop-send line and monitor binding in BEAM abstract code.
%% All recoverable application outcomes stay in the Gleam callback's Result;
%% missing debug information, unexpected ASTs and coordination failures are
%% fixture defects and deliberately raise with their original detail.
with_send_gate(Action) ->
    Caller = self(),
    Token = make_ref(),
    {Controller, Monitor} = spawn_monitor(fun() ->
        control(Caller, Token)
    end),
    try
        receive
            {Token, ready} -> ok;
            {'DOWN', Monitor, process, Controller, Reason} ->
                error({stop_gate_setup_failed, Reason})
        after 3000 ->
            error(stop_gate_setup_timeout)
        end,
        Action({Controller, Token})
    after
        %% Also runs on a Gleam assertion/exception. The controller monitors
        %% Caller as well, so an isolated-caller timeout cannot strand the gate,
        %% interpretation, or the suspended successor.
        Cleanup = erlang:monitor(process, Controller),
        Controller ! {Token, abort},
        receive
            {'DOWN', Cleanup, process, Controller, _} -> ok
        after 3000 ->
            exit(Controller, kill),
            error(stop_gate_cleanup_timeout)
        end,
        erlang:demonitor(Monitor, [flush]),
        flush_reports(Token)
    end.

with_replacement({Controller, Token}, Original, Current, Stop) ->
    Controller ! {Token, arm, Original, Current},
    receive
        {Token, armed} -> ok
    after 1000 ->
        error(stop_gate_arm_timeout)
    end,
    Outcome = Stop(),
    Controller ! {Token, inspect},
    receive
        {Token, report, Count, Alive, Clean} ->
            {Outcome, Count, Alive, Clean}
    after 3000 ->
        error(stop_gate_inspection_timeout)
    end.

control(Caller, Token) ->
    CallerMonitor = erlang:monitor(process, Caller),
    true = register(?MODULE, self()),
    %% Refuse to take over another debugger session.
    false = lists:member(beryl, int:interpreted()),
    {Line, MonitorVariable} = stop_send_location(),
    %% Gleam 1.19 emits abstract code directly, without generated .erl files or
    %% a compile_info source entry. The int tuple entry point accepts the
    %% original Gleam file for display and executes the BEAM's abstract code.
    %% This entry point exists in both supported OTP versions (27 and 28).
    Beam = code:which(beryl),
    {ok, BeamBinary} = file:read_file(Beam),
    Source = find_source(filename:dirname(Beam)),
    {module, beryl} = int:i({beryl, Source, Beam, BeamBinary}),
    try
        ok = int:break(beryl, Line),
        ok = int:test_at_break(beryl, Line, {?MODULE, before_send}),
        %% test_at_break is a cast; this call is its installation barrier.
        _ = int:all_breaks(),
        Caller ! {Token, ready},
        Report = receive
            {Token, arm, Original, Current} ->
                Caller ! {Token, armed},
                await_send(Caller, CallerMonitor, Token, Original, Current,
                           MonitorVariable);
            {Token, abort} -> aborted;
            {'DOWN', CallerMonitor, process, Caller, _} -> aborted
        after 7000 ->
            error(stop_gate_not_armed)
        end,
        case Report of
            {Count, Alive, Clean} ->
                %% The successor is resumed. Keep the controller and its
                %% caller monitor alive through all assertions and the later
                %% normal stop. Remove interpretation only after that scope.
                Caller ! {Token, report, Count, Alive, Clean},
                receive
                    {Token, abort} -> ok;
                    {'DOWN', CallerMonitor, process, Caller, _} -> ok
                after 7000 ->
                    error(stop_gate_scope_did_not_finish)
                end;
            aborted -> ok
        end
    after
        ok = int:delete_break(beryl, Line),
        _ = int:all_breaks(),
        ok = int:n(beryl)
    end.

await_send(Caller, CallerMonitor, Token, Original, Current, MonitorVariable) ->
    receive
            {at_send, Meta, Wrapper, Bindings} ->
                {value, RuntimeMonitor} =
                    int:get_binding(MonitorVariable, Bindings),
                true = is_reference(RuntimeMonitor),
                {monitors, Before} = process_info(Wrapper, monitors),
                true = lists:member({process, Original}, Before),
                replace(Caller, CallerMonitor, Token, Original, Current,
                        Meta, Wrapper, Before);
            {Token, abort} -> aborted;
            {'DOWN', CallerMonitor, process, Caller, _} -> aborted
        after 7000 ->
            error(stop_send_breakpoint_not_reached)
    end.

%% OTP invokes conditional-break tests in the interpreter meta process. Its
%% 'self' dictionary entry is the debugged pid (OTP 27/28 dbg_ieval). Do not
%% confuse the meta process with the wrapper whose monitor we inspect.
%% Returning false continues execution without attaching a debugger UI.
before_send(Bindings) ->
    Controller = whereis(?MODULE),
    Monitor = erlang:monitor(process, Controller),
    Wrapper = get(self),
    true = is_pid(Wrapper),
    Controller ! {at_send, self(), Wrapper, Bindings},
    receive
        {release_stop_send, Controller} ->
            erlang:demonitor(Monitor, [flush]);
        {'DOWN', Monitor, process, Controller, _} ->
            ok
    after 10000 ->
        erlang:demonitor(Monitor, [flush]),
        error(stop_send_release_timeout)
    end,
    false.

replace(Caller, CallerMonitor, Token, Original, Current, Meta, Wrapper, Before) ->
    Dead = erlang:monitor(process, Original),
    exit(Original, kill),
    receive
        {'DOWN', Dead, process, Original, killed} -> ok
    after 1000 ->
        error(original_runtime_did_not_exit)
    end,
    Deadline = erlang:monotonic_time(millisecond) + 2000,
    Replacement = successor(Current, Original, Deadline,
                            Caller, CallerMonitor),
    true = erlang:suspend_process(Replacement),
    try
        %% Ensure this breakpoint cannot gate the later, normal stop.
        {Line, _} = stop_send_location(),
        ok = int:disable_break(beryl, Line),
        _ = int:all_breaks(),
        Meta ! {release_stop_send, self()},
        receive
            {Token, inspect} ->
                %% The stop callback has returned. Synchronize with the
                %% wrapper before examining its monitor/mailbox state.
                Alive = erlang:is_process_alive(Wrapper),
                Clean = wrapper_clean(Wrapper, Original, Meta, Before),
                {messages, Messages} = process_info(Replacement, messages),
                Stops = [Message || {_, {stop, _}} = Message <- Messages],
                {length(Stops), Alive, Clean};
            {Token, abort} -> aborted;
            {'DOWN', CallerMonitor, process, Caller, _} -> aborted
        after 7000 ->
            error(stop_callback_did_not_return)
        end
    after
        %% The controller owns exactly one suspension. Its death also releases
        %% that suspension, including an untrappable isolated-caller timeout.
        true = erlang:resume_process(Replacement)
    end.

find_source(Directory) ->
    Source = filename:join([Directory, "src", "beryl.gleam"]),
    case filelib:is_regular(Source) of
        true -> Source;
        false ->
            Parent = filename:dirname(Directory),
            case Parent =:= Directory of
                true -> error(beryl_source_not_found);
                false -> find_source(Parent)
            end
    end.

successor(Current, Original, Deadline, Caller, CallerMonitor) ->
    case Current() of
        {ok, Pid} when is_pid(Pid), Pid =/= Original -> Pid;
        Other ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> error({runtime_successor_timeout, Other});
                false ->
                    receive
                        {'DOWN', CallerMonitor, process, Caller, Reason} ->
                            exit({caller_down, Reason})
                    after 1 ->
                        successor(Current, Original, Deadline,
                                  Caller, CallerMonitor)
                    end
            end
    end.

wrapper_clean(Wrapper, Original, Meta, Before) ->
    case erlang:is_process_alive(Wrapper) of
        false -> false;
        true ->
            _ = sys:get_state(Wrapper, 1000),
            {monitors, After} = process_info(Wrapper, monitors),
            {messages, Messages} = process_info(Wrapper, messages),
            %% dbg_debugged:eval/3 monitors Meta while executing the
            %% interpreted callback, then demonitor-flushes it before returning
            %% to the actor. That precise fixture-owned monitor is transient,
            %% not part of the wrapper's application monitor baseline.
            StableBefore = lists:delete({process, Meta}, Before),
            StableAfter = lists:delete({process, Meta}, After),
            Expected = lists:delete({process, Original}, StableBefore),
            StaleDown = lists:any(fun
                    ({'DOWN', _, process, Pid, _}) when Pid =:= Original -> true;
                    (_) -> false
                end, Messages),
            Clean = lists:sort(Expected) =:= lists:sort(StableAfter)
                andalso not StaleDown,
            case Clean of
                true -> true;
                false ->
                    io:format("stop endpoint wrapper health mismatch: ~tp~n",
                              [#{wrapper => Wrapper, original => Original,
                                 interpreter_meta => Meta, before => Before,
                                 expected => Expected, 'after' => After,
                                 stale_runtime_down => StaleDown,
                                 messages => Messages}]),
                    false
            end
    end.

stop_send_location() ->
    {ok, {beryl, [{abstract_code, {raw_abstract_v1, Forms}}]}} =
        beam_lib:chunks(code:which(beryl), [abstract_code]),
    [Function] = [Form || {function, _, stop_runtime, 2, _} = Form <- Forms],
    [Annotation] = collect(fun
        ({call, Anno,
          {remote, _, {atom, _, 'gleam@erlang@process'}, {atom, _, send}},
          [_, {tuple, _, [{atom, _, stop}, _]}]}) -> [Anno];
        (_) -> []
    end, Function),
    [MonitorVariable] = collect(fun
        ({match, _, {var, _, Variable},
          {call, _,
           {remote, _, {atom, _, 'gleam@erlang@process'}, {atom, _, monitor}},
           [_]}}) -> [Variable];
        (_) -> []
    end, Function),
    {erl_anno:line(Annotation), MonitorVariable}.

collect(Match, Term) when is_tuple(Term) ->
    Match(Term) ++ collect(Match, tuple_to_list(Term));
collect(Match, Terms) when is_list(Terms) ->
    lists:append([collect(Match, Term) || Term <- Terms]);
collect(_, _) ->
    [].

flush_reports(Token) ->
    receive
        {Token, ready} -> flush_reports(Token);
        {Token, armed} -> flush_reports(Token);
        {Token, report, _, _, _} -> flush_reports(Token)
    after 0 ->
        ok
    end.
