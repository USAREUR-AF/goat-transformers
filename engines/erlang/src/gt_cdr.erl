%% gt_cdr: the `cdr` wire (engine-spec Version 0.61). Clean-room from spec/
%% and packs/ only.
%%
%% A message is one value of a final IDL struct in OMG CDR, as hex text: a
%% 4-byte encapsulation header (the representation identifier and 2 option
%% bytes), then the members in line order, each aligned at an offset counted
%% from the byte after the header. XCDR version 1 aligns 8-byte values to 8,
%% version 2 to 4 and puts a DHEADER before a collection whose element is not
%% primitive (rulings 8 and 9).
%%
%% Lines (gt_pack): {field, Key, {cdr, Type}, Tr, TypeText, Opts},
%% {const, {cdr, Type}, Value, Text}, {wh, N, Value, Text} and
%% {group, List, {cdr, seq | {array, N}}, none, Body, SpecText}.
-module(gt_cdr).
-compile({no_auto_import, [size/1]}).
-export([type/1, size/1, default_transform/1, scalable/1, integral/1, const_max/1]).
-export([decode/2, encode/4]).

%% ===================================================================
%% types
%% ===================================================================
type(B) ->
    Types = [int8, uint8, char8, octet, bool, int16, uint16, int32, uint32, int64, uint64,
             float32, float64, enum8, enum16, enum32, string],
    case [T || T <- Types, atom_to_binary(T) =:= B] of
        [T] -> {ok, T};
        [] -> error
    end.

%% The size of a value (a string: its length field).
size(T) when T =:= int8; T =:= uint8; T =:= char8; T =:= octet; T =:= bool; T =:= enum8 -> 1;
size(T) when T =:= int16; T =:= uint16; T =:= enum16 -> 2;
size(T) when T =:= int32; T =:= uint32; T =:= enum32; T =:= float32; T =:= string -> 4;
size(T) when T =:= int64; T =:= uint64; T =:= float64 -> 8.

%% 8-byte values align to 8 under cdr 1 and to 4 under cdr 2.
align(T, Ver) ->
    case size(T) of
        8 when Ver =:= 2 -> 4;
        S -> S
    end.

default_transform(T) when T =:= float32; T =:= float64 -> float;
default_transform(bool) -> bool;
default_transform(string) -> string;
default_transform(_) -> int.

%% The types `uscale` and `sscale` may stand on (ruling 23).
scalable(T) ->
    lists:member(T, [int8, uint8, int16, uint16, int32, uint32, int64, uint64, octet]).

%% A type whose value is an integer on the wire (every type but the floats
%% and string).
integral(T) -> not lists:member(T, [float32, float64, string]).

%% The largest value of a `const` line: its size, unsigned; bool 0 or 1.
const_max(bool) -> 1;
const_max(T) -> (1 bsl (8 * size(T))) - 1.

signed(T) -> lists:member(T, [int8, int16, int32, int64, enum8, enum16, enum32]).

%% The model integers a type takes on encode (ruling 7).
range(bool) -> {0, 1};
range(uint64) -> {0, (1 bsl 63) - 1};
range(T) ->
    Bits = 8 * size(T),
    case signed(T) of
        true -> {-(1 bsl (Bits - 1)), (1 bsl (Bits - 1)) - 1};
        false -> {0, (1 bsl Bits) - 1}
    end.

