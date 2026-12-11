-module(beryl_presence_read_test_ffi).
-export([delete_absent_topic/0, delete_gone_table/0, delete_unowned_table/0]).
-export([put_topic/1, put_gone_table/1, put_unowned_table/1]).

put_topic(Entries) ->
    Table = ets:new(?MODULE, [set, protected]),
    Topic = <<"room:lobby">>,
    Count = length(Entries),
    try
        %% Seed a different snapshot to verify atomic replacement, not append.
        true = ets:insert(Table, {Topic, 0, []}),
        Result = beryl_presence_read_ffi:put_topic(Table, Topic, Count, Entries),
        [{Topic, Count, Entries}] = ets:lookup(Table, Topic),
        Result
    after
        true = ets:delete(Table)
    end.

put_gone_table(Entries) ->
    Table = ets:new(?MODULE, [set, protected]),
    true = ets:delete(Table),
    beryl_presence_read_ffi:put_topic(Table, <<"room:lobby">>, length(Entries), Entries).

put_unowned_table(Entries) ->
    Parent = self(),
    {Owner, Monitor} = spawn_monitor(fun() ->
        Table = ets:new(?MODULE, [set, protected]),
        Parent ! {self(), Table},
        receive
            stop -> ok
        after 5000 ->
            ok
        end
    end),
    try
        receive
            {Owner, Table} ->
                beryl_presence_read_ffi:put_topic(
                    Table, <<"room:lobby">>, length(Entries), Entries
                )
        after 1000 ->
            erlang:error(table_owner_timeout)
        end
    after
        exit(Owner, kill),
        receive
            {'DOWN', Monitor, process, Owner, _} -> ok
        after 1000 ->
            erlang:demonitor(Monitor, [flush])
        end,
        receive
            {Owner, _} -> ok
        after 0 ->
            ok
        end
    end.

delete_absent_topic() ->
    Table = ets:new(?MODULE, [set, protected]),
    try beryl_presence_read_ffi:delete_topic(Table, <<"missing">>)
    after
        true = ets:delete(Table)
    end.

delete_gone_table() ->
    Table = ets:new(?MODULE, [set, protected]),
    true = ets:delete(Table),
    beryl_presence_read_ffi:delete_topic(Table, <<"missing">>).

delete_unowned_table() ->
    Parent = self(),
    {Owner, Monitor} = spawn_monitor(fun() ->
        Table = ets:new(?MODULE, [set, protected]),
        Parent ! {self(), Table},
        receive
            stop -> ok
        end
    end),
    receive
        {Owner, Table} ->
            Result = try
                beryl_presence_read_ffi:delete_topic(Table, <<"missing">>)
            after
                Owner ! stop
            end,
            receive
                {'DOWN', Monitor, process, Owner, normal} -> Result
            end
    end.
