-module(penlight_repro_ffi).
-export([raise_with_stack/0, stack_functions/1, on_peer/1]).

-spec raise_with_stack() -> no_return().
raise_with_stack() ->
    erlang:raise(error, boom,
        [{original, failure, 0, [{file, "original.erl"}, {line, 1}]}]).

-spec stack_functions(fun(() -> nil)) -> [binary()].
stack_functions(Action) ->
    try
        Action(),
        erlang:error(expected_boom)
    catch
        error:boom:Stack ->
            [atom_to_binary(Function, utf8) || {_, Function, _, _} <- Stack]
    end.

-spec on_peer(fun(() -> integer())) -> integer().
on_peer(Action) ->
    Paths = [filename:absname(Path) || Path <- code:get_path()],
    {ok, Controller, _Node} = peer:start_link(#{
        name => peer:random_name("penlight_repro"),
        connection => standard_io,
        wait_boot => 5000,
        args => ["+S", "2:2", "-pa" | Paths]
    }),
    try
        peer:call(Controller, erlang, apply, [Action, []])
    after
        peer:stop(Controller)
    end.