%% A body is primitive when its only wire line is one field of a type other
%% than string and enum8/16/32 (ruling 8).
primitive(#{lines := Lines}) ->
    case [L || L <- Lines, lists:member(element(1, L), [field, const, group])] of
        [{field, _, {cdr, T}, _, _, _}] ->
            not lists:member(T, [string, enum8, enum16, enum32]);
        _ -> false
    end.

dheader(#{cdr := 2}, Body) -> not primitive(Body);
dheader(_, _) -> false.

malformed(Pack, Fmt, Args) ->
    gt_engine:conv_error('malformed-wire', Pack, Fmt, Args).

%% ===================================================================
%% decode
%% ===================================================================
%% Order of errors: the header, then the common lines (structural checks
%% raise at once); kind selection; the kind's lines; the trailing bytes;
%% then the first field failure (rulings 11 and 25).
decode(#{representation := <<R0, R1>>, common := Common} = Pack, Text) ->
    Bytes = gt_engine:unhex(Pack, Text),
    {Little, Body} =
        case Bytes of
            <<R0, I1, _Options:16, B/binary>> when (I1 band 16#FE) =:= (R1 band 16#FE) ->
                {I1 band 1 =:= 1, B};
            <<_:32, _/binary>> ->
                malformed(Pack, "the representation identifier ~s is not that of the pack",
                          [gt_hex:bytes_to_hex(binary:part(Bytes, 0, 2))]);
            _ -> malformed(Pack, "the input has ~p bytes, fewer than the 4 of the header",
                           [byte_size(Bytes)])
        end,
    St = #{pack => Pack, bin => Body, little => Little, ver => maps:get(cdr, Pack)},
    Acc0 = {#{}, #{}, [], 0},
    {Acc1, Raws} = scope(St, Common, Acc0, top),
    {_, _, _, Pos1} = Acc1,
    {Kind, Acc2} =
        case maps:get(has_kinds, Pack) of
            false -> {undefined, Acc1};
            true ->
                Holds = fun(Ls) ->
                                lists:all(fun({wh, N, Val, _}) ->
                                                  case maps:get(N, Raws, none) of
                                                      none -> false;
                                                      V -> gt_pack:when_match(V, Val)
                                                  end;
                                             (_) -> true
                                          end, Ls)
                        end,
                Chosen = case Holds(Common) of
                             true -> first(fun(#{lines := Ls}) -> Holds(Ls) end,
                                           maps:get(kinds, Pack));
                             false -> none
                         end,
                case Chosen of
                    none ->
                        %% no kind line is read: the trailing check runs
                        %% after the common lines (ruling 25)
                        trailing(St, Pos1),
                        gt_engine:conv_error('no-kind', Pack,
                                             "no kind's when lines hold for this message", []);
                    #{name := Name, lines := KLs} ->
                        {A, _} = scope(St, KLs, Acc1, inner),
                        {Name, A}
                end
        end,
    {Model, Lists, Failed, End} = Acc2,
    trailing(St, End),
    case [F || {K, F} <- lists:reverse(Failed), not maps:is_key(K, Model)] of
        [] -> ok;
        [Msg | _] -> erlang:error({convert_error, 'transform-decode', Msg})
    end,
    #{model => Model,
      lists => Lists,
      residue => [],
      src => maps:get(name, Pack),
      kind => case Kind of
                  undefined -> undefined;
                  _ -> {maps:get(name, Pack), Kind}
              end}.

first(_Pred, []) -> none;
first(Pred, [X | Rest]) ->
    case Pred(X) of
        true -> X;
        false -> first(Pred, Rest)
    end.

%% After the last line at most 3 bytes may remain, each zero (step 2).
trailing(#{bin := Bin, pack := Pack}, Pos) ->
    Rest = binary:part(Bin, Pos, byte_size(Bin) - Pos),
    case byte_size(Rest) =< 3 andalso lists:all(fun(B) -> B =:= 0 end, binary_to_list(Rest)) of
        true -> ok;
        false -> malformed(Pack, "~p bytes after the last member: ~s",
                           [byte_size(Rest), gt_hex:bytes_to_hex(binary:part(Rest, 0, min(8, byte_size(Rest))))])
    end.

%% The lines of a scope read in order. Acc = {Model, Lists, Failed, Pos};
%% Failed = [{Key, Message}], newest first. Mode `top` also gives the raw
%% unsigned value of each counted line (field, const, group) by its 1-based
%% position, for `when <n>` -> {Acc, Raws}.
scope(St, Lines, Acc0, Mode) ->
    {Acc, Raws, _} =
        lists:foldl(
          fun({field, Key, {cdr, Type}, Tr, TypeT, Opts}, {{M, Ls, F, Pos}, R, N}) ->
                  {Raw, Pos1} = read_value(St, Type, Pos),
                  %% the earliest line that gives its key a value is kept; a
                  %% later line of the key is read only for its `via` table,
                  %% whose missing entry fails the decode whichever line of
                  %% the key succeeds (ruling 26 of 0.64); a failed
                  %% transform of a later line changes nothing (ruling 27)
                  Have = maps:is_key(Key, M),
                  {M1, F1} =
                      case Have andalso element(1, Opts) =:= none of
                          true -> {M, F};
                          false ->
                              case field_value(St, Type, Tr, Raw, Key, TypeT, Opts) of
                                  {ok, V} when not Have -> {M#{Key => V}, F};
                                  {ok, _} -> {M, F};
                                  {error, Msg} when not Have -> {M, [{Key, Msg} | F]};
                                  {error, _} -> {M, F};
                                  {missing, Msg} -> {M, [{{missing, Key}, Msg} | F]}
                              end
                      end,
                  {{M1, Ls, F1, Pos1}, raw_put(Mode, N + 1, Raw, R), N + 1};
             ({const, {cdr, Type}, _Value, _T}, {{M, Ls, F, Pos}, R, N}) ->
                  {Raw, Pos1} = read_value(St, Type, Pos),
                  {{M, Ls, F, Pos1}, raw_put(Mode, N + 1, Raw, R), N + 1};
             ({group, List, {cdr, Spec}, _, Body, _}, {{M, Ls, F, Pos}, R, N}) ->
                  {Items, F1, Pos1} = read_group(St, Spec, Body, Pos, F),
                  {{M, Ls#{List => Items}, F1, Pos1}, R, N + 1};
             (_, A) -> A
          end, {Acc0, #{}, 0}, Lines),
    {Acc, Raws}.

raw_put(top, N, {uint, U}, R) -> R#{N => U};
raw_put(_, _, _, R) -> R.

%% Align, then take Size bytes -> {Bytes, NewPos}; the input ending inside
%% the value (or its padding) is malformed-wire.
take(#{bin := Bin, pack := Pack}, Align, Size, Pos, What) ->
    P1 = case Pos rem Align of
             0 -> Pos;
             X -> Pos + Align - X
         end,
    case P1 + Size =< byte_size(Bin) of
        true -> {binary:part(Bin, P1, Size), P1 + Size};
        false -> malformed(Pack, "the input ends inside ~s at offset ~p", [What, P1])
    end.

uint_of(#{little := true}, B) -> binary:decode_unsigned(B, little);
uint_of(_, B) -> binary:decode_unsigned(B, big).

read_uint32(St, Pos, What) ->
    {B, P1} = take(St, 4, 4, Pos, What),
    {uint_of(St, B), P1}.

%% A value's bytes -> {{uint, U} | {float, Bytes} | {string, Bytes}, Pos}.
%% A string's length and NUL are structural (Strings).
read_value(#{ver := Ver, bin := Bin, pack := Pack} = St, string, Pos) ->
    {Len, P1} = read_uint32(St, Pos, "a string length"),
    case Len >= 1 of
        true -> ok;
        false -> malformed(Pack, "a string length of 0 at offset ~p", [P1 - 4])
    end,
    case Len =< byte_size(Bin) - P1 of
        true -> ok;
        false -> malformed(Pack, "a string of ~p bytes at offset ~p and ~p are left",
                           [Len, P1, byte_size(Bin) - P1])
    end,
    _ = Ver,
    case binary:part(Bin, P1, Len) of
        <<S:(Len - 1)/binary, 0>> -> {{string, S}, P1 + Len};
        _ -> malformed(Pack, "the string at offset ~p does not end with a NUL", [P1])
    end;
read_value(#{ver := Ver} = St, Type, Pos) ->
    Size = size(Type),
    {B, P1} = take(St, align(Type, Ver), Size, Pos, atom_to_list(Type)),
    case Type of
        float32 -> {{float, B}, P1};
        float64 -> {{float, B}, P1};
        _ -> {{uint, uint_of(St, B)}, P1}
    end.

%% A field's model value -> {ok, V} | {error, Message} (the transform
%% failed) | {missing, Message} (the `via` table has no entry for the value,
%% which no other line of the key forgives: its failure is kept under the
%% key {missing, Key}, never a key of the model).
field_value(#{pack := Pack} = St, Type, Tr, Raw, Key, TypeT, Opts) ->
    Failed = fun() ->
                     lists:flatten(io_lib:format("~s: format ~s: field ~s (~s) cannot be decoded",
                                                 ['transform-decode', maps:get(name, Pack), Key, TypeT]))
             end,
    try wire_decode(St, Type, Tr, Raw) of
        V0 ->
            try gt_engine:via_decode(Opts, V0, Tr, Key, TypeT, Pack) of
                V1 -> {ok, gt_engine:typemap_decode(Key, V1, Pack)}
            catch
                error:{convert_error, 'transform-decode', Msg} -> {missing, Msg};
                error:{convert_error, _, Msg} -> {error, Msg};
                _:_ -> {error, Failed()}
            end
    catch
        error:{convert_error, _, Msg} -> {error, Msg};
        _:_ -> {error, Failed()}
    end.

wire_decode(_St, string, string, {string, S}) ->
    %% a NUL before the last byte, or bytes that are not UTF-8
    nomatch = binary:match(S, <<0>>),
    S = unicode:characters_to_binary(S, utf8, utf8),
    S;
wire_decode(#{little := L}, float32, float, {float, B}) ->
    case L of
        true -> <<F:32/little-float>> = B, float(F);
        false -> <<F:32/big-float>> = B, float(F)
    end;
wire_decode(#{little := L}, float64, float, {float, B}) ->
    case L of
        true -> <<F:64/little-float>> = B, F;
        false -> <<F:64/big-float>> = B, F
    end;
wire_decode(_St, bool, bool, {uint, U}) when U =:= 0; U =:= 1 -> U;
wire_decode(_St, Type, Tr, {uint, U}) when Type =/= bool ->
    I = case signed(Type) of
            true -> to_signed(U, 8 * size(Type));
            false -> U
        end,
    true = (Type =/= uint64) orelse (I =< (1 bsl 63) - 1),
    case Tr of
        int -> I;
        {uscale, Factor, Offset} -> finite(scale_decode(I, Factor, Offset));
        {sscale, Factor, Offset} -> finite(scale_decode(I, Factor, Offset))
    end.

to_signed(U, L) ->
    case U >= (1 bsl (L - 1)) of
        true -> U - (1 bsl L);
        false -> U
    end.

scale_decode(V, {dec, F}, Offset) -> float(V) * F + Offset;
scale_decode(V, {frac, Num, Den}, Offset) -> float(V) * Num / Den + Offset.

scale_encode(X, {dec, F}, Offset) -> (X - Offset) / F;
scale_encode(X, {frac, Num, Den}, Offset) -> (X - Offset) * Den / Num.

finite(F) when is_float(F) -> <<_:64/float>> = <<F:64/float>>, F.

%% A sequence or an array of structs -> {[Item], Failed, Pos}.
read_group(#{pack := Pack, bin := Bin} = St, Spec, Body, Pos, Failed) ->
    DH = dheader(Pack, Body),
    {Stated, Start} = case DH of
                          true ->
                              {D, P1} = read_uint32(St, Pos, "a DHEADER"),
                              {D, P1};
                          false -> {none, Pos}
                      end,
    {Count, P2} = case Spec of
                      seq -> read_uint32(St, Start, "a count");
                      {array, N} -> {N, Start}
                  end,
    %% one byte per element at least, before any memory is taken (step 4)
    case Count =< byte_size(Bin) - P2 of
        true -> ok;
        false -> malformed(Pack, "~p elements at offset ~p and ~p bytes are left",
                           [Count, P2, byte_size(Bin) - P2])
    end,
    gt_engine:items_reserve(Count, Pack),
    {RevItems, F1, P3} =
        lists:foldl(
          fun(_, {Is, F, P}) ->
                  {{M, Ls, FI, PI}, _} = scope(St, maps:get(lines, Body), {#{}, #{}, [], P}, inner),
                  Keep = [{{item, K}, Msg} || {K, Msg} <- FI, not maps:is_key(K, M)],
                  {[#{model => M, lists => Ls} | Is], Keep ++ F, PI}
          end, {[], Failed, P2}, lists:seq(1, Count)),
    case DH andalso P3 - Start =/= Stated of
        true -> malformed(Pack, "the DHEADER at offset ~p states ~p bytes and the collection takes ~p",
                          [Start - 4, Stated, P3 - Start]);
        false -> ok
    end,
    {lists:reverse(RevItems), F1, P3}.

%% ===================================================================
%% encode
%% ===================================================================
%% Lines: the selected scope (common, then the kind's); Defaults: the
%% scope's defaults. Big-endian unless representation's low bit is 1; the
%% body is padded with zero bytes to a multiple of 4 and the options are
%% 00 0p (ruling 5).
encode(#{representation := <<R0, R1>> = _Rep, common := Common} = Pack, Lines, Defaults, Entity) ->
    Little = R1 band 1 =:= 1,
    St = #{pack => Pack, little => Little, ver => maps:get(cdr, Pack)},
    KindLines = lists:nthtail(length(Common), Lines),
    Whens = fun(Ls) -> [{N, gt_pack:when_first(V)} || {wh, N, V, _} <- Ls] end,
    %% a kind's `when` value is written over a common one (ruling 28)
    Over = maps:from_list(Whens(Common) ++ Whens(KindLines)),
    Src = gt_engine:item_source(Entity, #{defaults => Defaults}),
    B1 = write_scope(St, Common, Src, <<>>, Over),
    B2 = write_scope(St, KindLines, Src, B1, #{}),
    Pad = (4 - byte_size(B2) rem 4) rem 4,
    gt_hex:bytes_to_hex(<<R0, R1, 0, Pad, B2/binary, 0:(8 * Pad)>>).

pad_to(Bin, Align) ->
    case byte_size(Bin) rem Align of
        0 -> Bin;
        X -> <<Bin/binary, 0:(8 * (Align - X))>>
    end.

put_uint(#{little := true}, U, Size) -> <<U:(8 * Size)/little>>;
put_uint(_, U, Size) -> <<U:(8 * Size)/big>>.

%% The lines of a scope appended to Bin. Over maps the 1-based position of
%% a counted line to the `when` value written over it.
write_scope(St, Lines, Src, Bin0, Over) ->
    {Bin, _} =
        lists:foldl(
          fun({field, Key, {cdr, Type}, Tr, TypeT, Opts}, {Bin, N}) ->
                  case maps:find(N + 1, Over) of
                      {ok, W} -> {write_raw(St, Type, W, Bin), N + 1};
                      error -> {write_field(St, Key, Type, Tr, TypeT, Opts, Src, Bin), N + 1}
                  end;
             ({const, {cdr, Type}, Value, _}, {Bin, N}) ->
                  W = maps:get(N + 1, Over, Value),
                  {write_raw(St, Type, W, Bin), N + 1};
             ({group, List, {cdr, Spec}, _, Body, _}, {Bin, N}) ->
                  {write_group(St, List, Spec, Body, Src, Bin), N + 1};
             (_, A) -> A
          end, {Bin0, 0}, Lines),
    Bin.

%% An unsigned value of the type's size (a `when` or `const` value).
write_raw(#{ver := Ver} = St, Type, U, Bin) ->
    Size = size(Type),
    <<(pad_to(Bin, align(Type, Ver)))/binary, (put_uint(St, U, Size))/binary>>.

write_field(#{pack := Pack, ver := Ver} = St, Key, Type, Tr, TypeT, Opts, Src, Bin) ->
    Value = case gt_engine:line_value(Src, Key, Opts) of
                {ok, V0} ->
                    gt_engine:guard_encode(Pack, Key, TypeT,
                                           fun() -> gt_engine:wire_value(Pack, Key, Tr, Opts, V0) end);
                error -> absent
            end,
    case Type of
        string ->
            S = case Value of
                    absent -> <<>>;
                    _ -> Value
                end,
            ok = gt_engine:guard_encode(Pack, Key, TypeT,
                                        fun() -> true = is_binary(S),
                                                 nomatch = binary:match(S, <<0>>),
                                                 ok
                                        end),
            Len = byte_size(S) + 1,
            <<(pad_to(Bin, 4))/binary, (put_uint(St, Len, 4))/binary, S/binary, 0>>;
        _ ->
            Bytes = case Value of
                        absent -> <<0:(8 * size(Type))>>;
                        _ -> gt_engine:guard_encode(Pack, Key, TypeT,
                                                    fun() -> wire_encode(St, Type, Tr, Value) end)
                    end,
            <<(pad_to(Bin, align(Type, Ver)))/binary, Bytes/binary>>
    end.

wire_encode(#{little := L}, float32, float, V) when is_number(V) ->
    case L of
        true -> <<(float(V)):32/little-float>>;
        false -> <<(float(V)):32/big-float>>
    end;
wire_encode(#{little := L}, float64, float, V) when is_number(V) ->
    case L of
        true -> <<(float(V)):64/little-float>>;
        false -> <<(float(V)):64/big-float>>
    end;
wire_encode(St, Type, Tr, V) ->
    I = case Tr of
            int when is_integer(V) -> V;
            bool when is_integer(V) -> V;
            {uscale, F, O} when is_number(V) -> round(scale_encode(float(V), F, O));
            {sscale, F, O} when is_number(V) -> round(scale_encode(float(V), F, O))
        end,
    {Lo, Hi} = range(Type),
    true = I >= Lo andalso I =< Hi,
    Size = size(Type),
    put_uint(St, I band ((1 bsl (8 * Size)) - 1), Size).

%% A sequence (count, then elements) or an array (elements); under cdr 2 a
%% DHEADER first when the element is not primitive.
write_group(#{pack := Pack} = St, List, Spec, Body, {_, Lists, _}, Bin0) ->
    Items = case {maps:find(List, Lists), Spec} of
                {{ok, Is}, seq} -> Is;
                {error, seq} -> [];
                {{ok, Is}, {array, N}} when length(Is) =:= N -> Is;
                {{ok, Is}, {array, N}} ->
                    gt_engine:conv_error('transform-encode', Pack,
                                         "list ~s has ~p items and the array ~p",
                                         [List, length(Is), N]);
                {error, {array, N}} ->
                    gt_engine:conv_error('transform-encode', Pack,
                                         "list ~s is absent and the array needs ~p items", [List, N])
            end,
    DH = dheader(Pack, Body),
    {Bin1, At} = case DH of
                     true ->
                         B = pad_to(Bin0, 4),
                         {<<B/binary, 0:32>>, byte_size(B)};
                     false -> {Bin0, none}
                 end,
    Bin2 = case Spec of
               seq -> <<(pad_to(Bin1, 4))/binary, (put_uint(St, length(Items), 4))/binary>>;
               _ -> Bin1
           end,
    Bin3 = lists:foldl(
             fun(Item, B) ->
                     write_scope(St, maps:get(lines, Body), gt_engine:item_source(Item, Body), B, #{})
             end, Bin2, Items),
    case DH of
        true ->
            Len = byte_size(Bin3) - At - 4,
            <<Before:At/binary, _:32, After/binary>> = Bin3,
            <<Before/binary, (put_uint(St, Len, 4))/binary, After/binary>>;
        false -> Bin3
    end.
