-module(beryl_error_ffi).
-export([describe_operation_failure/1]).

describe_operation_failure(Reason) ->
    Formatted = unicode:characters_to_binary(
        io_lib:format("~tP", [Reason, 10], [{chars_limit, 512}])),
    binary:copy(string:slice(Formatted, 0, 512)).
