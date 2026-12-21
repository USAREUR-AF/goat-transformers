%% gt_pack: parse a pack.def into a pack map (engine-spec Versions 0.1 - 0.14).
%% Clean-room implementation from spec/engine-spec.md and the packs only.
%%
%% Pack = #{name, version, wire, root, word_bytes, layout, bit_order, typemap,
%%          tables => #{Table => #{dec, enc, type}},
%%          distribution, sources, uses, has_kinds,
%%          common => [Line], defaults => [{Key, ValueText}],
%%          kinds => [Kind]}
%% Kind = #{name, root, requires => [Key], lines => [Line],
%%          defaults => [{Key, ValueText}]}
%% Line = {field, Key, Loc, Transform, LocText, Opts}
%%      | {wh, Loc, Value, LocText}          % `when`
%%      | {const, Loc, Value, LocText}
%%   a part line (0.64) has the Transform {part, Sep, N, Unlisted}, a const
%%   part the Value {part, Sep, N, Text}
%%      | {element, [ElementName], PathText}   (xml, 0.18; decode ignores it)
%%      | {group, List, GroupLoc, Spec, Body, LocText}
%%      | {gate, {BitOffset, Len}, Negated, [Value], Body, LocText}   (bits, 0.17)
%%   a gate block's Body = #{lines => [Line], defaults => [{Key, ValueText}]}:
%%          its `field`, `const` and nested gate lines, and its defaults
%%   Body = #{lines => [Line], defaults => [{Key, ValueText}]}; the locators
%%          of its lines are relative to one item
%%   Spec = none | {ItemBits, {loc, {BitOffset, Len}} | {fixed, N}}   (bits)
%%   GroupLoc, by wire:
%%     xml      [ElementName]: the items are the children named by the last
%%              name under the first element matched by the names before it
%%     geojson  {prop, Name} | {top, Name}; inside a group a json path
%%     json     [MemberName]
%%     protobuf [FieldNumber]
%%     bits     BitOffset of the first item in its scope
%%     text     the index of the item's first field; Spec {text_item, N}
%%   Key, LocText :: binary()
%%   Opts = {Via :: none | TableName, Swap, Trim, Optional, Absent, With, Ext}
%%   Ext = #{null => true, implicit => true, range => {MinText, MaxText, Wrap},
%%           absent_ranges => [{ge | le, N}]}: the options of Version 0.56;
%%     Absent then holds the exact sentinels only (none when there is none)
%%   With = none | Key: the line writes only when the scope holds Key (0.18)
%%   Absent = none | [Sentinel] (Version 0.9), the first is the one written:
%%     bits, and protobuf pvarint psint pdouble pfloat: the raw unsigned integer
%%     protobuf pstring, xml: the text
%%     json, geojson: {num, CanonicalText} | {bool, Text} | {str, Text}
%%   Loc, by wire:
%%     xml      {[ElementName :: binary()], {attr, binary()} | text}
%%     geojson  {geom, 1 | 2 | 3} | {prop, binary()} | {top, binary()}
%%     json     [MemberName :: binary()]; inside a group `.` is []
%%     bits     {BitOffsetInScope, Len}
%%     protobuf [FieldNumber]; inside a group `.` is []
%%     text     {fld, I} | {col, I, From, Len} | {pair, I, J}; inside a group
%%              relative to the item's first field
%%     tlv      {[Tag], Size :: none | 1..8}
%%     cbor     [{i, Integer} | {t, Text} | {p, Index}]; inside a group `.` is
%%              [] (gt_cbor, Version 0.28); a group may be at [] (`group <list> .`)
%%   A text pack also has delimiter (binary() | none), start (binary(), <<>>
%%   for none) and checksum (none | nmea).
%%   A bits pack has armor (hex | sixbit, 0.14); every pack carries the key.
%%   A tlv pack also has tag_enc (ber_oid | 1 | 2 | 4), len_enc (ber | 1 | 2 |
%%   4), key (none | binary()) and sum16 (none | {sum16 | crc32, Tag}, 0.27).
%%   A cbor pack also has cbor_top (map | array) and cbor_tag (none | N).
%%   Inside a group a geojson pack uses the json locators.
%%   `when` Value: bits -> integer(); protobuf -> present | integer();
%%                 text wires -> present | {text, binary(), Forced :: boolean()}
%%                 tlv -> present | {uint, integer()}
%%                 cbor -> present | {int, integer()} | {bool, boolean()} | {text, binary()}
%%   `const` Value: as a `when` value, never `present`.
%%
%% gt_engine:load_pack/2 checks the pack against the loaded modules, types the
%% defaults and adds the lookup indexes (index/1).
-module(gt_pack).
-include("gt_wires.hrl").
-define(NO_OPTS, {none, false, false, false, none, none, #{}}).
%% the list of the group an `extensions` line makes (0.62)
-define(EXT_LIST, <<"!extensions">>).
-define(UPER_LOC(S), (binary_part(S, 0, min(4, byte_size(S))) =:= <<"int:">> orelse
                      binary_part(S, 0, min(5, byte_size(S))) =:= <<"enum:">> orelse
                      binary_part(S, 0, min(6, byte_size(S))) =:= <<"chars:">> orelse
                      binary_part(S, 0, min(7, byte_size(S))) =:= <<"octets:">>)).
-export([parse/1, tokens/1, tokens_lax/1, load_error/3, distribution_atom/1,
         require_marking/2, yields/1, model_keys/1, key_names_marked/1, named/1,
         index/1, factor/1, number/1, when_match/2, when_first/1, req_key/1,
         as_holds/2, as_match/2, lenrefs/1, inner_modes/1, seq_bodies/1]).
%% for gt_text
-export([text_loc_indexes/1]).
%% Version 0.62
-export([ext_marker/2, ext_marker_of/1, ext_key_ok/1]).

%% Parse a pack.def text (binary or string) -> pack map. Line errors are
%% raised as the file is read; then the checks that need the whole file; then
%% missing-distribution and missing-source. The checks against the loaded
%% modules run in gt_engine:load_pack/2.
parse(Text) when is_list(Text) -> parse(unicode:characters_to_binary(Text));
parse(Bin) ->
    RawLines = binary:split(Bin, <<"\n">>, [global]),
    %% the layout, the word size and whether the pack has kinds are read
    %% ahead, leniently; every line is checked when it is read below
    Lax = [T || L <- RawLines, T <- [tokens_lax(L)], T =/= []],
    Layout = case first_arg(<<"layout">>, Lax) of
                 <<"sequential">> -> sequential;
                 _ -> fixed
             end,
    Base = #{name => undefined, version => undefined,
             wire => undefined,
             root => undefined,
             word_bytes => first_arg(<<"word_bytes">>, Lax),
             layout => Layout,
             bit_order => lsb,
             %% in a sequential pack a `kind` line may belong to a group
             %% body; the flag is set when a kind of the message opens
             has_kinds => Layout =/= sequential andalso
                 lists:any(fun([<<"kind">> | _]) -> true; (_) -> false end, Lax),
             typemap => [], tables => #{}, table_names => [],
             distribution => undefined, sources => [], uses => [],
             common => [], defaults => [], kinds => [], kind_names => #{},
             delimiter => <<",">>, start => <<>>, checksum => none, text_seen => #{},
             tag_enc => ber_oid, len_enc => ber, key => none, sum16 => none, tlv_seen => #{},
             %% the `cdr` wire (Version 0.61)
             cdr => undefined, representation => undefined, cdr_seen => #{},
             armor => hex, armor_seen => false, framing => none,
             encoding => none, encoding_seen => false,
             cur => common, late => [], gstack => [], sstack => [], bstack => [],
             vchecks => [], has_switch => false, switch_n => 0, at_errs => [],
             headers => #{}, listed_seen => false, charsets => []},
    P0 = lists:foldl(fun(L, P) ->
                             case tokens(L) of
                                 [] -> P;
                                 T -> line(T, P)
                             end
                     end, Base, RawLines),
    %% after the file (ruling 5b of 0.11): missing-format, missing-version,
    %% missing-wire; then the checks that need the whole file; then
    %% missing-distribution and missing-source
    case maps:get(name, P0) of
        undefined -> load_error('missing-format', "the pack has no format line", []);
        _ -> ok
    end,
    case maps:get(version, P0) of
        undefined -> load_error('missing-version', "pack ~s has no version line", [name_str(P0)]);
        _ -> ok
    end,
    case maps:get(wire, P0) of
        undefined -> load_error('missing-wire', "pack ~s has no wire line", [name_str(P0)]);
        _ -> ok
    end,
    P1 = close_kind(P0),
    Tables = finish_tables(P1),
    Wire = maps:get(wire, P1),
    %% the checks that need the whole file, in file order (ruling 25 of 0.5)
    lists:foreach(
      fun({bad, Fmt, Args}) -> load_error('bad-directive', Fmt, Args);
         ({raw, Kind, Msg}) -> erlang:error({load_error, Kind, Msg});
         ({text_only, _Dir}) when Wire =:= text -> ok;
         ({tlv_only, _Dir}) when Wire =:= tlv -> ok;
         %% `tag` names two forms: 0.13's on tlv and 0.28's on cbor
         ({tag_dir, Args}) ->
              Text = lists:join(" ", [binary_to_list(A) || A <- Args]),
              case Wire of
                  tlv ->
                      case tlv_value(tag, Args) of
                          {ok, _, _} -> ok;
                          error -> load_error('bad-directive', "tag ~s is not a form the tlv wire allows",
                                              [Text])
                      end;
                  cbor ->
                      case ?CBOR(gt_cbor:tag_value(Args)) of
                          {ok, _} -> ok;
                          error -> load_error('bad-directive',
                                              "tag ~s is not a decimal from 0 to 2^64-1 with no leading zero",
                                              [Text])
                      end;
                  _ -> load_error('bad-directive', "tag ~s is valid only on a tlv or cbor wire, not ~s",
                                  [Text, Wire])
              end;
         ({cdr_only, _Dir}) when Wire =:= cdr -> ok;
         ({cdr_only, Dir}) ->
              load_error('bad-directive', "~s is valid only on a cdr wire, not ~s", [Dir, Wire]);
         ({cdr_when, N, Val, Text}) ->
              cdr_when_check(N, Val, Text, lists:reverse(maps:get(common, P1)));
         ({bits_only, _Dir}) when Wire =:= bits -> ok;
         ({bits_only, Dir}) ->
              load_error('bad-directive', "~s is valid only on a bits wire, not ~s", [Dir, Wire]);
         (need_msb) ->
              %% `armor sixbit` needs `bit_order msb`, wherever that line stands
              case maps:get(bit_order, P1) of
                  msb -> ok;
                  _ -> load_error('bad-directive', "armor sixbit needs bit_order msb", [])
              end;
         (no_whole) ->
              %% ruling 3 of 0.14
              case maps:get(armor, P1) of
                  sixbit -> load_error('bad-directive',
                                       "length ... whole in a pack with armor sixbit", []);
                  _ -> ok
              end;
         ({tlv_only, Text}) ->
              load_error('bad-directive', "~s is valid only on a tlv wire, not ~s", [Text, Wire]);
         ({text_only, Dir}) ->
              load_error('bad-directive', "~s is valid only on a text wire, not ~s", [Dir, Wire]);
         (uper_header) ->
              %% `encoding uper` needs layout sequential and bit_order msb,
              %% and is refused with armor sixbit (0.19, ruling 11)
              case {maps:get(layout, P1), maps:get(bit_order, P1), maps:get(armor, P1)} of
                  {sequential, msb, hex} -> ok;
                  {sequential, msb, _} ->
                      load_error('bad-directive', "encoding uper with armor sixbit", []);
                  _ -> load_error('bad-directive',
                                  "encoding uper needs layout sequential and bit_order msb", [])
              end;
         (framing_header) ->
              case {maps:get(armor, P1), maps:get(encoding, P1)} of
                  {sixbit, _} -> load_error('bad-directive', "framing self in a pack with armor sixbit", []);
                  {_, uper} -> load_error('bad-directive', "framing self in a pack with encoding uper", []);
                  _ -> ok
              end;
         (inner_header) ->
              case {maps:get(armor, P1), maps:get(encoding, P1)} of
                  {sixbit, _} -> load_error('bad-directive', "inner in a pack with armor sixbit", []);
                  {_, uper} -> load_error('bad-directive', "inner in a pack with encoding uper", []);
                  _ -> ok
              end;
         ({need_uper, What}) ->
              %% ruling 9 of 0.19
              case maps:get(encoding, P1) of
                  uper -> ok;
                  _ -> load_error('bad-directive', "~s outside a pack with encoding uper", [What])
              end;
         %% a width is read on bits only (rulings 8, 14 and 17 of 0.46)
         ({charset_width, Name, Size, WidthS}) when Wire =:= bits ->
              case uint(WidthS) of
                  W when is_integer(W), W =< 8, 1 bsl W >= Size, W >= 1 -> ok;
                  _ -> load_error('bad-directive',
                                  "charset ~s: the width ~s is not one its ~p characters allow",
                                  [Name, WidthS, Size])
              end;
         ({charset_width, _, _, _}) -> ok;
         ({charcode, Tr, TrS, Len}) -> charcode_check(Tr, TrS, Len, P1);
         ({via, Table}) ->
              case maps:is_key(Table, Tables) of
                  true -> ok;
                  false -> load_error('bad-directive',
                                      "via names table ~s, which has no map line", [Table])
              end
      end, lists:reverse(maps:get(late, P1))),
    ext_file_checks(P1),
    %% the bans of ruling 9 of 0.30, after the syntax checks of `as` and
    %% before the other checks that need the whole file (ruling 16)
    case Layout of
        sequential -> as_bans(lists:reverse(maps:get(common, P1)), maps:get(kinds, P1));
        fixed -> ok
    end,
    case maps:get(gstack, P0) of
        [] -> ok;
        [#{list := Open} | _] ->
            load_error('bad-directive', "group ~s has no end line", [Open])
    end,
    case maps:get(bstack, P0) of
        [] -> ok;
        [#{loct := GateLoc} | _] ->
            load_error('bad-directive', "the gate block if ~s has no end line", [GateLoc])
    end,
    case maps:get(sstack, P0) of
        [] -> ok;
        [#{type := Type} | _] ->
            load_error('bad-directive', "a ~s block has no end line", [Type])
    end,
    P2 = charcode_lines(P1#{common := lists:reverse(maps:get(common, P1)),
                            kinds := lists:reverse(maps:get(kinds, P1))}),
    case Wire of
        xml -> check_roots(P2);
        _ -> ok
    end,
    case {Wire, Layout, maps:get(word_bytes, P2)} of
        {bits, fixed, undefined} ->
            load_error('bad-directive', "the fixed-layout bits pack ~s has no word_bytes line",
                       [name_str(P2)]);
        _ -> ok
    end,
    part_checks(P2),
    case Wire of
        text -> text_checks(P2);
        tlv -> tlv_checks(P2);
        cdr -> cdr_checks(P2);
        _ -> ok
    end,
    P3 = case Layout of
             sequential -> seq_resolve(P2);
             fixed ->
                 check_scopes(P2),
                 case Wire of
                     cbor -> ?CBOR(gt_cbor:prepare(P2));
                     _ -> P2
                 end
         end,
    P = maps:without([cur, late, kind_names, table_names, gstack, sstack, text_seen, tlv_seen,
                      cdr_seen,
                      headers, listed_seen, armor_seen, body_kind_seen, bstack,
                      encoding_seen, charsets],
                     P3#{vchecks := lists:reverse(maps:get(vchecks, P1)),
                         extends => lists:reverse(maps:get(extends, P1, [])),
                         ext_container => maps:get(ext_conts, P1, []) =/= [],
                         defaults := lists:reverse(maps:get(defaults, P1)),
                         typemap := lists:reverse(maps:get(typemap, P1)),
                         sources := lists:reverse(maps:get(sources, P1)),
                         uses := lists:reverse(maps:get(uses, P1)),
                         tables := Tables,
                         %% the `at` errors (0.33): the form, in file order,
                         %% then the windows that are not fixed (ruling 10)
                         at_errs := lists:reverse(maps:get(at_errs, P1)) ++
                             case Layout of
                                 sequential -> window_errors(maps:get(common, P3), maps:get(kinds, P3));
                                 fixed -> []
                             end}),
    require_marking(["pack ", name_str(P)], P),
    P.

%% An xml pack needs a root for every message: the pack's, or one per kind.
check_roots(#{root := Root, kinds := Kinds, has_kinds := HasKinds} = P) ->
    Missing = case HasKinds of
                  false -> Root =:= undefined;
                  true -> Root =:= undefined andalso
                              lists:any(fun(#{root := R}) -> R =:= undefined end, Kinds)
              end,
    case Missing of
        true -> load_error('missing-root', "xml pack ~s has no root line", [name_str(P)]);
        false -> ok
    end.

%% Value of the first `<Directive> <arg>` line, interpreted: the wire and the
%% word size are needed to read every field and when line.
first_arg(Dir, Lines) ->
    case [A || [D, A] <- Lines, D =:= Dir] of
        [] -> undefined;
        [A | _] when Dir =:= <<"layout">> -> A;
        [A | _] when Dir =:= <<"word_bytes">> ->
            case uint(A) of
                N when is_integer(N), N >= 1 -> N;
                _ -> undefined
            end
    end.

name_str(#{name := undefined}) -> "?";
name_str(#{name := N}) -> N.

%% A pack or module must carry a distribution line and at least one source.
require_marking(What, #{distribution := D, sources := S}) ->
    case D of
        undefined -> load_error('missing-distribution', "~s has no distribution line", [What]);
        _ -> ok
    end,
    case S of
        [] -> load_error('missing-source', "~s has no source line", [What]);
        _ -> ok
    end.

%% Raise a load error. Kind is the spec's error kind as an atom; the message
%% begins with the kind and a colon.
load_error(Kind, Fmt, Args) ->
    Msg = lists:flatten(io_lib:format("~s: " ++ Fmt, [Kind | Args])),
    erlang:error({load_error, Kind, Msg}).

distribution_atom(<<"public">>) -> public;
distribution_atom(<<"controlled">>) -> controlled;
distribution_atom(D) when is_list(D) -> distribution_atom(list_to_binary(D));
distribution_atom(D) ->
    load_error('bad-directive', "distribution ~s is neither public nor controlled", [D]).

%% The model type a transform yields.
yields(string)  -> string;
yields(pstring) -> string;
yields(ascii)   -> string;
yields(sixbit)  -> string;
yields(float)   -> float;
yields({linscale, _, _}) -> float;
yields({uscale, _, _}) -> float;
yields({sscale, _, _}) -> float;
yields({uscale, _, _, _}) -> float;
yields({sscale, _, _, _}) -> float;
yields(f32)     -> float;
yields({uiscale, _, _, _}) -> int;
yields({siscale, _, _, _}) -> int;
yields({iscale, _, _, _}) -> int;
yields(smag) -> int;
yields({smscale, _, _}) -> float;
yields({f32scale, _, _}) -> float;
yields({f64scale, _, _}) -> float;
yields({scale, _, _}) -> float;
yields({chars, _}) -> string;
yields({chars_stop, _, _}) -> string;
yields(octal) -> string;
yields({part, _, _, _}) -> string;             % 0.64
yields({charcode, codenum, _}) -> int;       % 0.46
yields({charcode, _, _}) -> string;
yields(f64)     -> float;
yields(utf8)    -> string;
yields(text)    -> string;
yields(bytes)   -> string;
yields(epoch_s) -> int;
yields(hex)     -> string;
yields(pdouble) -> float;
yields(pfloat)  -> float;
yields(int)        -> int;
yields(iso8601_ms) -> int;
yields(iso8601_short) -> int;
yields(iso8601_s) -> int;
yields(iso8601_si) -> int;
yields(bool)       -> int;
yields(uint)       -> int;
yields(twos)       -> int;
yields(pvarint)    -> int;
yields(psint)      -> int;
yields({int_w, _})    -> int;
yields({dec, _, _})   -> float;
yields({dm, _, _, _, _}) -> float;
yields({hms, _})      -> float;
yields({hms_dmy, _})  -> int.

%% Every model name the pack uses, for the load checks -> [{Name, How}]:
%%   {field, Transform, Via}   a `field` line, also inside a group
%%   list                      the list of a `group` line
%%   requires                  a key or list of a `requires` line
%%   default                   the key of a `default` line, also inside a group
%%   as                        the key of a `when ... as` line (0.30)
named(#{common := Common, defaults := Ds, kinds := Kinds}) ->
    Scopes = [{Common, Ds} | [{maps:get(lines, K), maps:get(defaults, K)} || K <- Kinds]],
    lists:append([named_scope(Ls, D) || {Ls, D} <- Scopes])
        ++ [req_named(K) || Kd <- Kinds, K <- maps:get(requires, Kd)].

req_named({K, _}) -> {K, requires_eq};
req_named(K) -> {K, requires}.

named_scope(Lines, Defaults) ->
    lists:append(
      [case L of
           {field, K, _, Tr, _, Opts} ->
               [{K, {field, Tr, element(1, Opts)}} | range_named(K, element(7, Opts))]
                   ++ with_named(element(6, Opts));
           {group, ?EXT_LIST, _, _, _, _} -> [];
           {group, List, _, _, #{lines := Ls, defaults := Ds}, _} ->
               [{List, list} | named_scope(Ls, Ds)];
           {gate, _, _, _, #{lines := Ls, defaults := Ds}, _} -> named_scope(Ls, Ds);
           {sfield, [{K1, Via1} | Also], _, Tr, _, _, _, _, With, SExt} ->
               [{K1, {field, Tr, Via1}} | range_named(K1, SExt)]
                   ++ [{K, {field, Tr, Via}} || {K, Via} <- Also] ++ with_named(With);
           %% the key of `when ... as` (0.30), declared int
           {swhen, _, _, K, _, _} when K =/= none -> [{K, as}];
           {sgroup, List, _, #{lines := Ls, defaults := Ds, kinds := Ks}} ->
               [{List, list} | named_scope(Ls, Ds)] ++
                   lists:append([named_scope(maps:get(lines, K), maps:get(defaults, K))
                                 || K <- Ks]) ++
                   [req_named(R) || K <- Ks, R <- maps:get(requires, K)];
           {switch, _, _, Cases, Else} ->
               lists:append([named_scope(maps:get(lines, C), maps:get(defaults, C))
                             || C <- switch_bodies(Cases, Else)]);
           _ ->
               case seq_bodies(L) of
                   [] -> [];
                   Bodies -> named_scope(lists:append(Bodies), [])
               end
       end || L <- Lines]) ++ [{K, default} || {K, _} <- Defaults].

%% A `range` (0.56) is checked against its key's type right after the
%% key-type-mismatch check of its line (the order of 0.4).
range_named(K, #{range := {Min, Max, _}}) -> [{K, {range, Min, Max}}];
range_named(_, _) -> [].

%% The key of a `with` option is checked as a `requires` key is (0.18).
with_named(none) -> [];
with_named(K) -> [{K, requires}].

%% The bodies of a sequential block line that belong to the scope the line
%% stands in (`if`, `opt`, `length`, `chain`).
seq_bodies({ifb, _, Body}) -> [Body];
seq_bodies({opt, Body}) -> [Body];
seq_bodies({len, _, _, _, _, Body}) -> [Body];
seq_bodies({lenref, _, _, Body}) -> [Body];
seq_bodies({chain, First, Rest, _}) -> [First | Rest];
seq_bodies({uext, Body}) -> [Body];
seq_bodies({uchoice, _, _, Alts}) -> [Body || {_, Body} <- Alts];
seq_bodies({switch, _, _, Cases, Else}) -> [maps:get(lines, C) || C <- switch_bodies(Cases, Else)];
seq_bodies(_) -> [].

%% The cases of a switch line, then its else when it has one.
switch_bodies(Cases, none) -> Cases;
switch_bodies(Cases, Else) -> Cases ++ [Else].

%% Union of mapped keys over common and all kinds, in first appearance order.
%% A list is named `<list>[]` and an item key `<list>[].<key>`, nested lists
%% likewise.
model_keys(P) ->
    Names = [K || K <- key_names_marked(P), is_binary(K)],
    {Keys, _} = lists:foldl(fun(K, {Acc, Seen}) ->
                                    case maps:is_key(K, Seen) of
                                        true -> {Acc, Seen};
                                        false -> {[K | Acc], Seen#{K => true}}
                                    end
                            end, {[], #{}}, Names),
    lists:reverse(Keys).

%% The entries of model_keys in reading order before duplicates are
%% dropped, with {inner, Format} at the place of each `inner` line (0.34).
key_names_marked(#{common := Common, kinds := Kinds}) ->
    lists:append([key_names(L, <<>>) || L <- [Common | [maps:get(lines, K) || K <- Kinds]]]).

key_names(Lines, Prefix) ->
    lists:append(
      [case L of
           {inner, F, _Partial, _Reach} -> [{inner, F}];
           {field, <<"!ext:", _/binary>>, _, _, _, _} -> [<<"extensions[]">>];
           {field, K, _, _, _, _} -> [<<Prefix/binary, K/binary>>];
           {group, ?EXT_LIST, _, _, _, _} -> [<<"extensions[]">>];
           {group, List, _, _, #{lines := Ls}, _} ->
               Name = <<Prefix/binary, List/binary, "[]">>,
               [Name | key_names(Ls, <<Name/binary, ".">>)];
           {gate, _, _, _, #{lines := Ls}, _} -> key_names(Ls, Prefix);
           {sfield, Keys, _, _, _, _, _, _, _, _SExt} -> [<<Prefix/binary, K/binary>> || {K, _} <- Keys];
           %% a `when ... as` key, at its line (ruling 5 of 0.30)
           {swhen, _, _, K, _, _} when K =/= none -> [<<Prefix/binary, K/binary>>];
           {sgroup, List, _, #{lines := Ls, kinds := Ks}} ->
               Name = <<Prefix/binary, List/binary, "[]">>,
               [Name | key_names(Ls ++ lists:append([maps:get(lines, K) || K <- Ks]),
                                 <<Name/binary, ".">>)];
           _ -> key_names(lists:append(seq_bodies(L)), Prefix)
       end || L <- Lines]).

%% Lookup indexes over the kinds: by name, and (xml) by root element name in
%% pack order, so that a catalog of several hundred kinds selects in one
%% lookup.
index(#{kinds := Kinds, root := PackRoot} = P) ->
    ByName = maps:from_list([{maps:get(name, K), K} || K <- Kinds]),
    ByRoot = lists:foldr(
               fun(#{root := R} = K, Acc) ->
                       Root = case R of undefined -> PackRoot; _ -> R end,
                       maps:update_with(Root, fun(L) -> [K | L] end, [K], Acc)
               end, #{}, Kinds),
    P#{kind_index => ByName, root_index => ByRoot}.

%% ===================================================================
%% directives
%% ===================================================================
%% One line. Inside a group `when`, `requires`, `root`, `kind`, `map` and
%% `typemap` are not allowed.
%% Each line is checked in the order of ruling 5b of 0.11: the quotes (by
%% tokens/1), the directive, the number of arguments, the `wire` line before
%% it, a repeated header line, the wire and distribution values; then the
%% transform, the locator, the field options and the `absent` values, which
%% raise {line_error, ...}. Any other failure of the line is checked after
%% the file is read, in file order.
line(Tokens, P0) ->
    P = try pre_line(Tokens, P0)
        catch error:{line_error, K, M} -> erlang:error({load_error, K, M})
        end,
    Tokens1 = case Tokens of
                  [<<"when">>, L, V, _ | _] = [_ | Args] ->
                      case when_form(Args, P) of
                          {as, {ok, Key, Opt}} -> [<<"when">>, L, V, {as, Key, Opt}];
                          %% `when <len> <values> at <offset> [as <key>]` (0.33)
                          {at, Off, Key, Opt} -> [<<"when">>, L, V, {at, Off, Key, Opt}];
                          %% refused after the file, or after the module checks
                          _ -> [<<"when">>, L, V]
                      end;
                  _ -> Tokens
              end,
    try dispatch(Tokens1, P)
    catch
        error:{line_error, Kind, Msg} -> erlang:error({load_error, Kind, Msg});
        error:{load_error, Kind, Msg} -> late({raw, Kind, Msg}, P)
    end.

%% A failure that is a line check (ruling 5b of 0.11).
line_error(Kind, Fmt, Args) ->
    Msg = lists:flatten(io_lib:format("~s: " ++ Fmt, [Kind | Args])),
    erlang:error({line_error, Kind, Msg}).

%% The directives of a pack (ruling 5 of 0.11).
pack_directives() ->
    [<<"format">>, <<"version">>, <<"distribution">>, <<"source">>, <<"uses">>, <<"wire">>,
     <<"root">>, <<"field">>, <<"when">>, <<"const">>, <<"kind">>, <<"requires">>,
     <<"default">>, <<"map">>, <<"typemap">>, <<"group">>, <<"end">>, <<"word_bytes">>,
     <<"bit_order">>, <<"layout">>, <<"also">>, <<"pad">>, <<"align">>, <<"presence">>,
     <<"if">>, <<"opt">>, <<"chain">>, <<"fx">>, <<"length">>, <<"delimiter">>,
     <<"start">>, <<"checksum">>,
     %% the `tlv` wire (Version 0.13)
     <<"tag">>, <<"key">>,
     %% six-bit armor (Version 0.14)
     <<"armor">>,
     %% an xml element written when empty (Version 0.18)
     <<"element">>,
     %% ASN.1 unaligned PER (Version 0.19): directives on every wire (ruling 21)
     <<"encoding">>, <<"ext">>, <<"choice">>, <<"alt">>,
     %% a switch on a decoded value (Version 0.20)
     <<"switch">>, <<"case">>, <<"else">>,
     %% a named count (Version 0.21)
     <<"count">>,
     %% a message of another pack inside a field (Version 0.34)
     <<"inner">>,
     %% a pack whose messages end by themselves (0.92)
     <<"framing">>,
     %% a character set (Version 0.46)
     <<"charset">>,
     %% the `cdr` wire (Version 0.61, ruling 10)
     <<"cdr">>, <<"representation">>,
     %% extension entries (Version 0.62)
     <<"extend">>, <<"extensions">>].

%% The lines that stand after the `wire` line (ruling 5b of 0.11).
after_wire() ->
    [<<"root">>, <<"field">>, <<"when">>, <<"const">>, <<"group">>, <<"end">>,
     <<"word_bytes">>, <<"bit_order">>, <<"layout">>, <<"also">>, <<"pad">>, <<"align">>,
     <<"presence">>, <<"if">>, <<"opt">>, <<"chain">>, <<"fx">>, <<"length">>,
     %% Version 0.34: `inner` stands after `wire` and `layout sequential`;
     %% 0.92: `framing` too
     <<"inner">>, <<"framing">>,
     %% Version 0.62 (its ruling 6)
     <<"extend">>, <<"extensions">>].

%% Does a directive take this number of arguments? (ruling 5e of 0.11)
arg_count_ok(Dir, N) ->
    One = [<<"format">>, <<"version">>, <<"distribution">>, <<"source">>, <<"uses">>,
           <<"wire">>, <<"root">>, <<"kind">>, <<"word_bytes">>, <<"bit_order">>,
           <<"layout">>, <<"pad">>, <<"align">>, <<"delimiter">>, <<"start">>,
           <<"checksum">>,
           %% ruling 13 of 0.14
           <<"armor">>,
           %% `element <path>` (0.18)
           <<"element">>,
           %% `encoding <none | uper>` and `alt <i>` (0.19)
           <<"encoding">>, <<"alt">>,
           %% `framing self` (0.92)
           <<"framing">>,
           %% `tag <n>` takes exactly one argument (0.28)
           <<"tag">>,
           %% the `cdr` wire (ruling 10 of 0.61)
           <<"cdr">>, <<"representation">>],
    case lists:member(Dir, One) of
        true -> N =:= 1;
        false ->
            case Dir of
                <<"field">> -> N >= 3;
                %% `extend <key> <loc> <type> [unit <u>] [<tr>]` (0.62)
                <<"extend">> -> N >= 3 andalso N =< 6;
                <<"extensions">> -> N =:= 1;
                <<"when">> -> N =:= 2;
                %% `inner <format> [partial]` (0.34)
                <<"inner">> -> N =:= 1 orelse N =:= 2;
                <<"const">> -> N =:= 2;
                <<"default">> -> N =:= 2;
                <<"map">> -> N =:= 3;
                <<"typemap">> -> N =:= 2;
                <<"group">> -> N >= 2;
                <<"presence">> -> N =:= 2;
                <<"end">> -> N =:= 0;
                <<"opt">> -> N =:= 0;
                <<"chain">> -> N =:= 0;
                <<"fx">> -> N =:= 0;
                %% `ext` and `choice <n> [ext]` (0.19)
                <<"ext">> -> N =:= 0;
                <<"choice">> -> N =:= 1 orelse N =:= 2;
                %% `charset <name> <characters> [<width>]` (0.46)
                <<"charset">> -> N =:= 2 orelse N =:= 3;
                %% a switch block (ruling 39 of 0.20)
                <<"switch">> -> N =:= 1;
                <<"case">> -> N =:= 1;
                <<"else">> -> N =:= 0;
                _ -> N >= 1                       % requires, also, if, length
            end
    end.

pre_line([Dir | Args], P0) ->
    %% only a one-argument `key` is the directive of the tlv wire; any other
    %% `key` is the model-module form (ruling 11 of 0.13)
    IsDirective = lists:member(Dir, pack_directives())
        andalso not (Dir =:= <<"key">> andalso length(Args) =/= 1),
    case IsDirective of
        true -> ok;
        false -> line_error('unknown-directive', "~s is not a directive of a pack", [Dir])
    end,
    %% `checksum sum16 <tag>` of the tlv wire takes two (ruling 12 of 0.13)
    CountOk = case {Dir, Args} of
                  {<<"checksum">>, [<<"sum16">>, _]} -> true;
                  %% and `checksum crc32 <tag>` (ruling 2 of 0.27)
                  {<<"checksum">>, [<<"crc32">>, _]} -> true;
                  %% `when <len> <values> as <key>` (0.30): the syntax of
                  %% `as` is checked after the file (ruling 16)
                  {<<"when">>, [_, _, <<"as">> | _]} -> true;
                  %% and `at <offset>` (0.33): its form is checked after
                  %% the module checks (ruling 10); any other third token
                  %% stays this check (ruling 29)
                  {<<"when">>, [_, _, <<"at">> | _]} -> true;
                  %% `const <locator> part:<sep>:<n> <text>` (ruling 23 of 0.64)
                  {<<"const">>, [_, PartS, _]} -> hd(binary:split(PartS, <<":">>)) =:= <<"part">>;
                  %% a cdr field line has no locator (0.61)
                  {<<"field">>, [_, _ | _]} when map_get(wire, P0) =:= cdr -> true;
                  _ -> arg_count_ok(Dir, length(Args))
              end,
    case CountOk of
        true -> ok;
        false -> line_error('bad-directive', "~s does not take ~p argument(s)", [Dir, length(Args)])
    end,
    Listed = lists:member(Dir, after_wire()),
    case Listed andalso maps:get(wire, P0) =:= undefined of
        true -> line_error('missing-wire', "~s stands before the wire line", [Dir]);
        false -> ok
    end,
    %% `extensions` on a wire other than xml and json (ruling 12 of 0.62)
    case {Dir, Args, maps:get(wire, P0)} of
        {<<"extensions">>, [_], W0} when W0 =/= xml, W0 =/= json ->
            line_error('extension-wire', "extensions on a ~s wire: only xml and json carry the list",
                       [W0]);
        %% `extend` on cdr, whose field lines have no locator: refused
        %% before the line's words are checked (ruling 20 of 0.62)
        {<<"extend">>, _, cdr} ->
            line_error('bad-directive', "extend is not a line of the cdr wire, whose field lines have no locator", []);
        _ -> ok
    end,
    Headers = maps:get(headers, P0),
    IsHeader = lists:member(Dir, [<<"format">>, <<"version">>, <<"wire">>, <<"distribution">>]),
    case IsHeader andalso maps:is_key(Dir, Headers) of
        true -> line_error('bad-directive', "a second ~s line", [Dir]);
        false -> ok
    end,
    P1 = case IsHeader of
             true -> P0#{headers := Headers#{Dir => true}};
             false -> P0
         end,
    P2 = case {Dir, Args} of
             {<<"wire">>, [W]} -> P1#{wire := wire_atom(W)};
             {<<"distribution">>, [D]} ->
                 case D of
                     <<"public">> -> P1;
                     <<"controlled">> -> P1;
                     _ -> line_error('bad-directive',
                                     "distribution ~s is neither public nor controlled", [D])
                 end;
             _ -> P1
         end,
    %% `layout sequential` stands before every line of the list
    case {Dir, Args, maps:get(listed_seen, P2)} of
        {<<"layout">>, [<<"sequential">>], true} ->
            line_error('bad-directive', "layout sequential stands after a line it must precede", []);
        _ -> ok
    end,
    P3 = case Listed andalso Dir =/= <<"layout">> of
             true -> P2#{listed_seen := true};
             false -> P2
         end,
    %% the parameters of a const part (rulings 11 and 23 of 0.64)
    case {Dir, Args} of
        {<<"const">>, [_, PartTr, _]} -> _ = part_transform(PartTr);
        _ -> ok
    end,
    case Dir of
        <<"when">> ->
            case when_form(Args, P3) of
                {as, {bad, Fmt, FArgs}} -> late({bad, Fmt, FArgs}, P3);
                {at_bad, Fmt, FArgs} -> at_error(Fmt, FArgs, P3);
                {at, bad, _, _} -> at_error("when ... at ~s: the offset is not plain digits within 64 bits",
                                         [at_offset_text(Args)], P3);
                _ -> P3
            end;
        _ -> P3
    end.

%% An error of `at` (0.33), raised after the module checks (rulings 10, 14
%% and 25), in file order.
at_error(Fmt, Args, #{at_errs := Es} = P) -> P#{at_errs := [{Fmt, Args} | Es]}.

at_offset_text([_, _, <<"at">>, N | _]) -> N;
at_offset_text(_) -> <<>>.

%% The arguments of a `when` line after its values (0.30, 0.33) ->
%%   plain                 none
%%   {as, AsResult}        `as` without `at`: 0.30's checks (when_as/3)
%%   {at, Off, Key, Opt}   `at <n> [as <k> [optional]]` in that order on a sequential
%%                         pack; Off = integer() | bad (the key is read)
%%   {at_bad, Fmt, Args}   any other line holding `at`: the `at` form error,
%%                         its key not read (rulings 27 and 28)
when_form([_, _], _P) -> plain;
when_form([_, _ | Rest] = Args, P) ->
    Seq = maps:get(layout, P) =:= sequential andalso maps:get(wire, P) =:= bits,
    HasAt = holds_at(Rest),
    case Rest of
        _ when HasAt, not Seq ->
            {at_bad, "when ... at: at on a pack that is not layout sequential", []};
        [<<"at">>] -> {at_bad, "when ... at gives no offset", []};
        [<<"at">>, _, <<"at">> | _] -> {at_bad, "when ... at: at twice on one line", []};
        [<<"at">>, N] -> {at, at_offset(N), none, false};
        %% a word of the form in the offset's place is the broken order (0.52,
        %% rulings 3 and 15)
        [<<"at">>, N | _] when N =:= <<"as">>; N =:= <<"at">>; N =:= <<"optional">> ->
            {at_bad, "when ... at ~s: a misplaced token", [N]};
        [<<"at">>, N, <<"as">>, K] when K =/= <<"as">> -> {at, at_offset(N), K, false};
        [<<"at">>, N, <<"as">>, K, <<"optional">>] when K =/= <<"as">> ->
            {at, at_offset(N), K, true};
        _ when HasAt ->
            {at_bad, "when ... at: the tokens are not when <len> <values> [at <n>] [as <k> [optional]]", []};
        [<<"as">> | _] -> {as, when_as(<<"when">>, Args, P)};
        _ -> plain
    end;
when_form(_, _P) -> plain.

%% Does a line hold `at`? The token after the first `as` is its key (0.52,
%% rulings 4, 11 and 14).
holds_at([<<"as">>, _ | Rest]) -> lists:member(<<"at">>, Rest);
holds_at([<<"at">> | _]) -> true;
holds_at([_ | Rest]) -> holds_at(Rest);
holds_at([]) -> false.

%% An offset of `at`: plain digits (leading zeros allowed) within 64 bits.
at_offset(S) ->
    case S =/= <<>> andalso all_digits(S) of
        true ->
            case binary_to_integer(S) of
                N when N < 1 bsl 64 -> N;
                _ -> bad
            end;
        false -> bad
    end.

%% `as <key>` after the values of a `when` (0.30) -> none (no `as`) |
%% {ok, Key, Optional} | {bad, Fmt, Args}: `as` on a pack that is not `layout
%% sequential`, with no key, twice, or with a token after the key, each a
%% check after the file (ruling 16). Any second `as` is `as` twice
%% (ruling 31).
when_as(<<"when">>, [_, _, <<"as">> | Rest], P) ->
    Seq = maps:get(layout, P) =:= sequential andalso maps:get(wire, P) =:= bits,
    case Rest of
        _ when not Seq ->
            {bad, "when ... as: as on a pack that is not layout sequential", []};
        [] -> {bad, "when ... as names no key", []};
        [<<"as">> | _] -> {bad, "when ... as as: as twice on one line", []};
        [Key] -> {ok, Key, false};
        [Key, <<"optional">>] -> {ok, Key, true};              % 0.52
        [_ | More] ->
            case lists:member(<<"as">>, More) of
                true -> {bad, "when ... as: as twice on one line", []};
                false -> {bad, "when ... as ~s: a token after the key", [hd(Rest)]}
            end
    end;
when_as(_, _, _) -> none.

%% `cdr` and `representation` (0.61) are read on every wire and refused
%% after the file on another one (ruling 10)
dispatch([Dir, V], P) when Dir =:= <<"cdr">>; Dir =:= <<"representation">> ->
    cdr_header_line(Dir, V, P);
dispatch([<<"extend">> | _], #{layout := sequential, wire := bits}) ->
    load_error('bad-directive', "extend in a pack of layout sequential", []);
dispatch(Tokens, #{layout := sequential, wire := bits} = P) -> seq_line(Tokens, P);
dispatch([Dir | _] = Tokens, #{gstack := Stack, bstack := BStack} = P) ->
    %% inside a group only these are lines of the body (ruling 18 of 0.7),
    %% inside a gate block fewer (0.17); a name that is no directive at all
    %% stays unknown-directive
    Known = lists:member(Dir, known_directives()),
    InBlock = [<<"field">>, <<"const">>, <<"default">>, <<"if">>, <<"end">>, <<"extend">>],
    Allowed = [<<"field">>, <<"const">>, <<"default">>, <<"group">>, <<"if">>, <<"end">>],
    case BStack =/= [] andalso not lists:member(Dir, InBlock) andalso Known of
        true -> load_error('bad-directive', "~s is not allowed inside a gate block", [Dir]);
        false -> ok
    end,
    case Stack =/= [] andalso not lists:member(Dir, Allowed) andalso Known of
        true -> load_error('bad-directive', "~s is not allowed inside a group", [Dir]);
        false -> apply_line(Tokens, P)
    end.

known_directives() ->
    [<<"format">>, <<"version">>, <<"wire">>, <<"root">>, <<"word_bytes">>,
     <<"bit_order">>, <<"distribution">>, <<"source">>, <<"uses">>, <<"typemap">>,
     <<"kind">>, <<"requires">>, <<"when">>, <<"field">>, <<"const">>,
     <<"default">>, <<"map">>, <<"group">>, <<"end">>,
     <<"layout">>, <<"pad">>, <<"align">>, <<"presence">>, <<"if">>, <<"opt">>,
     <<"chain">>, <<"fx">>, <<"length">>, <<"also">>,
     <<"delimiter">>, <<"start">>, <<"checksum">>, <<"tag">>, <<"key">>, <<"armor">>,
     <<"element">>,
     <<"encoding">>, <<"ext">>, <<"choice">>, <<"alt">>,
     <<"switch">>, <<"case">>, <<"else">>,
     <<"count">>, <<"inner">>, <<"framing">>, <<"charset">>, <<"cdr">>, <<"representation">>,
     <<"extend">>, <<"extensions">>].

in_group(#{gstack := Stack}) -> Stack =/= [].

apply_line([<<"format">>, N], P)   -> P#{name => N};
apply_line([<<"version">>, V], P)  -> P#{version => V};
apply_line([<<"wire">>, _W], P)    -> P;                         % read by pre_line/2
apply_line([<<"root">>, R], #{cur := Cur} = P) ->
    case Cur of
        common -> P#{root => R};
        #{} ->
            case maps:get(wire, P) of
                xml -> P#{cur := Cur#{root := R}};
                _ -> load_error('bad-directive', "root inside a kind is valid only on an xml wire", [])
            end
    end;
apply_line([<<"word_bytes">>, N], P) -> _ = word_bytes(N), P;    % read by first_arg
apply_line([<<"checksum">> | Args], #{wire := tlv} = P) -> tlv_directive(checksum, Args, P);
apply_line([<<"length">> | Args], #{wire := tlv} = P) -> tlv_directive(length, Args, P);
apply_line([<<"tag">> | Args], P) -> tlv_directive(tag, Args, P);
apply_line([<<"key">> | Args], P) -> tlv_directive(key, Args, P);
apply_line([<<"checksum">>, <<"sum16">>, _] = Args, P) ->
    tlv_directive(checksum, tl(Args), P);
apply_line([<<"checksum">>, <<"crc32">>, _] = Args, P) ->
    tlv_directive(checksum, tl(Args), P);
apply_line([<<"armor">>, V], P) -> armor_directive(V, P);
apply_line([<<"encoding">>, V], P) -> encoding_directive(V, P);
apply_line([<<"framing">>, V], P) -> framing_directive(V, P);
apply_line([<<"charset">>, Name, Chars | Width], P) -> charset_directive(Name, Chars, Width, P);
apply_line([Dir | _], _P) when Dir =:= <<"ext">>; Dir =:= <<"choice">>; Dir =:= <<"alt">> ->
    load_error('bad-directive', "~s is a line of a sequential pack with encoding uper", [Dir]);
apply_line([Dir, V], P) when Dir =:= <<"delimiter">>; Dir =:= <<"start">>;
                             Dir =:= <<"checksum">> ->
    text_directive(binary_to_atom(Dir), V, P);
apply_line([<<"layout">>, L], #{wire := Wire} = P) ->
    case {Wire, L} of
        {bits, <<"sequential">>} -> P;                            % read by first_arg
        {bits, <<"fixed">>} -> P;
        {bits, _} -> load_error('bad-directive', "layout ~s is neither fixed nor sequential", [L]);
        _ -> load_error('bad-directive', "layout is valid only on a bits wire", [])
    end;
apply_line([<<"bit_order">>, O], #{wire := Wire} = P0) ->
    P = case Wire of
            bits -> P0;
            _ -> late({bad, "bit_order is valid only on a bits wire", []}, P0)
        end,
    case O of
        <<"lsb">> -> P#{bit_order => lsb};
        <<"msb">> -> P#{bit_order => msb};
        %% msb positions, lsb values (Version 0.22)
        <<"msb-lsb">> -> P#{bit_order => msblsb};
        _ -> load_error('bad-directive', "bit_order ~s is not lsb, msb or msb-lsb", [O])
    end;
apply_line([<<"distribution">>, D], P) -> P#{distribution => distribution_atom(D)};
apply_line([<<"source">>, S], P)   -> P#{sources := [S | maps:get(sources, P)]};
apply_line([<<"uses">>, M], P)     -> P#{uses := [M | maps:get(uses, P)]};
apply_line([<<"typemap">>, Native, Cot], P) ->
    P#{typemap := [{Native, Cot} | maps:get(typemap, P)]};
apply_line([<<"map">>, Table, Native, Model], #{tables := Ts, table_names := Names} = P) ->
    case maps:find(Table, Ts) of
        {ok, L} -> P#{tables := Ts#{Table := [{Native, Model} | L]}};
        error -> P#{tables := Ts#{Table => [{Native, Model}]}, table_names := [Table | Names]}
    end;
apply_line([<<"kind">>, Name], P0) ->
    #{kind_names := Names} = P = close_kind(P0),
    case maps:is_key(Name, Names) of
        false -> ok;
        true -> load_error('duplicate-kind', "kind ~s is declared twice", [Name])
    end,
    P#{cur := #{name => Name, root => undefined, requires => [], lines => [], defaults => []},
       kind_names := Names#{Name => true}};
apply_line([<<"requires">> | Keys], #{cur := Cur} = P) when Keys =/= [] ->
    case Cur of
        common ->
            load_error('bad-directive', "requires before the first kind line", []);
        #{requires := R} ->
            {Terms, P1} = req_terms(Keys, P),
            P1#{cur := Cur#{requires := R ++ Terms}}
    end;
apply_line([<<"when">>, NS, ValS], #{wire := cdr} = P) -> cdr_when_line(NS, ValS, P);
apply_line([<<"const">>, TypeS, ValS], #{wire := cdr} = P) -> cdr_const_line(TypeS, ValS, P);
%% a const part line (0.64): its second token is not a type (ruling 31)
apply_line([<<"const">>, LocS, _PartS, _ValS], #{wire := cdr} = P) ->
    P1 = late({bad, "const ~s: a cdr const takes a type, not a part", [LocS]}, P),
    add_line({const, {cdr, invalid}, 0, <<"const ", LocS/binary>>}, P1);
%% a gate block (0.17) is valid on bits only (ruling 31): refused after the
%% file; the block stays open so that its body and `end` read as on bits
apply_line([<<"if">> | Args], #{wire := cdr} = P) ->
    LocS = case Args of
               [L | _] -> L;
               [] -> <<>>
           end,
    P1 = late({bad, "a gate block is valid only on a bits wire, not cdr", []}, P),
    B = #{loc => {0, 0}, neg => false, vals => [], loct => LocS, lines => [], defaults => []},
    P1#{bstack := [B | maps:get(bstack, P1)]};
apply_line([<<"end">>], #{wire := cdr, bstack := [_ | Rest]} = P) -> P#{bstack := Rest};
apply_line([<<"group">>, List | Rest], #{wire := cdr} = P) -> cdr_group_line(List, Rest, P);
apply_line([<<"end">>], #{wire := cdr, gstack := [#{lines := Ls, list := List} | _]} = P) ->
    Wired = [L || L <- Ls, lists:member(element(1, L), [field, const, group])],
    P1 = case Wired of
             [] -> late({bad, "group ~s has no wire line in its body", [List]}, P);
             _ -> P
         end,
    end_group(P1);
apply_line([<<"field">>, Key, TypeS | Rest], #{wire := cdr} = P) -> cdr_field_line(Key, TypeS, Rest, P);
apply_line([<<"when">>, LocS, ValS], #{has_kinds := HasKinds} = P0) ->
    P1 = case HasKinds of
             false -> late({bad, "when ~s in a pack with no kind line", [LocS]}, P0);
             true -> P0
         end,
    Wire = need_wire(P1),
    Loc = parse_loc(Wire, LocS, P1),
    dot_refused(Wire, Loc, "when"),
    no_pair(Loc, "when", LocS),
    {Val, P2} = when_value(Wire, Loc, LocS, ValS, P1),
    add_line({wh, Loc, Val, LocS}, P2);
apply_line([<<"const">>, LocS, ValS], P0) ->
    Wire = need_wire(P0),
    Loc = parse_loc(Wire, LocS, P0),
    dot_refused(Wire, Loc, "const"),
    case Loc of
        [] -> load_error('bad-directive', "const . names the item itself", []);
        _ -> ok
    end,
    no_pair(Loc, "const", LocS),
    {Val, P1} = fixed_value(const, Wire, Loc, LocS, ValS, P0),
    add_line({const, Loc, Val, LocS}, P1);
%% a const part (0.64); its parameters were read by pre_line/2
apply_line([<<"const">>, LocS, PartS, ValS], P0) ->
    Wire = need_wire(P0),
    {part, Sep, N, _} = part_transform(PartS),
    Loc = parse_loc(Wire, LocS, P0),
    dot_refused(Wire, Loc, "const"),
    part_place(Wire, Loc, LocS, PartS),
    case Loc of
        [] -> load_error('bad-directive', "const . names the item itself", []);
        _ -> ok
    end,
    {{text, V, _}, P1} = fixed_value(const, Wire, Loc, LocS, ValS, P0),
    case V =:= <<>> orelse binary:match(V, Sep) =/= nomatch of
        true -> load_error('bad-directive', "const ~s ~s: the text is empty or holds the separator",
                           [LocS, PartS]);
        false -> ok
    end,
    add_line({const, Loc, {part, Sep, N, V}, LocS}, P1);
apply_line([<<"default">>, Key, Val], #{bstack := [#{defaults := D} = B | Rest]} = P) ->
    P#{bstack := [B#{defaults := [{Key, Val} | D]} | Rest]};
apply_line([<<"default">>, Key, Val], #{gstack := [#{defaults := D} = G | Rest]} = P) ->
    P#{gstack := [G#{defaults := [{Key, Val} | D]} | Rest]};
apply_line([<<"default">>, Key, Val], #{cur := Cur} = P) ->
    case Cur of
        common -> P#{defaults := [{Key, Val} | maps:get(defaults, P)]};
        #{defaults := D} -> P#{cur := Cur#{defaults := [{Key, Val} | D]}}
    end;
apply_line([<<"group">>, List, _LocS | _], #{wire := tlv}) ->
    load_error('bad-directive', "group ~s: groups are not allowed on a tlv wire in 0.13", [List]);
apply_line([<<"group">>, List, LocS | Rest], #{gstack := Stack} = P) ->
    Wire = need_wire(P),
    %% a group locator refused after the file (ruling 44 of 0.21) leaves the
    %% group open with no locator, so that its body and `end` read as usual
    {Loc, P0} = try {group_loc(Wire, LocS, in_group(P), P), P}
                catch error:{load_error, LK, LM} when Wire =:= protobuf ->
                        {[], late({raw, LK, LM}, P)}
                end,
    %% a group's options are checked after the file is read (ruling 5b of 0.11)
    {Spec, P1} = try {group_spec(Wire, Rest, LocS, P0), P0}
                 catch error:{load_error, K, M} -> {none, late({raw, K, M}, P0)}
                 end,
    G = #{list => List, loc => Loc, spec => Spec, loct => LocS,
          lines => [], defaults => []},
    P1#{gstack := [G | Stack]};
%% a gate block on a fixed layout (0.17): `if [!]<locator> <value>[,<value>...]`
apply_line([<<"if">> | Args], P) ->
    case need_wire(P) of
        bits -> ok;
        W -> load_error('bad-directive', "a gate block is valid only on a bits wire, not ~s", [W])
    end,
    {Neg, LocS} = case Args of
                      [<<"!", L/binary>> | _] -> {true, L};
                      [L | _] -> {false, L};
                      [] -> load_error('bad-directive', "if names no locator", [])
                  end,
    %% a malformed gate locator is bad-directive (ruling 12 of 0.17), not the
    %% bad-locator of a field, when or const line (ruling 5a of 0.11)
    {Off, Len} = try top_loc(bits, LocS, P)
                 catch error:{line_error, _, _} ->
                         load_error('bad-directive', "if ~s: the gate locator is not <word>:<pos>:<len>",
                                    [LocS])
                 end,
    case Len =< 64 of
        true -> ok;
        false -> load_error('bad-directive', "gate locator ~s is longer than 64 bits", [LocS])
    end,
    ValS = case Args of
               [_, V] -> V;
               [_] -> load_error('bad-directive', "if ~s lists no value", [LocS]);
               _ -> load_error('bad-directive', "if ~s: the values are one comma-separated list", [LocS])
           end,
    Vals = [case uint(V) of
                N when is_integer(N), N < (1 bsl Len) -> N;
                N when is_integer(N) ->
                    load_error('bad-directive', "if ~s: value ~s does not fit ~p bits", [LocS, V, Len]);
                error ->
                    load_error('bad-directive', "if ~s: value ~s is not an unsigned decimal integer",
                               [LocS, V])
            end || V <- binary:split(ValS, <<",">>, [global])],
    case length(lists:usort(Vals)) =:= length(Vals) of
        true -> ok;
        false -> load_error('bad-directive', "if ~s lists a value twice", [LocS])
    end,
    B = #{loc => {Off, Len}, neg => Neg, vals => Vals, loct => LocS, lines => [], defaults => []},
    P#{bstack := [B | maps:get(bstack, P)]};
apply_line([<<"end">>], #{bstack := [B | Rest]} = P) ->
    #{loc := Loc, neg := Neg, vals := Vals, loct := LocS, lines := Ls, defaults := Ds} = B,
    Body = #{lines => lists:reverse(Ls), defaults => lists:reverse(Ds)},
    add_line({gate, Loc, Neg, Vals, Body, LocS}, P#{bstack := Rest});
apply_line([<<"end">>], P) -> end_group(P);
apply_line([<<"element">>, PathS], P) -> element_line(PathS, P);
apply_line([<<"field">>, Key, LocS, TrS | OptToks0], P0) -> field_line(Key, LocS, TrS, OptToks0, P0);
%% `extend <ext_key> <locator> <text|int|float> [unit <u>] [<transform>]`
%% (0.62): a field line whose key is a marker no model key can equal
%% (ext_marker/2); the entry is made from it when the decode ends. The line
%% checks run in the order of ruling 5b of 0.11: the transform, the locator
%% form, then the key and type words.
apply_line([<<"extend">>, K, LocS, TypeW | Rest], P0) ->
    Wire = need_wire(P0),
    {Unit, TrOpt} = case Rest of
                        [] -> {none, none};
                        [<<"unit">>] -> {missing, none};
                        [<<"unit">>, U] -> {U, none};
                        [<<"unit">>, U, T] -> {U, T};
                        [T] -> {none, T};
                        _ -> line_error('bad-directive', "extend ~s: ~s is not unit <u>", [K, hd(Rest)])
                    end,
    TrS = case {TrOpt, TypeW} of
              {none, <<"text">>} -> <<"string">>;
              {none, <<"int">>} -> <<"int">>;
              {none, <<"float">>} -> <<"float">>;
              {none, _} -> none;
              {T1, _} -> T1
          end,
    case TrS of
        none -> ok;
        _ -> _ = parse_transform(Wire, TrS)
    end,
    _ = parse_loc(Wire, LocS, P0),
    case ext_key_ok(K) of
        true -> ok;
        false -> line_error('bad-directive', "extend ~s: the key is not [a-z][a-z0-9_]* of at most 48 bytes",
                            [K])
    end,
    case lists:member(TypeW, [<<"text">>, <<"int">>, <<"float">>]) of
        true -> ok;
        false -> line_error('bad-directive', "extend ~s: the type ~s is not text, int or float", [K, TypeW])
    end,
    case Unit of
        missing -> line_error('bad-directive', "extend ~s: unit has no argument", [K]);
        none -> ok;
        _ when Unit =:= <<>>; byte_size(Unit) > 32 ->
            line_error('bad-directive', "extend ~s: the unit is empty or over 32 bytes", [K]);
        _ -> ok
    end,
    Scope = case maps:get(cur, P0) of
                common -> common;
                #{name := KindName} -> KindName
            end,
    P1 = apply_line([<<"field">>, ext_marker(TypeW, K), LocS, TrS], P0),
    P1#{extends => [{Scope, K, TypeW, Unit, LocS} | maps:get(extends, P1, [])]};
%% `extensions <locator>` (0.62): a group of the list ?EXT_LIST whose body
%% the engine lays out; decode reads the container itself, encode writes it
%% as the group's items.
apply_line([<<"extensions">>, LocS], P0) ->
    Wire = need_wire(P0),
    {GLoc, Member} = case Wire of
                         xml -> {<<LocS/binary, "/entry">>, fun(N) -> <<"@", N/binary>> end};
                         _ -> {LocS, fun(N) -> N end}
                     end,
    Scope = case maps:get(cur, P0) of
                common -> common;
                #{name := KindName} -> KindName
            end,
    P1 = apply_line([<<"group">>, ?EXT_LIST, GLoc], P0),
    P2 = lists:foldl(fun({Key, M, Tr}, Acc) ->
                             apply_line([<<"field">>, Key, Member(M), Tr], Acc)
                     end, P1, ext_body()),
    P3 = apply_line([<<"end">>], P2),
    P3#{ext_conts => [Scope | maps:get(ext_conts, P3, [])]};
apply_line([<<"inner">> | _], _P) ->
    %% checked after the file is read (0.34)
    load_error('bad-directive', "inner is a line of a bits pack with layout sequential", []);
apply_line([Dir | Args], _P) -> other_line(Dir, Args).

end_group(#{gstack := Stack} = P) ->
    case Stack of
        [] -> load_error('bad-directive', "end with no open group", []);
        [#{list := List, loc := Loc, spec := Spec, loct := LocS, lines := Ls, defaults := Ds}
         | Rest] ->
            Body = #{lines => lists:reverse(Ls), defaults => lists:reverse(Ds)},
            add_line({group, List, Loc, Spec, Body, LocS}, P#{gstack := Rest})
    end.

%% `element <path>` (xml, 0.18): an element written even when empty
element_line(PathS, P) ->
    case need_wire(P) of
        xml -> ok;
        W -> load_error('bad-directive', "element is valid only on an xml wire, not ~s", [W])
    end,
    Steps = binary:split(PathS, <<"/">>, [global]),
    case lists:any(fun(St) -> St =:= <<>> end, Steps) of
        true -> load_error('bad-directive', "element ~s: an empty path or step", [PathS]);
        false -> ok
    end,
    case lists:any(fun(St) -> binary:match(St, [<<"@">>, <<"#">>]) =/= nomatch   % ruling 16
                   end, Steps) of
        true -> load_error('bad-directive', "element ~s names an attribute or #text", [PathS]);
        false -> ok
    end,
    add_line({element, Steps, PathS}, P).

field_line(Key, LocS, TrS, OptToks0, P0) ->
    Wire = need_wire(P0),
    {Tr0, TrChecks} = parse_transform(Wire, TrS),
    %% `stop <code>` (0.22) is part of the field's transform
    {Stop, OptToks} = take_stop(OptToks0),
    {Tr1, StopChecks} = stop_checked(Stop, Tr0, TrS),
    case Wire =:= bits andalso binary:match(LocS, <<"until:">>) =:= {0, 6} of
        true -> load_error('bad-directive', "until: is a locator of sequential layouts only", []);
        false -> ok
    end,
    Loc = try parse_loc(Wire, LocS, P0)
          catch error:{load_error, _, _} = UperLoc ->
                  %% a UPER locator in a fixed-layout pack is refused after the
                  %% file (ruling 24 of 0.19); the options are still line checks
                  _ = field_opts(OptToks),
                  erlang:error(UperLoc)
          end,
    {Unlisted, {Via0, Swap, Trim, Optional, Abs0, With0, _} = Opts0} = field_opts(OptToks),
    {Tr, UnlistedChecks} = unlisted(Unlisted, Tr1, TrS, Via0),
    Len = case Wire of
              bits -> element(2, Loc);
              _ -> Loc                            % a geojson coordinate (ruling 25 of 0.9)
          end,
    {Opts, AbsentChecks} = sentinels(Wire, Tr, Len, Opts0),
    IsPair = case Loc of {pair, _, _} -> true; _ -> false end,
    Checks = TrChecks ++ StopChecks ++ UnlistedChecks ++
        [Bad || {part, _, _, _} <- [Tr],
                Bad <- try part_place(Wire, Loc, LocS, TrS), []
                       catch error:{load_error, K, M} -> [{raw, K, M}]
                       end ++
                    %% the options of 0.56 too (its ruling 15), range sentinels
                    %% of `absent` included
                    [{bad, "~s on ~s: a field option other than via, unlisted and optional", [TrS, LocS]}
                     || Swap orelse Trim orelse Abs0 =/= none orelse With0 =/= none
                            orelse element(7, Opts) =/= #{}]] ++
        [{bad, "~s on ~s: a pair is only for dm and hms_dmy, and they only take a pair",
          [TrS, LocS]}
         || Wire =:= text, IsPair =/= text_pair_transform(Tr)] ++
        [{bad, "optional on ~s: not allowed inside a group", [LocS]}
         || Optional, Wire =:= text, in_group(P0)] ++
        [{bad, "~s does not allow the bit length of ~s", [TrS, LocS]}
         || not len_ok(Wire, Tr, Loc)] ++
        [{bad, "swap on ~s: valid only on a bits wire, with a length that is a multiple of 8", [LocS]}
         || Swap, not (Wire =:= bits andalso element(2, Loc) rem 8 =:= 0)] ++
        [{bad, "swap with ~s on ~s", [TrS, LocS]} || Swap, not swap_ok(Tr)] ++
        [{bad, "trim on ~s: valid only on a bits wire, with ascii, utf8 or sixbit", [LocS]}
         || Trim, not (Wire =:= bits andalso (Tr =:= ascii orelse Tr =:= utf8 orelse Tr =:= sixbit))] ++
        [{bad, "optional on ~s: valid only on a bits or text wire", [LocS]}
         || Optional, Wire =/= bits, Wire =/= text] ++
        [{via, T} || T <- [element(1, Opts)], T =/= none] ++
        AbsentChecks ++
        %% a coordinate is a number (ruling 23 of 0.46)
        [{bad, "~s on the coordinate ~s", [TrS, LocS]}
         || is_charcode(Tr), Wire =:= geojson, is_tuple(Loc), element(1, Loc) =:= geom] ++
        [{charcode, Tr, TrS, case Wire of bits -> Len; _ -> none end}
         || is_charcode(Tr)] ++
        [{bad, "~s on ~s: ~s", [TrS, LocS, Why]}
         || Wire =:= tlv, Why <- [tlv_size_check(Tr, Loc)], Why =/= ok] ++
        ext_checks(Wire, Tr, Loc, in_group(P0) andalso (Loc =:= [] orelse LocS =:= <<".">>),
                   LocS, element(7, Opts)),
    P1 = lists:foldl(fun late/2, P0, Checks),
    add_line({field, Key, Loc, Tr, LocS, Opts}, P1).

other_line(Dir, Args) ->
    %% the lines of a sequential pack are here too: in a fixed-layout pack,
    %% or on another wire, they are bad-directive
    case lists:member(Dir, known_directives()) of
        true -> load_error('bad-directive', "~s takes a different number of arguments than ~p",
                           [Dir, length(Args)]);
        false -> load_error('unknown-directive', "~s", [Dir])
    end.

late(Check, #{late := L} = P) -> P#{late := [Check | L]}.

%% Version 0.62: the key of an `extend` line's field, and the item keys of
%% the group of an `extensions` line, in order: key, type, value (one line
%% per type), unit, source, producer.
ext_marker(TypeW, K) -> <<"!ext:", TypeW/binary, ":", K/binary>>.

ext_body() ->
    [{<<"!k">>, <<"key">>, <<"string">>}, {<<"!t">>, <<"type">>, <<"string">>},
     {<<"!vt">>, <<"value">>, <<"string">>}, {<<"!vi">>, <<"value">>, <<"int">>},
     {<<"!vf">>, <<"value">>, <<"float">>}, {<<"!u">>, <<"unit">>, <<"string">>},
     {<<"!s">>, <<"source">>, <<"string">>}, {<<"!p">>, <<"producer">>, <<"string">>}].

%% An ext_key: [a-z][a-z0-9_]*, at most 48 bytes.
ext_key_ok(<<C, Rest/binary>> = K) when C >= $a, C =< $z, byte_size(K) =< 48 ->
    lists:all(fun(D) -> (D >= $a andalso D =< $z) orelse (D >= $0 andalso D =< $9) orelse D =:= $_ end,
              binary_to_list(Rest));
ext_key_ok(_) -> false.

%% Is a key the marker of an `extend` line? -> {Type, ExtKey} | false
ext_marker_of(<<"!ext:", Rest/binary>>) ->
    [T, K] = binary:split(Rest, <<":">>),
    {T, K};
ext_marker_of(_) -> false.

%% The checks of 0.62 after the file is read: a second `extensions` line in
%% one scope (common lines plus one kind), then a pack with both an
%% `extend` and an `extensions` line (rulings 2 and 19).
ext_file_checks(P) ->
    Conts = lists:reverse(maps:get(ext_conts, P, [])),
    Common = length([x || common <- Conts]),
    case Common > 1 orelse
        lists:any(fun(S) -> S =/= common andalso
                                Common + length([x || S2 <- Conts, S2 =:= S]) > 1 end, Conts) of
        true -> load_error('bad-directive', "a second extensions line in one scope", []);
        false -> ok
    end,
    case Conts =/= [] andalso maps:get(extends, P, []) =/= [] of
        true -> load_error('bad-directive', "a pack with both extend and extensions lines", []);
        false -> ok
    end.

%% The terms of a `requires` line (0.20): a key, or `<key>=<value>[,...]`
%% -> Key | {Key, [ValueText]}, split at the first `=`. Each `=` term is a
%% value check of the load, in line order (ruling 19).
req_terms(Toks, P) ->
    Terms = [req_term(T) || T <- Toks],
    {Terms, lists:foldl(fun({K, Vals}, Acc) -> vcheck({req, K, Vals}, Acc);
                           (_, Acc) -> Acc
                        end, P, Terms)}.

req_term(T) ->
    case binary:split(T, <<"=">>) of
        [K] -> K;
        [<<>>, _] -> load_error('bad-directive', "requires ~s names no key before the =", [T]);
        [_, <<>>] -> load_error('bad-directive', "requires ~s lists no value after the =", [T]);
        [K, Rest] -> {K, value_items(Rest, ["requires ", T])}
    end.

%% The key of a `requires` term.
req_key({K, _}) -> K;
req_key(K) -> K.

vcheck(C, #{vchecks := V} = P) -> P#{vchecks := [C | V]}.

%% On cbor `.` is a path only on a field in a group body and on a group
%% outside one (ruling 22 of 0.28).
dot_refused(cbor, [], What) -> line_error('bad-locator', "~s . names no member", [What]);
dot_refused(_, _, _) -> ok.

%% Field options after the transform, in any order.
%% An unknown or repeated option is bad-directive.
%% The options of a field -> {Unlisted, Opts}: `unlisted` (0.64) stands
%% apart from the others.
field_opts(Toks0) ->
    {Unlisted, Toks} = take_unlisted(Toks0, false, []),
    {Unlisted, parse_opts(Toks, ?NO_OPTS)}.

take_unlisted([], Unl, Acc) -> {Unl, lists:reverse(Acc)};
take_unlisted([<<"unlisted">> | _], true, _) ->
    line_error('bad-directive', "field option unlisted is given twice", []);
take_unlisted([<<"unlisted">> | Rest], false, Acc) -> take_unlisted(Rest, true, Acc);
%% the token after these is their argument
take_unlisted([O, A | Rest], Unl, Acc) when O =:= <<"absent">>; O =:= <<"via">>; O =:= <<"with">> ->
    take_unlisted(Rest, Unl, [A, O | Acc]);
take_unlisted([T | Rest], Unl, Acc) -> take_unlisted(Rest, Unl, [T | Acc]).

parse_opts([], Opts) -> Opts;
parse_opts([<<"via">>, Table | Rest], Opts) -> parse_opts(Rest, set_opt(1, none, Table, <<"via">>, Opts));
parse_opts([<<"swap">> | Rest], Opts) -> parse_opts(Rest, set_opt(2, false, true, <<"swap">>, Opts));
parse_opts([<<"trim">> | Rest], Opts) -> parse_opts(Rest, set_opt(3, false, true, <<"trim">>, Opts));
parse_opts([<<"optional">> | Rest], Opts) ->
    parse_opts(Rest, set_opt(4, false, true, <<"optional">>, Opts));
%% the token after `absent` is always its argument (ruling 11 of 0.9)
parse_opts([<<"absent">>, Arg | Rest], Opts) ->
    parse_opts(Rest, set_opt(5, none, {arg, Arg}, <<"absent">>, Opts));
parse_opts([<<"with">>, Key | Rest], Opts) ->
    parse_opts(Rest, set_opt(6, none, Key, <<"with">>, Opts));
%% the options of Version 0.56: `null`, `implicit`, `range <min> <max>
%% [wrap]`; the form is a line check (step 9 of 5b of 0.11), where <min> and
%% <max> must be number text (2b); `wrap` stands only directly after them
parse_opts([<<"null">> | Rest], Opts) -> parse_opts(Rest, set_ext(null, true, <<"null">>, Opts));
parse_opts([<<"implicit">> | Rest], Opts) ->
    parse_opts(Rest, set_ext(implicit, true, <<"implicit">>, Opts));
parse_opts([<<"range">>, Min, Max | Rest0], Opts) ->
    [line_error('bad-directive', "range ~s ~s: ~s is not number text", [Min, Max, A])
     || A <- [Min, Max], gt_num:num_text(A) =:= error],
    {Wrap, Rest} = case Rest0 of
                       [<<"wrap">> | R] -> {true, R};
                       _ -> {false, Rest0}
                   end,
    parse_opts(Rest, set_ext(range, {Min, Max, Wrap}, <<"range">>, Opts));
parse_opts([<<"range">> | _], _) -> line_error('bad-directive', "range takes <min> <max>", []);
parse_opts([<<"wrap">> | _], _) ->
    line_error('bad-directive', "wrap does not stand directly after range <min> <max>", []);
parse_opts([<<"with">>], _) -> line_error('bad-directive', "with names no key", []);
parse_opts([<<"absent">>], _) -> line_error('bad-directive', "absent names no value", []);
parse_opts([<<"via">>], _) -> line_error('bad-directive', "via names no table", []);
parse_opts([Other | _], _) -> line_error('bad-directive', "unknown field option ~s", [Other]).

set_opt(I, Unset, Value, Name, Opts) ->
    case element(I, Opts) of
        Unset -> setelement(I, Opts, Value);
        _ -> line_error('bad-directive', "field option ~s is given twice", [Name])
    end.

set_ext(K, Value, Name, Opts) ->
    Ext = element(7, Opts),
    case maps:is_key(K, Ext) of
        false -> setelement(7, Opts, Ext#{K => Value});
        true -> line_error('bad-directive', "field option ~s is given twice", [Name])
    end.

%% The checks of the 0.56 options that need the wire, the transform or the
%% group, made after the file with the other wire checks (ruling 10 of 0.10)
%% -> [{bad, Fmt, Args}]. ScalarItem: a `.` field inside a group.
ext_checks(Wire, Tr, Loc, ScalarItem, LocS, Ext) ->
    Null = maps:is_key(null, Ext),
    Implicit = maps:is_key(implicit, Ext),
    [{bad, "null on ~s: valid only on json and geojson", [LocS]}
     || Null, Wire =/= json, Wire =/= geojson] ++
    [{bad, "null on the geojson geometry locator ~s", [LocS]}
     || Null, Wire =:= geojson, is_tuple(Loc), element(1, Loc) =:= geom] ++
    [{bad, "implicit on ~s: valid only on protobuf", [LocS]} || Implicit, Wire =/= protobuf] ++
    [{bad, "implicit on ~s: valid only with pvarint, psint, pdouble, pfloat and pstring", [LocS]}
     || Implicit, Wire =:= protobuf,
        not lists:member(Tr, [pvarint, psint, pdouble, pfloat, pstring])] ++
    [{bad, "implicit on ~s: not on a scalar item", [LocS]}
     || Implicit, Wire =:= protobuf, ScalarItem] ++
    %% the field options of cbor are `via` and `with` (0.28)
    [{bad, "range on ~s: not a field option on a cbor wire", [LocS]}
     || Wire =:= cbor, maps:is_key(range, Ext)].

need_wire(#{wire := undefined}) ->
    load_error('bad-directive', "the pack has no wire line", []);
need_wire(#{wire := W}) -> W.

add_line(Line, #{bstack := [#{lines := Ls} = B | Rest]} = P) ->
    P#{bstack := [B#{lines := [Line | Ls]} | Rest]};
add_line(Line, #{gstack := [#{lines := Ls} = G | Rest]} = P) ->
    P#{gstack := [G#{lines := [Line | Ls]} | Rest]};
add_line(Line, #{cur := common, common := C} = P) -> P#{common := [Line | C]};
add_line(Line, #{cur := #{lines := Ls} = Cur} = P) -> P#{cur := Cur#{lines := [Line | Ls]}}.

close_kind(#{cur := common} = P) -> P;
close_kind(#{cur := #{lines := Ls, defaults := Ds} = Cur, kinds := Kinds} = P) ->
    P#{cur := common,
       kinds := [Cur#{lines := lists:reverse(Ls), defaults := lists:reverse(Ds)} | Kinds]}.

%% A wire of the specification that this build leaves out is `unknown-wire`
%% too, with a message that says so (ruling 1c of 0.24).
wire_atom(W) ->
    case spec_wire(W) of
        none -> line_error('unknown-wire', "~s", [W]);
        {Wire, true} -> Wire;
        {_, false} -> line_error('unknown-wire', "~s: this build does not have the ~s wire", [W, W])
    end.

%% -> {Wire, InThisBuild} | none
spec_wire(<<"xml">>) -> {xml, ?W_XML};
spec_wire(<<"geojson">>) -> {geojson, ?W_GEOJSON};
spec_wire(<<"json">>) -> {json, ?W_JSON};
spec_wire(<<"bits">>) -> {bits, ?W_BITS};
spec_wire(<<"protobuf">>) -> {protobuf, ?W_PROTOBUF};
spec_wire(<<"text">>) -> {text, ?W_TEXT};
spec_wire(<<"tlv">>) -> {tlv, ?W_TLV};
spec_wire(<<"cbor">>) -> {cbor, ?W_CBOR};                 % Version 0.28
spec_wire(<<"cdr">>) -> {cdr, ?W_CDR};                    % Version 0.61
spec_wire(_) -> none.

word_bytes(S) ->
    case uint(S) of
        N when is_integer(N), N >= 1 -> N;
        _ -> load_error('bad-directive', "word_bytes ~s is not a positive integer", [S])
    end.

%% unsigned decimal integer -> integer() | error
uint(<<>>) -> error;
uint(B) ->
    case all_digits(B) of
        true -> binary_to_integer(B);
        false -> error
    end.

all_digits(<<>>) -> true;
all_digits(<<C, R/binary>>) when C >= $0, C =< $9 -> all_digits(R);
all_digits(_) -> false.

%% ===================================================================
%% absent-value sentinels (Version 0.9)
%% ===================================================================
%% The `absent` argument of a field line, read for its wire and transform
%% -> {Opts with Absent = none | [Sentinel], LateChecks}. A value the wire
%% cannot hold is bad-directive, checked in file order with the other
%% checks of the line.
sentinels(Wire, Tr, Len, Opts) ->
    case element(5, Opts) of
        none -> {Opts, []};
        {arg, Arg} ->
            %% the values are a line check, except on a bits field longer than
            %% 64 bits, which the check of its length after the file refuses
            %% (rulings 4d and 5b of 0.11)
            try absent_values(Wire, Tr, Len, Arg) of
                {Exact, Ranges} ->
                    %% Absent holds the exact sentinels; a range is never
                    %% written (0.56)
                    O1 = setelement(5, Opts, case Exact of
                                                 [] -> none;
                                                 _ -> Exact
                                             end),
                    O2 = case Ranges of
                             [] -> O1;
                             _ -> setelement(7, O1, (element(7, O1))#{absent_ranges => Ranges})
                         end,
                    {O2, []}
            catch
                throw:{absent_bad, Fmt, Args} ->
                    %% `absent` on tlv is whether an option fits its wire,
                    %% checked after the file (ruling 14 of 0.13)
                    case (Wire =:= bits andalso is_integer(Len) andalso Len > 64)
                        orelse Wire =:= tlv orelse Wire =:= cbor of
                        true -> {setelement(5, Opts, none), [{bad, Fmt, Args}]};
                        false -> line_error('bad-directive', Fmt, Args)
                    end
            end
    end.

absent_bad(Fmt, Args) -> throw({absent_bad, Fmt, Args}).

%% Len: on bits the field's bit length, on the other wires its locator.
absent_values(Wire, Tr, Len, Arg) ->
    %% the quoted empty token is the one value "the empty text"
    Values = case Arg of
                 <<>> -> [<<>>];
                 _ ->
                     Vs = binary:split(Arg, <<",">>, [global]),
                     case lists:member(<<>>, Vs) of
                         true -> absent_bad("absent ~s: an empty value in the list", [Arg]);
                         false -> Vs
                     end
             end,
    [absent_bad("absent ~s: a value holds a double quote", [Arg])
     || V <- Values, binary:match(V, <<"\"">>) =/= nomatch],
    %% a value that begins with `>=` or `<=` as written is a range sentinel
    %% (0.56): the prefix is looked for before a leading `=` is stripped
    {RangeVs, ExactVs} = lists:partition(fun is_range_value/1, Values),
    Exact = exact_values(Wire, Tr, Len, Arg, ExactVs),
    {Exact, [range_sentinel(Wire, Tr, Len, V) || V <- RangeVs]}.

is_range_value(<<">=", _/binary>>) -> true;
is_range_value(<<"<=", _/binary>>) -> true;
is_range_value(_) -> false.

%% A range sentinel -> {ge | le, N}: N an unsigned integer on bits and on
%% the protobuf integer forms, else the nearest double of number text (2b).
range_sentinel(Wire, Tr, Len, <<Op:2/binary, N/binary>> = V) ->
    Dir = case Op of
              <<">=">> -> ge;
              <<"<=">> -> le
          end,
    case Wire of
        bits -> {Dir, absent_int(N, Len)};
        protobuf when Tr =:= pdouble; Tr =:= pfloat ->
            absent_bad("absent ~s: no range sentinel on ~p", [V, Tr]);
        protobuf when Tr =:= pstring -> {Dir, range_num(V, N)};
        protobuf -> {Dir, absent_int(N, 64)};
        _ when Tr =:= bool -> absent_bad("absent ~s: no range sentinel on bool", [V]);
        _ -> {Dir, range_num(V, N)}
    end.

range_num(V, N) ->
    case gt_num:num_text(N) of
        {ok, F} -> F;
        error -> absent_bad("absent ~s: ~s is not number text", [V, N])
    end.

%% The exact sentinels of an `absent` option, read for the wire.
exact_values(Wire, Tr, Len, Arg, Values) ->
    case Wire of
        bits when Len > 64 ->
            absent_bad("absent on a bits field of ~p bits, longer than 64", [Len]);
        bits -> [absent_int(V, Len) || V <- Values];
        protobuf ->
            case Tr of
                pstring -> Values;                     % `=` is part of the text
                pfloat -> [absent_int(V, 32) || V <- Values];
                _ -> [absent_int(V, 64) || V <- Values]
            end;
        xml -> [absent_text(V) || V <- Values];
        %% `absent` on `text` is bad-directive (ruling 16 of 0.10)
        text -> absent_bad("absent ~s: not a field option on a text wire", [Arg]);
        %% `absent` on `tlv` is bad-directive (ruling 10 of 0.13)
        tlv -> absent_bad("absent ~s: not a field option on a tlv wire", [Arg]);
        %% `absent` on `cbor` is bad-directive (ruling 10 of 0.28)
        cbor -> absent_bad("absent ~s: not a field option on a cbor wire", [Arg]);
        _ ->                                           % json, geojson
            Js = [absent_json(V) || V <- Values],
            %% a geojson coordinate takes only number text (ruling 25 of 0.9)
            case Wire =:= geojson andalso element(1, Len) =:= geom
                andalso [J || {T, _} = J <- Js, T =/= num] =/= [] of
                true -> absent_bad("absent ~s: a geojson coordinate takes only numbers", [Arg]);
                false -> ok
            end,
            case Tr =:= bool andalso [J || {T, _} = J <- Js, T =/= bool] =/= [] of
                true -> absent_bad("absent ~s: a bool field holds only true or false", [Arg]);
                false -> Js
            end
    end.

%% an unsigned decimal integer below 2^Bits
absent_int(V, Bits) ->
    case uint(V) of
        N when is_integer(N), N < (1 bsl Bits) -> N;
        N when is_integer(N) -> absent_bad("absent ~s does not fit ~p bits", [V, Bits]);
        error -> absent_bad("absent ~s is not an unsigned decimal integer", [V])
    end.

%% text, a leading `=` stripped; only `""` names the empty text
absent_text(<<>>) -> <<>>;
absent_text(<<$=>>) -> absent_bad("absent =: the value is empty after the =", []);
absent_text(<<$=, T/binary>>) -> T;
absent_text(V) -> V.

%% json and geojson: number text is held as its canonical text, `true` and
%% `false` are booleans, `=` forces a string; `null` is no sentinel
absent_json(<<>>) -> {str, <<>>};
absent_json(<<$=, _/binary>> = V) -> {str, absent_text(V)};
absent_json(<<"null">>) -> absent_bad("absent null: null is not a value", []);
absent_json(V) when V =:= <<"true">>; V =:= <<"false">> -> {bool, V};
absent_json(V) ->
    case ?JSONTEXT(gt_json:read_number(V)) of
        {ok, Canonical} -> {num, Canonical};
        out_of_range -> absent_bad("absent ~s does not fit a double", [V]);
        not_number -> {str, V}
    end.

%% ===================================================================
%% value tables
%% ===================================================================
%% Table = #{dec => #{Type => #{NativeText => ModelText}},
%%           enc => #{Type => #{ModelText => NativeText}},
%%           type => string | int | float}.
%% A value is looked up by its canonical text in the map of its own type,
%% where each entry is canonicalised as a value of that type is (so the
%% entry `01` matches the integer 1); an entry that cannot be read as the
%% type keeps its text. Where several entries share a value, the first is
%% used. `type` is the type of the model side: string unless every model
%% value is an integer (int) or every one a number (float).
finish_tables(#{tables := Ts}) ->
    maps:map(
      fun(_Name, RevEntries) ->
              %% folding the reversed list, the first entry of the file is put last
              Side = fun(Pairs) ->
                             maps:from_list(
                               [{T, maps:from_list([{canon_as(T, K), V} || {K, V} <- Pairs])}
                                || T <- [string, int, float]])
                     end,
              Models = [M || {_, M} <- RevEntries],
              Type = case lists:all(fun is_int_text/1, Models) of
                         true -> int;
                         false ->
                             case lists:all(fun is_number_text/1, Models) of
                                 true -> float;
                                 false -> string
                             end
                     end,
              #{dec => Side(RevEntries), enc => Side([{M, N} || {N, M} <- RevEntries]),
                type => Type}
      end, Ts).

canon_as(Type, Text) ->
    try gt_num:canon(gt_num:read_as(Type, Text))
    catch _:_ -> Text
    end.

%% an entry is an integer when 2a of 0.11 accepts it, a number when 2b does
is_int_text(B) -> gt_num:int_text(B) =/= error.

is_number_text(B) -> gt_num:num_text(B) =/= error.

%% The text transforms that read a pair of fields (Version 0.10).
text_pair_transform({dm, _, _, _, _}) -> true;
text_pair_transform({hms_dmy, _}) -> true;
text_pair_transform(_) -> false.

%% The field indexes a `text` locator reads.
text_loc_indexes({fld, I}) -> [I];
text_loc_indexes({col, I, _, _}) -> [I];
text_loc_indexes({pair, I, J}) -> [I, J].

%% ===================================================================
%% locators
%% ===================================================================
%% Inside a group a locator is relative to one item: the same forms, and on
%% json, geojson and protobuf also `.` for the item itself.
parse_loc(tlv, S, _P) -> tlv_loc(S);
%% cbor (0.28): `.` is a path only on a field in a group body (the callers
%% refuse it on when and const)
parse_loc(cbor, <<".">>, P) ->
    case in_group(P) of
        true -> [];
        false -> line_error('bad-locator', "cbor path . stands outside a group", [])
    end;
parse_loc(cbor, S, _P) -> ?CBOR(gt_cbor:path(S));
parse_loc(text, S, P) ->
    Loc = text_loc(S),
    case maps:get(gstack, P) of
        [#{spec := {text_item, N}} | _] ->
            case lists:all(fun(K) -> K < N end, text_loc_indexes(Loc)) of
                true -> ok;
                false -> line_error('bad-directive', "locator ~s lies beyond an item of ~p fields",
                                    [S, N])
            end;
        _ -> ok
    end,
    Loc;
parse_loc(Wire, S, P) ->
    case in_group(P) of
        false -> top_loc(Wire, S, P);
        true ->
            case {Wire, S} of
                {geojson, <<".">>} -> [];
                {json, <<".">>} -> [];
                {protobuf, <<".">>} -> [];
                {geojson, _} -> top_loc(json, S, P);
                _ -> top_loc(Wire, S, P)
            end
    end.

%% The locator forms of ruling 5a of 0.11: a form the line does not take on
%% the pack's wire is bad-locator, raised as the line is read.
top_loc(xml, S, _P) ->
    Parts = binary:split(S, <<"/">>, [global]),
    case lists:member(<<>>, Parts) of
        true -> line_error('bad-locator', "xml locator ~s has an empty step", [S]);
        false -> ok
    end,
    Path = lists:droplast(Parts),
    case [X || X <- Path, is_leaf_step(X)] of
        [] -> ok;
        _ -> line_error('bad-locator', "xml locator ~s has a step after @name or #text", [S])
    end,
    case lists:last(Parts) of
        <<"@">> -> line_error('bad-locator', "xml locator ~s has an empty attribute name", [S]);
        <<"@", A/binary>> -> {Path, {attr, A}};
        <<"#text">> -> {Path, text};
        _ -> line_error('bad-locator', "xml locator ~s does not end in @name or #text", [S])
    end;
top_loc(geojson, <<"geometry.lon">>, _P) -> {geom, 1};
top_loc(geojson, <<"geometry.lat">>, _P) -> {geom, 2};
top_loc(geojson, <<"geometry.alt">>, _P) -> {geom, 3};
top_loc(geojson, <<"geometry.", _/binary>> = S, _P) ->
    line_error('bad-locator', "geojson locator ~s: geometry. is followed by lon, lat or alt", [S]);
top_loc(geojson, <<"properties.">> = S, _P) ->
    line_error('bad-locator', "geojson locator ~s has an empty member name", [S]);
top_loc(geojson, <<"properties.", Name/binary>>, _P) -> {prop, Name};
top_loc(geojson, <<>>, _P) ->
    line_error('bad-locator', "geojson locator with an empty member name", []);
top_loc(geojson, Name, _P) -> {top, Name};
top_loc(json, <<".">>, _P) ->
    line_error('bad-directive', "the locator . stands outside a group", []);
top_loc(json, S, _P) ->
    Parts = binary:split(S, <<".">>, [global]),
    case lists:member(<<>>, Parts) of
        true -> line_error('bad-locator', "json path ~s has an empty member name", [S]);
        false -> Parts
    end;
top_loc(bits, S, _P) when ?UPER_LOC(S) ->
    %% outside a UPER pack: bad-directive after the file is read, not
    %% bad-locator (rulings 9 and 24 of 0.19)
    load_error('bad-directive', "the UPER locator ~s outside a pack with encoding uper", [S]);
top_loc(bits, S, #{word_bytes := WB0}) ->
    %% a missing word_bytes line is checked after the file is read
    WB = case WB0 of
             undefined -> 1;
             _ -> WB0
         end,
    %% a bit length (digits only) as the locator is bad-directive; any other
    %% text that is not <word>:<pos>:<len> is bad-locator (ruling 5a of 0.11)
    case binary:match(S, <<":">>) =:= nomatch andalso uint(S) =/= error of
        true -> line_error('bad-directive',
                           "bits locator ~s is a bit length in a fixed-layout pack", [S]);
        false -> ok
    end,
    case [uint(X) || X <- binary:split(S, <<":">>, [global])] of
        [W, Pos, Len] when is_integer(W), is_integer(Pos), is_integer(Len), Len >= 1 ->
            {W * WB * 8 + Pos, Len};
        _ -> line_error('bad-locator', "bits locator ~s is not <word>:<pos>:<len>", [S])
    end;
top_loc(protobuf, <<".">>, _P) ->
    line_error('bad-directive', "the locator . stands outside a group", []);
top_loc(protobuf, S, _P) ->
    Nums = [uint(X) || X <- binary:split(S, <<".">>, [global])],
    case lists:all(fun(N) -> is_integer(N) andalso N >= 1 andalso N =< 536870911 end, Nums) of
        true -> Nums;
        false -> line_error('bad-locator', "protobuf path ~s is not field numbers from 1 to 536870911", [S])
    end.

is_leaf_step(<<"@", _/binary>>) -> true;
is_leaf_step(<<"#text">>) -> true;
is_leaf_step(_) -> false.

%% The locator of a `group` line.
group_loc(text, S, true, _P) ->
    load_error('bad-directive', "group at ~s is inside a group: text groups do not nest", [S]);
group_loc(text, S, false, _P) ->
    case uint(S) of
        I when is_integer(I) -> I;
        error -> load_error('bad-directive', "text group index ~s is not a field index", [S])
    end;
group_loc(xml, S, _InGroup, _P) ->
    Parts = binary:split(S, <<"/">>, [global]),
    case lists:member(<<>>, Parts) of
        true -> line_error('bad-locator', "xml locator ~s has an empty step", [S]);
        false -> ok
    end,
    Ok = lists:all(fun(<<>>) -> false;
                      (<<"@", _/binary>>) -> false;
                      (<<"#", _/binary>>) -> false;
                      (_) -> true
                   end, Parts),
    case Ok of
        true -> Parts;
        false -> load_error('bad-directive', "xml group locator ~s is not a path of element names", [S])
    end;
group_loc(geojson, <<"geometry", _/binary>> = S, false, _P) ->
    load_error('bad-directive', "geojson group locator ~s is not a member that holds an array", [S]);
group_loc(geojson, S, false, P) -> top_loc(geojson, S, P);
group_loc(geojson, S, true, P) -> top_loc(json, S, P);
group_loc(json, S, _InGroup, P) -> top_loc(json, S, P);
%% `rest` and `last` are not protobuf group locators: bad-directive, a
%% check after the file (rulings 37 and 44 of 0.21); any other step that is
%% not digits stays bad-locator, a line check (5a of 0.11)
group_loc(protobuf, S, _InGroup, _P) when S =:= <<"rest">>; S =:= <<"last">> ->
    load_error('bad-directive', "~s is a group form of a sequential pack, not a protobuf locator", [S]);
group_loc(cbor, <<".">>, true, _P) ->
    line_error('bad-locator', "group . inside a group body", []);
group_loc(cbor, <<".">>, false, _P) -> [];
group_loc(cbor, S, _InGroup, _P) -> ?CBOR(gt_cbor:path(S));
group_loc(protobuf, S, _InGroup, P) -> top_loc(protobuf, S, P);
group_loc(bits, S, _InGroup, #{word_bytes := WB0}) ->
    WB = case WB0 of
             undefined -> 1;
             _ -> WB0
         end,
    case [uint(X) || X <- binary:split(S, <<":">>, [global])] of
        [W, Pos] when is_integer(W), is_integer(Pos) -> W * WB * 8 + Pos;
        _ -> load_error('bad-directive', "bits group locator ~s is not <word>:<pos>", [S])
    end.

%% What follows the locator of a `group` line: on bits `item <bits> count
%% <count-locator | n>`, on the other wires nothing.
group_spec(bits, [<<"item">>, BitsS, <<"count">>, CountS], LocS, P) ->
    Bits = case uint(BitsS) of
               N when is_integer(N), N >= 1 -> N;
               _ -> load_error('bad-directive', "group at ~s: item ~s is not a positive integer",
                               [LocS, BitsS])
           end,
    Count = case binary:match(CountS, <<":">>) of
                nomatch ->
                    case uint(CountS) of
                        C when is_integer(C) -> {fixed, C};
                        error -> load_error('bad-directive', "group at ~s: count ~s is neither a locator nor an integer",
                                            [LocS, CountS])
                    end;
                _ -> {loc, top_loc(bits, CountS, P)}
            end,
    {Bits, Count};
group_spec(bits, _Other, LocS, _P) ->
    load_error('bad-directive', "bits group at ~s is not `<word>:<pos> item <bits> count <count-locator | n>`", [LocS]);
group_spec(text, [<<"item">>, NS], LocS, _P) ->
    case uint(NS) of
        N when is_integer(N), N >= 1 -> {text_item, N};
        _ -> load_error('bad-directive', "group at ~s: item ~s is not a positive integer", [LocS, NS])
    end;
group_spec(text, _Other, LocS, _P) ->
    load_error('bad-directive', "text group at ~s is not `<list> <i> item <n>`", [LocS]);
group_spec(_Wire, [], _LocS, _P) -> none;
group_spec(Wire, [Tok | _], LocS, _P) ->
    load_error('bad-directive', "group at ~s: ~s is not allowed on a ~s wire", [LocS, Tok, Wire]).

%% ===================================================================
%% checks on groups that need the whole file
%% ===================================================================
%% Within one scope (common plus one kind, or one group body) a list is
%% mapped by at most one group. On bits: a group counted by a locator is the
%% last thing in its scope, and a field of an item stays within its item.
check_scopes(#{wire := text} = P) -> text_scopes(P);
check_scopes(#{wire := tlv} = P) -> tlv_scopes(P);
check_scopes(#{wire := cbor} = P) -> ?CBOR(gt_cbor:check_pack(P));
check_scopes(#{wire := cdr}) -> ok;
check_scopes(#{common := Common, kinds := Kinds, wire := Wire}) ->
    case Kinds of
        [] -> check_scope(Common, none, Wire);
        _ ->
            lists:foreach(
              fun(#{lines := Ls}) ->
                      case has_group(Common) orelse has_group(Ls) of
                          true -> check_scope(Common ++ Ls, none, Wire);
                          false -> ok
                      end
              end, Kinds)
    end,
    lists:foreach(fun(Ls) -> check_bodies(Ls, Wire) end,
                  [Common | [maps:get(lines, K) || K <- Kinds]]).

has_group(Lines) -> lists:any(fun(L) -> element(1, L) =:= group end, Lines).

check_bodies(Lines, Wire) ->
    lists:foreach(
      fun({group, List, _, Spec, #{lines := Ls}, _}) ->
              check_scope(Ls, case Spec of none -> none; {Bits, _} -> Bits end, Wire),
              %% protobuf: a body is scalar only when every line is `.`
              %% (ruling 13 of 0.7)
              Dot = fun({field, _, [], _, _, _}) -> true; (_) -> false end,
              case Wire =:= protobuf andalso lists:any(Dot, Ls)
                  andalso not lists:all(Dot, Ls) of
                  true -> load_error('bad-directive',
                                     "the body of group ~s mixes `.` with other lines", [List]);
                  false -> ok
              end,
              %% `with` on a `.` field of a packed group (ruling 4 of 0.18)
              Packed = fun({field, _, [], Tr, _, _}) ->
                               lists:member(Tr, [pvarint, psint, pdouble, pfloat]);
                          (_) -> false
                       end,
              case Wire =:= protobuf andalso lists:all(Packed, Ls) andalso
                  lists:any(fun({field, _, _, _, _, O}) -> element(6, O) =/= none end, Ls) of
                  true -> load_error('bad-directive',
                                     "with on a `.` field of the packed group ~s", [List]);
                  false -> ok
              end,
              check_bodies(Ls, Wire);
         (_) -> ok
      end, Lines).

%% The paths a group must not have for a field at this locator.
through_prefixes(xml, {FPath, _}) -> prefixes(FPath) ++ [FPath];
through_prefixes(bits, _) -> [];
through_prefixes(_Wire, FPath) when is_list(FPath), FPath =/= [] -> prefixes(FPath);
through_prefixes(_, _) -> [].

%% The proper prefixes of a path that are not empty.
prefixes([]) -> [];
prefixes(Path) -> prefixes(lists:droplast(Path), []).

prefixes([], Acc) -> Acc;
prefixes(Path, Acc) -> prefixes(lists:droplast(Path), [Path | Acc]).

check_scope(Lines0, ItemBits, Wire) ->
    %% a gate locator and the lines of a gate block are checked as lines of
    %% the scope (ruling 2 of 0.17)
    Lines = expand_gates(Lines0),
    Groups = [G || G <- Lines, element(1, G) =:= group],
    %% a field's locator does not pass through a group's path (ruling 21 of
    %% 0.7): on xml the field's element path, on json and protobuf a proper
    %% prefix of its path, is no group's path
    GroupPaths = maps:from_list([{element(3, G), true} || G <- Groups]),
    lists:foreach(
      fun({field, Key, FLoc, _, LocT, _}) when Groups =/= [] ->
              case lists:any(fun(Pre) -> maps:is_key(Pre, GroupPaths) end,
                             through_prefixes(Wire, FLoc)) of
                  true -> load_error('bad-directive',
                                     "field ~s at ~s passes through the path of a group",
                                     [Key, LocT]);
                  false -> ok
              end;
         (_) -> ok
      end, Lines),
    %% an `element` path neither equals nor passes through a group's path
    %% (ruling 12 of 0.18)
    lists:foreach(
      fun({element, EPath, PathS}) ->
              case lists:any(fun(G) -> lists:prefix(G, EPath) end, maps:keys(GroupPaths)) of
                  true -> load_error('bad-directive',
                                     "element ~s equals or passes through the path of a group",
                                     [PathS]);
                  false -> ok
              end;
         (_) -> ok
      end, Lines),
    %% a gate does not lie within the items of a fixed-count group of its
    %% scope (ruling 9 of 0.17)
    lists:foreach(
      fun({gloc, {Off, Len}, LocT}) ->
              lists:foreach(
                fun({group, List, Start, {Bits, {fixed, N}}, _, _})
                      when Off < Start + Bits * N, Off + Len > Start ->
                        load_error('bad-directive', "gate ~s lies within the items of group ~s",
                                   [LocT, List]);
                   (_) -> ok
                end, Groups);
         (_) -> ok
      end, Lines),
    Lists = [element(2, G) || G <- Groups],
    case length(lists:usort(Lists)) =:= length(Lists) of
        true -> ok;
        false -> load_error('bad-directive', "a list is mapped by two groups of one scope", [])
    end,
    %% bits: nothing lies at or beyond the start of a group counted by a locator
    Numbered = lists:zip(lists:seq(1, length(Groups)), Groups),
    lists:foreach(
      fun({I, {group, List, Start, {_, {loc, {CO, CL}}}, _, _}}) ->
              case CO + CL > Start of
                  true -> load_error('bad-directive', "the count locator of group ~s reaches the group's start", [List]);
                  false -> ok
              end,
              lists:foreach(
                fun({group, _, _, _, _, _}) -> ok;
                   (L) ->
                        {Off, Len} = element(line_loc_pos(L), L),
                        case Off + Len > Start of
                            true -> load_error('bad-directive',
                                               "~s lies at or beyond the start of group ~s, which is counted by a locator",
                                               [element(tuple_size(L) - line_text_back(L), L), List]);
                            false -> ok
                        end
                end, Lines),
              lists:foreach(
                fun({J, {group, Other, Start2, _, _, _}}) when J =/= I, Start2 >= Start ->
                        load_error('bad-directive',
                                   "group ~s starts at or beyond group ~s, which is counted by a locator",
                                   [Other, List]);
                   ({J, {group, Other, Start2, {Bits2, {fixed, N2}}, _, _}})
                      when J =/= I, Start2 + Bits2 * N2 > Start ->
                        load_error('bad-directive',
                                   "the items of group ~s reach group ~s, which is counted by a locator",
                                   [Other, List]);
                   (_) -> ok
                end, Numbered);
         (_) -> ok
      end, Numbered),
    %% bits: a field of an item, or a nested group with a fixed count, stays
    %% within `item <bits>`
    case ItemBits of
        none -> ok;
        _ ->
            lists:foreach(
              fun({group, List, Start, {Bits, {fixed, N}}, _, _}) when Start + Bits * N > ItemBits ->
                      load_error('bad-directive', "group ~s reaches beyond the bits of its item", [List]);
                 ({group, List, _, {_, {loc, {CO, CL}}}, _, _}) when CO + CL > ItemBits ->
                      load_error('bad-directive',
                                 "the count locator of group ~s reaches beyond the bits of its item", [List]);
                 ({group, _, _, _, _, _}) -> ok;
                 (L) ->
                      case element(line_loc_pos(L), L) of
                          {Off, Len} when Off + Len > ItemBits ->
                              load_error('bad-directive', "~s reaches beyond the bits of its item",
                                         [element(tuple_size(L) - line_text_back(L), L)]);
                          _ -> ok
                      end
              end, Lines)
    end.

%% The lines of a scope with each gate block replaced by its locator
%% ({gloc, Loc, LocText}, for the checks only) and its lines.
expand_gates(Lines) ->
    lists:append([case L of
                      {gate, Loc, _, _, #{lines := Ls}, LocT} ->
                          [{gloc, Loc, LocT} | expand_gates(Ls)];
                      _ -> [L]
                  end || L <- Lines]).

%% position of the locator, and of the locator text from the end, in a line
line_loc_pos({field, _, _, _, _, _}) -> 3;
line_loc_pos({wh, _, _, _}) -> 2;
line_loc_pos({const, _, _, _}) -> 2;
line_loc_pos({gloc, _, _}) -> 2.

line_text_back({field, _, _, _, _, _}) -> 1;
line_text_back(_) -> 0.

%% A bit length the transform does not allow is bad-directive at load.
len_ok(bits, Tr, {_Off, Len}) ->
    case Tr of
        f32 -> Len =:= 32;
        f64 -> Len =:= 64;
        ascii -> Len rem 8 =:= 0 andalso Len >= 8 andalso Len =< 2040;
        utf8 -> Len rem 8 =:= 0 andalso Len >= 8 andalso Len =< 2040;
        sixbit -> Len rem 6 =:= 0 andalso Len >= 6 andalso Len =< 1530;
        smag -> Len >= 2 andalso Len =< 64;
        {smscale, _, _} -> Len >= 2 andalso Len =< 64;
        {f32scale, _, _} -> Len =:= 32;
        {f64scale, _, _} -> Len =:= 64;
        {chars, Set} ->
            W = chars_width(Set),
            Len rem W =:= 0 andalso Len >= W andalso Len =< 2040;
        {chars_stop, Set, _} -> len_ok(bits, {chars, Set}, {0, Len});
        hex -> Len rem 4 =:= 0 andalso Len >= 4 andalso Len =< 2040;
        octal -> Len rem 3 =:= 0 andalso Len >= 3 andalso Len =< 63;
        _ -> Len >= 1 andalso Len =< 64
    end;
len_ok(_Wire, _Tr, _Loc) -> true.

chars_width(ascii7) -> 7;
chars_width(ascii8) -> 8;
chars_width(_) -> 6.

%% `swap` reverses bytes, which a character or digit sequence does not have
%% (sixbit: Version 0.14; chars and octal: Version 0.15).
swap_ok(sixbit) -> false;
swap_ok({chars, _}) -> false;
swap_ok({chars_stop, _, _}) -> false;
swap_ok(hex) -> false;
swap_ok(octal) -> false;
swap_ok(_) -> true.

%% ===================================================================
%% `when` and `const` values -> {Value, Pack}
%% ===================================================================
fixed_value(_Which, bits, {_Off, Len}, LocS, ValS, P) ->
    case uint(ValS) of
        V when is_integer(V), V < (1 bsl Len) -> {V, P};
        V when is_integer(V) ->
            {V, late({bad, "value ~s does not fit ~s", [ValS, LocS]}, P)};
        error ->
            load_error('bad-directive', "bits value ~s at ~s is not an unsigned integer",
                       [ValS, LocS])
    end;
fixed_value(wh, protobuf, _Loc, _LocS, <<"present">>, P) -> {present, P};
fixed_value(_Which, protobuf, _Loc, LocS, ValS, P) ->
    case uint(ValS) of
        V when is_integer(V) -> {V, P};
        error -> load_error('bad-directive',
                            "protobuf value ~s at ~s is not an unsigned integer", [ValS, LocS])
    end;
fixed_value(wh, tlv, {_Path, Size}, LocS, <<"present">>, P) ->
    case Size of
        none -> {present, P};
        _ -> {present, late({bad, "when ~s present: present takes no size", [LocS]}, P)}
    end;
fixed_value(const, tlv, _Loc, LocS, <<"present">>, P) ->
    {{uint, 0}, late({bad, "const ~s present: a const needs a value", [LocS]}, P)};
fixed_value(Which, tlv, {_Path, Size}, LocS, ValS, P) ->
    case {uint(ValS), Size} of
        {error, _} ->
            {{uint, 0}, late({bad, "~s ~s: value ~s is not an unsigned decimal integer",
                              [Which, LocS, ValS]}, P)};
        {V, none} ->
            {{uint, V}, late({bad, "~s ~s ~s: a numeric value needs a size", [Which, LocS, ValS]}, P)};
        {V, N} when V >= 1 bsl (8 * N) ->
            {{uint, V}, late({bad, "~s ~s: value ~s does not fit ~p bytes", [Which, LocS, ValS, N]}, P)};
        {V, _} -> {{uint, V}, P}
    end;
fixed_value(wh, cbor, _Loc, _LocS, <<"present">>, P) -> {present, P};
fixed_value(const, cbor, _Loc, LocS, <<"present">>, _P) ->
    load_error('bad-directive', "const ~s present: a const needs a value", [LocS]);
fixed_value(_Which, cbor, _Loc, _LocS, ValS, P) -> {?CBOR(gt_cbor:fixed(ValS)), P};
fixed_value(wh, _Text, _Loc, _LocS, <<"present">>, P) -> {present, P};
fixed_value(const, _Text, _Loc, LocS, <<"present">>, _P) ->
    load_error('bad-directive', "const ~s present: write =present for the text", [LocS]);
fixed_value(_Which, _Text, _Loc, _LocS, <<"=", V/binary>>, P) -> {{text, V, true}, P};
fixed_value(_Which, _Text, _Loc, _LocS, V, P) -> {{text, V, false}, P}.

%% ---- `when` value lists and ranges (0.20) ----
%% A `when` value is a list of values separated by commas; on `bits` and
%% `protobuf` an item may be a range `<lo>..<hi>`. One plain value keeps its
%% 0.5 form (an integer, `present`, or {text, T, Forced}); a list, or a
%% range, is {anyof, [Item]}: Item = integer() | {Lo, Hi} on bits and
%% protobuf, {text, T, Forced} on the text wires. The first item is the one
%% written.
%% The `text` wire keeps one literal value, a comma included, and `tlv`
%% takes no list or range (ruling 38 of 0.20).
when_value(text, Loc, LocS, ValS, P) -> fixed_value(wh, text, Loc, LocS, ValS, P);
%% `cbor` takes no list or range either: a comma stays in the one text value,
%% `present` included (ruling 36 of 0.28).
when_value(cbor, Loc, LocS, ValS, P) -> fixed_value(wh, cbor, Loc, LocS, ValS, P);
when_value(tlv, Loc, LocS, ValS, P) ->
    {Val, P1} = fixed_value(wh, tlv, Loc, LocS, ValS, P),
    case binary:match(ValS, <<",">>) of
        nomatch -> {Val, P1};
        _ -> {Val, late({bad, "when ~s ~s: a tlv when takes one value, not a list", [LocS, ValS]}, P1)}
    end;
when_value(Wire, Loc, LocS, ValS, P) ->
    Items = value_items(ValS, ["when ", LocS]),
    Numeric = Wire =:= bits orelse Wire =:= protobuf,
    case Items of
        [<<"present">>] -> fixed_value(wh, Wire, Loc, LocS, ValS, P);
        _ ->
            case lists:member(<<"present">>, Items) of
                true -> load_error('bad-directive', "when ~s: present may not be combined with other values",
                                   [LocS]);
                false -> ok
            end,
            case {Numeric, Items} of
                {false, [_]} -> fixed_value(wh, Wire, Loc, LocS, ValS, P);
                {false, _} -> {{anyof, [text_item(I) || I <- Items]}, P};
                {true, _} ->
                    Parsed = [num_item(I, LocS) || I <- Items],
                    Bits = case Wire of
                               bits -> element(2, Loc);
                               protobuf -> 64
                           end,
                    case Parsed of
                        [N] when is_integer(N) -> fixed_value(wh, Wire, Loc, LocS, ValS, P);
                        _ ->
                            P1 = case lists:all(fun(I) -> item_fits(I, Bits) end, Parsed) of
                                     true -> P;
                                     false -> late({bad, "when ~s: a value of ~s does not fit the field",
                                                    [LocS, ValS]}, P)
                                 end,
                            {{anyof, Parsed}, P1}
                    end
            end
    end.

%% The value of a sequential `when` of Len bits.
seq_when_value(ValS, Len) ->
    Items = value_items(ValS, ["when ", integer_to_list(Len)]),
    Parsed = [num_item(I, ValS) || I <- Items],
    case lists:all(fun(I) -> item_fits(I, Len) end, Parsed) of
        true -> ok;
        false -> load_error('bad-directive', "when value ~s does not fit ~p bits", [ValS, Len])
    end,
    case Parsed of
        [N] when is_integer(N) -> N;
        _ -> {anyof, Parsed}
    end.

text_item(<<"=", V/binary>>) -> {text, V, true};
text_item(V) -> {text, V, false}.

%% The items of a comma-separated value list; `""` alone is the one empty
%% text, and an empty item is bad-directive (ruling 16 of 0.20).
value_items(<<>>, _What) -> [<<>>];
value_items(ValS, What) ->
    Items = binary:split(ValS, <<",">>, [global]),
    case lists:member(<<>>, Items) of
        true -> load_error('bad-directive', "~s: an empty item in the list ~s", [What, ValS]);
        false -> Items
    end.

%% An unsigned decimal value or a range lo..hi with lo =< hi.
num_item(I, What) ->
    case binary:split(I, <<"..">>, [global]) of
        [D] ->
            case uint(D) of
                N when is_integer(N) -> N;
                error -> load_error('bad-directive', "~s: ~s is not an unsigned decimal integer", [What, I])
            end;
        [A, B] ->
            case {uint(A), uint(B)} of
                {Lo, Hi} when is_integer(Lo), is_integer(Hi), Lo =< Hi -> {Lo, Hi};
                {Lo, Hi} when is_integer(Lo), is_integer(Hi) ->
                    load_error('bad-directive', "~s: the range ~s has its low end above its high end", [What, I]);
                _ -> load_error('bad-directive', "~s: ~s is not a range of unsigned decimal integers", [What, I])
            end;
        _ -> load_error('bad-directive', "~s: ~s is not a value or a range", [What, I])
    end.

item_fits({_Lo, Hi}, Bits) -> Hi < (1 bsl Bits);
item_fits(N, Bits) -> N < (1 bsl Bits).

%% Does a wire value match a `when` value (an integer or an anyof list)?
when_match(V, Val) when is_integer(Val) -> V =:= Val;
when_match(V, {anyof, Items}) when is_integer(V) ->
    lists:any(fun({Lo, Hi}) -> V >= Lo andalso V =< Hi;
                 (N) -> V =:= N
              end, Items);
when_match(_V, _Val) -> false.

%% The implicit `requires` term of each `when ... as <key>` line of a kind
%% (0.30): the entity holds the key and the `when` matches its value. The
%% `when` lines are the first lines of a kind.
%% (0.52) an `optional` one also holds when the entity does not hold the key.
as_holds([{swhen, _, Val, Key, _, Opt} | Rest], Model) when Key =/= none ->
    case maps:find(Key, Model) of
        {ok, V} -> as_match(V, Val) =/= false andalso as_holds(Rest, Model);
        error -> Opt andalso as_holds(Rest, Model)
    end;
as_holds([{swhen, _, _, none, _, _} | Rest], Model) -> as_holds(Rest, Model);
as_holds(_, _Model) -> true.

%% Does a `when` match an entity's value? The value is read as an unsigned
%% 64-bit pattern (ruling 7 of 0.30) -> {true, Bits} | false.
as_match(V, Val) when is_integer(V), V >= -(1 bsl 63), V < (1 bsl 64) ->
    U = case V < 0 of
            true -> V + (1 bsl 64);
            false -> V
        end,
    case when_match(U, Val) of
        true -> {true, U};
        false -> false
    end;
as_match(_V, _Val) -> false.

%% The value a `when` writes: its value, or the first listed (a range's lo).
when_first({anyof, [{Lo, _} | _]}) -> Lo;
when_first({anyof, [First | _]}) -> First;
when_first(V) -> V.

%% ===================================================================
%% transforms: each is valid on one kind of wire
%% ===================================================================
%% -> {Transform, [LateCheck]}: on the text wire, and for a transform valid
%% only on the text wire, the wire check runs after the file is read
%% (ruling 10 of 0.10).
%% On tlv a transform whose name or parameters do not parse is bad-directive
%% after the file is read (ruling 8 of 0.13); the line keeps the placeholder
%% `invalid`, and the pack never loads.
parse_transform(Wire, S) when Wire =:= tlv; Wire =:= cbor ->
    try transform(S) of
        _ -> parse_transform1(Wire, S)
    catch error:{E, _, Msg} when E =:= load_error; E =:= line_error ->
        %% not a line check on tlv (ruling 8 of 0.13) nor on cbor (ruling 25
        %% of 0.28)
        {invalid, [{bad, "transform ~s on a ~s wire: ~s", [S, Wire, Msg]}]}
    end;
parse_transform(Wire, S) -> parse_transform1(Wire, S).

parse_transform1(Wire, S) ->
    {Class, Tr} = transform(S),
    %% the transforms of 0.15 on a wire they do not list are bad-directive;
    %% the older ones keep bad-transform (ruling 26 of 0.15). On tlv every
    %% transform outside its table is bad-directive after the file is read
    %% (ruling 8 of 0.13), which the late check below gives.
    case {Class, Wire} of
        {bits15, bits} -> ok;
        {text15, W} when W =:= xml; W =:= json; W =:= geojson -> ok;
        %% iso8601_s is valid where iso8601_ms is, and bad-directive on
        %% another wire (ruling 1 of 0.26)
        {text26, W} when W =:= xml; W =:= json; W =:= geojson; W =:= text -> ok;
        {_, tlv} -> ok;
        {_, cbor} -> ok;
        {C, _} when C =:= bits15; C =:= text15; C =:= text26 ->
            load_error('bad-directive', "transform ~s is not valid on a ~s wire", [S, Wire]);
        _ -> ok
    end,
    Ok = case {Class, Wire} of
             %% on cbor the transforms of its table, every other after the file
             {_, cbor} ->
                 case ?CBOR(gt_cbor:transform_ok(Tr)) of
                     true -> true;
                     false -> late
                 end;
             %% 0.46: its own table of wires
             {charcode, Cw} ->
                 {charcode, Kind, _} = Tr,
                 case Cw of
                     bits -> Kind =/= codestr;
                     _ when Cw =:= xml; Cw =:= json; Cw =:= geojson; Cw =:= text -> Kind =/= code;
                     _ -> false
                 end;
             {part, Pw} -> lists:member(Pw, [xml, json, geojson, text]);     % 0.64
             {bits15, bits} -> true;
             {text15, Tw} when Tw =/= tlv -> true;
             {text26, Tw} when Tw =/= tlv -> true;
             {text, xml} -> true;
             {text, geojson} -> true;
             {text, json} -> true;
             {text, text} -> true;
             {textonly, text} -> true;
             {json, json} -> true;
             {bits, bits} -> true;
             %% sixbit on another wire is bad-directive (0.14)
             {sixbit, bits} -> true;
             {sixbit, _} -> late;
             {protobuf, protobuf} -> true;
             {tlvonly, tlv} -> true;
             %% `hex` on bits (Version 0.22)
             {tlvonly, bits} when Tr =:= hex -> true;
             %% `utf8` on bits (Version 0.55)
             {tlvonly, bits} when Tr =:= utf8 -> true;
             {tlvonly, _} -> late;
             {bits, tlv} ->
                 case tlv_transform(Tr) of
                     true -> true;
                     false -> late
                 end;
             {_, tlv} -> late;
             {textonly, _} -> late;
             {_, text} -> late;
             _ -> false
         end,
    %% a transform on a wire it is not valid for is checked after the file
    %% is read (ruling 5b of 0.11)
    case Ok of
        true -> {Tr, []};
        _ -> {Tr, [{bad, "transform ~s is not valid on a ~s wire", [S, Wire]}]}
    end.

transform(<<"string">>)     -> {text, string};
transform(<<"float">>)      -> {text, float};
transform(<<"int">>)        -> {text, int};
transform(<<"iso8601_ms">>) -> {text, iso8601_ms};
transform(<<"iso8601_short">>) -> {text15, iso8601_short};     % 0.18
transform(<<"iso8601_s">>) -> {text26, iso8601_s};             % 0.26
transform(<<"iso8601_si">>) -> {text15, iso8601_si};           % 0.55
transform(<<"bool">>)       -> {json, bool};
transform(<<"uint">>)       -> {bits, uint};
transform(<<"twos">>)       -> {bits, twos};
transform(<<"f32">>)        -> {bits, f32};
transform(<<"f64">>)        -> {bits, f64};
transform(<<"ascii">>)      -> {bits, ascii};
transform(<<"sixbit">>)     -> {sixbit, sixbit};
transform(<<"linscale:", Rest/binary>> = S) ->
    %% ruling 4d of 0.11: <maxpos> an unsigned decimal integer of at least 1,
    %% <range> number text that does not read as zero
    case binary:split(Rest, <<":">>, [global]) of
        [MaxS, RangeS] ->
            Max = case gt_num:uint_text(MaxS) of
                      {ok, M} when M >= 1 -> M;
                      _ -> line_error('bad-directive', "~s: ~s is not an unsigned decimal integer of at least 1",
                                      [S, MaxS])
                  end,
            {bits, {linscale, Max, nonzero(RangeS, S)}};
        _ -> line_error('bad-directive', "~s is not linscale:<maxpos>:<range>", [S])
    end;
transform(<<"uscale:", Rest/binary>> = S) -> {bits, scale(uscale, Rest, S)};
transform(<<"sscale:", Rest/binary>> = S) -> {bits, scale(sscale, Rest, S)};
transform(<<"text">>)       -> {cbor, text};              % 0.28
transform(<<"bytes">>)      -> {cbor, bytes};
transform(<<"epoch_s">>)    -> {cbor, epoch_s};
transform(<<"utf8">>)       -> {tlvonly, utf8};
transform(<<"hex">>)        -> {tlvonly, hex};
%% Version 0.15: value transforms
transform(<<"uiscale:", Rest/binary>> = S) -> {bits15, exact_scale(uiscale, Rest, S)};
transform(<<"siscale:", Rest/binary>> = S) -> {bits15, exact_scale(siscale, Rest, S)};
transform(<<"iscale:", Rest/binary>> = S) -> {text15, exact_scale(iscale, Rest, S)};
transform(<<"smag">>) -> {bits15, smag};
transform(<<"octal">>) -> {bits15, octal};
transform(<<"smscale:", Rest/binary>> = S) -> {bits15, float_scale(smscale, Rest, S)};
transform(<<"f32scale:", Rest/binary>> = S) -> {bits15, float_scale(f32scale, Rest, S)};
transform(<<"f64scale:", Rest/binary>> = S) -> {bits15, float_scale(f64scale, Rest, S)};
transform(<<"scale:", Rest/binary>> = S) -> {text15, float_scale(scale, Rest, S)};
transform(<<"part">> = S) -> {part, part_transform(S)};          % 0.64
transform(<<"part:", _/binary>> = S) -> {part, part_transform(S)};
%% code, codestr and codenum (0.46): {charcode, Kind, ListText} until the
%% file is read (ruling 15), then {charcode, Kind, [{Characters, Size, Width}]}
transform(<<"code:", L/binary>>) -> {charcode, {charcode, code, L}};
transform(<<"codestr:", L/binary>>) -> {charcode, {charcode, codestr, L}};
transform(<<"codenum:", L/binary>>) -> {charcode, {charcode, codenum, L}};
transform(<<"code">>) -> {charcode, {charcode, code, <<>>}};
transform(<<"codestr">>) -> {charcode, {charcode, codestr, <<>>}};
transform(<<"codenum">>) -> {charcode, {charcode, codenum, <<>>}};
transform(<<"chars:icao6">>) -> {bits15, {chars, icao6}};
transform(<<"chars:ais6">>) -> {bits15, {chars, ais6}};
transform(<<"chars:ascii7">>) -> {bits15, {chars, ascii7}};
transform(<<"chars:ascii8">>) -> {bits15, {chars, ascii8}};     % 0.22
transform(<<"chars", _/binary>> = S) ->
    load_error('bad-directive', "~s names no character set (icao6, ais6, ascii7, ascii8)", [S]);
transform(T) when T =:= <<"uiscale">>; T =:= <<"siscale">>; T =:= <<"iscale">>;
                  T =:= <<"smscale">>; T =:= <<"f32scale">>; T =:= <<"f64scale">>;
                  T =:= <<"scale">> ->
    load_error('bad-directive', "~s needs a factor", [T]);
transform(<<"smag:", _/binary>> = S) -> load_error('bad-directive', "smag takes no parameter: ~s", [S]);
transform(<<"octal:", _/binary>> = S) -> load_error('bad-directive', "octal takes no parameter: ~s", [S]);
transform(<<"hex:", _/binary>> = S) -> load_error('bad-directive', "hex takes no parameter: ~s", [S]);
transform(<<"pstring">>)    -> {protobuf, pstring};
transform(<<"pvarint">>)    -> {protobuf, pvarint};
transform(<<"psint">>)      -> {protobuf, psint};
transform(<<"pdouble">>)    -> {protobuf, pdouble};
transform(<<"pfloat">>)     -> {protobuf, pfloat};
transform(<<"int:", W/binary>> = S) -> {textonly, {int_w, tparam(W, 1, 20, S)}};
transform(<<"dec:", Rest/binary>> = S) ->
    case binary:split(Rest, <<":">>, [global]) of
        [F] -> {textonly, {dec, tparam(F, 0, 9, S), none}};
        [F, W] -> {textonly, {dec, tparam(F, 0, 9, S), tparam(W, 1, 20, S)}};
        _ -> line_error('bad-directive', "~s is not dec:<f>[:<w>]", [S])
    end;
transform(<<"dm:", Rest/binary>> = S) ->
    case binary:split(Rest, <<":">>, [global]) of
        [D, F, <<Pos, Neg>>] when Pos >= $A, Pos =< $Z, Neg >= $A, Neg =< $Z, Pos =/= Neg ->
            {textonly, {dm, tparam(D, 1, 3, S), tparam(F, 0, 9, S), Pos, Neg}};
        _ -> line_error('bad-directive', "~s is not dm:<d>:<f>:<PN>, two different letters A to Z", [S])
    end;
transform(<<"hms:", F/binary>> = S) -> {textonly, {hms, tparam(F, 0, 3, S)}};
transform(<<"hms_dmy:", F/binary>> = S) -> {textonly, {hms_dmy, tparam(F, 0, 3, S)}};
transform(T) ->
    %% a transform's name is the text before its first `:`
    [Name | _] = binary:split(T, <<":">>),
    Known = [<<"string">>, <<"float">>, <<"int">>, <<"iso8601_ms">>, <<"iso8601_s">>, <<"iso8601_si">>,
             <<"bool">>, <<"uint">>,
             <<"twos">>, <<"f32">>, <<"f64">>, <<"ascii">>, <<"linscale">>, <<"uscale">>,
             <<"sscale">>, <<"pstring">>, <<"pvarint">>, <<"psint">>, <<"pdouble">>,
             <<"pfloat">>, <<"dec">>, <<"dm">>, <<"hms">>, <<"hms_dmy">>,
             <<"utf8">>, <<"hex">>, <<"text">>, <<"bytes">>, <<"epoch_s">>],
    case lists:member(Name, Known) of
        true -> line_error('bad-directive', "transform ~s: its parameters are not valid", [T]);
        false -> line_error('unknown-transform', "~s", [T])
    end.

%% <factor>[:<offset>] (ruling 4d of 0.11)
scale(Name, Rest, S) ->
    case binary:split(Rest, <<":">>, [global]) of
        [F] -> {Name, scale_factor(F, S), 0.0};
        [F, O] ->
            case gt_num:num_text(O) of
                {ok, Off} -> {Name, scale_factor(F, S), Off};
                error -> line_error('bad-directive', "~s: offset ~s is not number text", [S, O])
            end;
        %% <places> (Version 0.55): uscale and sscale only, a decimal
        %% integer from 0 to 15, leading zeros allowed
        [F, O, PlS] when Name =:= uscale; Name =:= sscale ->
            {Name, Fac, Off} = scale(Name, <<F/binary, ":", O/binary>>, S),
            case gt_num:uint_text(PlS) of
                {ok, Pl} when Pl =< 15 -> {Name, Fac, Off, Pl};
                _ -> line_error('bad-directive', "~s: places ~s is not a decimal integer from 0 to 15",
                                [S, PlS])
            end;
        _ -> line_error('bad-directive', "~s has too many parameters", [S])
    end.

%% A factor of uscale or sscale: number text that does not read as zero, or
%% <num>/<den> of two unsigned decimal integers, neither zero.
scale_factor(Text, S) ->
    case binary:split(Text, <<"/">>, [global]) of
        [_] -> {dec, nonzero(Text, S)};
        [N, D] ->
            case {gt_num:uint_text(N), gt_num:uint_text(D)} of
                {{ok, Num}, {ok, Den}} when Num >= 1, Den >= 1 -> {frac, float(Num), float(Den)};
                _ -> line_error('bad-directive', "~s: ~s is not <num>/<den> of two integers above zero",
                                [S, Text])
            end;
        _ -> line_error('bad-directive', "~s: ~s is not a factor", [S, Text])
    end.

nonzero(Text, S) ->
    case gt_num:num_text(Text) of
        {ok, F} when F /= 0.0 -> F;
        _ -> line_error('bad-directive', "~s: ~s is not number text that reads as other than zero",
                        [S, Text])
    end.

%% The factor of the `scale` derive function (ruling 1 of 0.5, ruling 2c of
%% 0.11): number text, or <num>/<den> where <num> is integer text and <den>
%% an unsigned decimal integer that is not zero; a derive function is not a
%% transform, so ruling 25 of 0.15 leaves <num> signed
%% -> {dec, float()} | {frac, float(), float()}.
factor(Text) ->
    case binary:split(Text, <<"/">>, [global]) of
        [_] -> {dec, number(Text)};
        [N, D] ->
            case {gt_num:int_text(N), gt_num:uint_text(D)} of
                {{ok, Num}, {ok, Den}} when Den >= 1 -> {frac, float(Num), float(Den)};
                _ -> load_error('bad-directive', "~s is not a fraction", [Text])
            end;
        _ -> load_error('bad-directive', "~s is not a fraction", [Text])
    end.

%% The exact scales (0.15): <factor>[:<offset>], the factor a decimal or a
%% fraction read exactly, in lowest terms with a numerator and a denominator
%% each at most 2^32 and not 0; the offset a decimal integer below 2^63 in
%% absolute value -> {Name, Num, Den, Offset}, Den > 0.
exact_scale(Name, Rest, S) ->
    {F, O} = case binary:split(Rest, <<":">>, [global]) of
                 [F0] -> {F0, 0};
                 [F0, O0] -> {F0, exact_offset(O0, S)};
                 _ -> load_error('bad-directive', "~s has too many parameters", [S])
             end,
    {N0, D0} = exact_factor(F, S),
    G = gcd(abs(N0), D0),
    {N, D} = {N0 div G, D0 div G},
    case N =/= 0 andalso abs(N) =< (1 bsl 32) andalso D =< (1 bsl 32) of
        true -> {Name, N, D, O};
        false -> load_error('bad-directive', "the factor of ~s is 0 or does not fit 2^32 in lowest terms", [S])
    end.

exact_factor(F, S) ->
    case binary:split(F, <<"/">>, [global]) of
        [Dec] ->
            {Neg, Body} = minus(Dec),
            case binary:split(Body, <<".">>, [global]) of
                [I] -> {sign(Neg, digits_int(I, S)), 1};
                [I, Fr] ->
                    IV = digits_int(I, S),
                    FV = digits_int(Fr, S),
                    Den = pow10(byte_size(Fr)),
                    {sign(Neg, IV * Den + FV), Den};
                _ -> load_error('bad-directive', "~s: the factor is not a decimal", [S])
            end;
        [Num, Den] ->
            {Neg, NumB} = minus(Num),
            NV = digits_int(NumB, S),
            case digits_int(Den, S) of
                0 -> load_error('bad-directive', "~s: the denominator is 0", [S]);
                DV -> {sign(Neg, NV), DV}
            end;
        _ -> load_error('bad-directive', "~s: the factor is not a fraction", [S])
    end.

exact_offset(O, S) ->
    {Neg, Body} = minus(O),
    V = sign(Neg, digits_int(Body, S)),
    case abs(V) < (1 bsl 63) of
        true -> V;
        false -> load_error('bad-directive', "~s: the offset does not fit below 2^63", [S])
    end.

minus(<<$-, R/binary>>) -> {true, R};
minus(B) -> {false, B}.

sign(true, V) -> -V;
sign(false, V) -> V.

%% one or more decimal digits, nothing else
digits_int(B, S) ->
    case B =/= <<>> andalso lists:all(fun(C) -> C >= $0 andalso C =< $9 end, binary_to_list(B)) of
        true -> binary_to_integer(B);
        false -> load_error('bad-directive', "~s: ~s is not decimal digits", [S, B])
    end.

pow10(0) -> 1;
pow10(N) -> 10 * pow10(N - 1).

gcd(A, 0) -> A;
gcd(A, B) -> gcd(B, A rem B).

%% The float scales of 0.15 read factor and offset as sscale does
%% (ruling 25 of 0.15: a fraction has unsigned num and den).
float_scale(Name, Rest, S) -> scale(Name, Rest, S).

%% Number text (ruling 2b of 0.11).
number(Text) ->
    case gt_num:num_text(Text) of
        {ok, F} -> F;
        error -> load_error('bad-directive', "~s is not number text", [Text])
    end.

%% ===================================================================
%% tokens
%% ===================================================================
%% Tokenise one line -> [binary()]. '#' starts a comment only at a token
%% boundary (line start or after whitespace); inside a token, and inside a
%% double-quoted value, it is literal. A double-quoted value may contain
%% whitespace and cannot contain a double quote.
%% A value that begins with `"` and has no closing `"` on its line is
%% unterminated-quote (ruling 5 of 0.11); tokens_lax/1 reads it to the end
%% of the line, for the readers that look ahead.
tokens(Line) when is_list(Line) -> tokens(unicode:characters_to_binary(Line));
%% Tokens are separated by space, tab and carriage return only (lines are
%% split at line feed); any other byte, U+00A0 included, is part of a token
%% (ruling 15 of 0.18). Pack and model lines share this tokenizer.
tokens(Line) -> tokens(Line, [], strict).

tokens_lax(Line) when is_list(Line) -> tokens_lax(unicode:characters_to_binary(Line));
tokens_lax(Line) -> tokens(Line, [], lax).

tokens(<<>>, Acc, _Mode) -> lists:reverse(Acc);
tokens(<<C, Rest/binary>>, Acc, Mode) when C =:= $\s; C =:= $\t; C =:= $\r ->
    tokens(Rest, Acc, Mode);                   % skip inter-token whitespace
tokens(<<$#, _/binary>>, Acc, _Mode) -> lists:reverse(Acc);   % comment to end of line
tokens(<<$", Rest/binary>>, Acc, Mode) ->
    N = scan_quoted(Rest, 0),
    <<Tok:N/binary, Rest1/binary>> = Rest,
    case Rest1 of
        <<$", Rest2/binary>> -> tokens(Rest2, [Tok | Acc], Mode);
        <<>> when Mode =:= strict ->
            load_error('unterminated-quote', "the value \"~ts has no closing quote", [Tok]);
        <<>> -> tokens(<<>>, [Tok | Acc], Mode)
    end;
tokens(Line, Acc, Mode) ->
    N = scan_bare(Line, 0),
    <<Tok:N/binary, Rest1/binary>> = Line,
    tokens(Rest1, [Tok | Acc], Mode).

scan_quoted(Bin, N) ->
    case Bin of
        <<_:N/binary, $", _/binary>> -> N;
        <<_:N/binary>> -> N;
        _ -> scan_quoted(Bin, N + 1)
    end.

%% Length of a bare token: up to the next whitespace ('#' mid-token is literal).
scan_bare(Bin, 0) ->
    case binary:match(Bin, [<<" ">>, <<"\t">>, <<"\r">>]) of
        {Pos, _} -> Pos;
        nomatch -> byte_size(Bin)
    end.

%% ===================================================================
%% sequential layouts (engine-spec Version 0.8)
%% ===================================================================
%% In a `layout sequential` pack a locator is a bit length and the lines are
%% read in file order from a cursor. Lines:
%%   {sfield, [{Key, Via}], Len, Transform, LenText, Swap, Trim, Absent, With, Ext}
%%   (Ext: the 0.56 options of the field line, as in a fixed layout)
%%     With (0.18) applies to the first key only: the `also` keys stay
%%     candidates when the line is suppressed
%%        the first key is the `field` line's, the others those of the `also`
%%        lines after it
%%   {sconst, Len, Value} | {pad, Len} | {align, N} | {swhen, Len, Value, As, At, Opt}
%%     Opt (0.52): `as <key> optional`
%%     At (0.33) = none | Offset: a look-ahead `when ... at <offset>`, read
%%     at the kind start plus Offset without moving the cursor
%%     As (0.30) = none | Key: the key `as <key>` binds the bits to
%%   {presence, Id, Size :: pos_integer() | fx}
%%   {ifb, [{Id, Bit, Negated}], Body} | {opt, Body}
%%   {chain, FirstPart, [Part], EndsWithFx}   each later part follows an fx bit
%%   {len, Len, bytes | bits, Plus, Min, Body} | {lenwhole, Len, Plus}
%%     Min (0.60): the least extent in the block's units, 0 when not stated
%%   {lenref, Count, Units, Body}   (0.83) a block of a count's units of Units
%%        bits; Count its name, the count's id once resolved
%%   {sgroup, List, {count, Len} | while | more | fx,
%%            #{lines, defaults, kinds => [Kind]}}
%%   {switch, Key, Ref, [Case], none | Case}   (0.20) Case = #{vals, lines,
%%        defaults, named}: vals the case values (canonical text once the
%%        pack is loaded, [] for the else), named the {PresenceId, Bit}
%%        that the case's own `if` lines name (ruling 21)
%% A kind's `requires` holds terms: Key | {Key, [ValueText]} (0.20).
%% The `when` lines of a kind are the first lines of its `lines`.
%% While the file is read a presence is {presence, Name, Size} and an `if`
%% names {Name, Bit, Negated}; seq_resolve/1 gives every presence line an id,
%% binds each `if` name to the presence visible where it stands, and records
%% the bits some `if` names in `presence_named`.
seq_line([Dir | _] = Tokens, #{sstack := Stack} = P) ->
    PackLevel = [<<"format">>, <<"version">>, <<"wire">>, <<"layout">>, <<"bit_order">>,
                 <<"armor">>, <<"encoding">>, <<"framing">>, <<"charset">>,
                 <<"delimiter">>, <<"start">>, <<"checksum">>, <<"tag">>, <<"key">>,
                 <<"distribution">>, <<"source">>, <<"uses">>, <<"typemap">>, <<"map">>,
                 <<"root">>, <<"word_bytes">>],
    case Stack of
        [#{type := switch, phase := none} | _] when Dir =/= <<"case">>, Dir =/= <<"else">> ->
            load_error('bad-directive', "~s stands between a switch and its first case", [Dir]);
        _ -> ok
    end,
    case lists:member(Dir, PackLevel) of
        true when Stack =/= [] ->
            load_error('bad-directive', "~s is not allowed inside a block", [Dir]);
        true when Dir =:= <<"word_bytes">> ->
            load_error('bad-directive', "word_bytes is not used in a sequential pack", []);
        true -> apply_line(Tokens, P);
        false -> seq_apply(Tokens, P)
    end.

seq_apply([<<"field">>, Key, LocS, TrS | OptToks], P0) when ?UPER_LOC(LocS) ->
    uper_field(Key, LocS, TrS, OptToks, P0);
seq_apply([<<"field">>, Key, <<"until:", CodeS/binary>> = LocS, TrS | OptToks0], P0) ->
    until_field(Key, LocS, CodeS, TrS, OptToks0, P0);
seq_apply([<<"field">>, Key, LenS, TrS | OptToks0], P0) ->
    {Tr0, TrChecks} = parse_transform(bits, TrS),
    {Stop, OptToks} = take_stop(OptToks0),
    {Tr, StopChecks} = stop_checked(Stop, Tr0, TrS),
    Len = seq_loc(LenS, infinity),
    {Unlisted, {Via, Swap, Trim, Optional, _, With, _} = Opts0} = field_opts(OptToks),
    {_, UnlistedChecks} = unlisted(Unlisted, Tr, TrS, Via),
    {Opts, AbsentChecks} = sentinels(bits, Tr, Len, Opts0),
    Absent = element(5, Opts),
    case Optional of
        true -> load_error('bad-directive', "optional is not a field option of a sequential pack", []);
        false -> ok
    end,
    Checks = TrChecks ++ StopChecks ++ UnlistedChecks ++
        [{bad, "~s does not allow the bit length ~s", [TrS, LenS]}
         || not len_ok(bits, Tr, {0, Len})] ++
        [{bad, "swap on a field of ~s bits: the length is not a multiple of 8", [LenS]}
         || Swap, Len rem 8 =/= 0] ++
        [{bad, "swap with ~s", [TrS]} || Swap, not swap_ok(Tr)] ++
        [{bad, "trim on a field of ~s bits: valid only with ascii, utf8 or sixbit", [LenS]}
         || Trim, Tr =/= ascii, Tr =/= utf8, Tr =/= sixbit] ++
        [{charcode, Tr, TrS, Len} || is_charcode(Tr)] ++
        [{via, Via} || Via =/= none] ++
        AbsentChecks ++
        ext_checks(bits, Tr, none, false, LenS, element(7, Opts)),
    P1 = lists:foldl(fun late/2, P0, Checks),
    seq_add({sfield, [{Key, Via}], Len, Tr, LenS, Swap, Trim, Absent, With, element(7, Opts)}, P1);
seq_apply([<<"also">>, Key | Rest], P0) ->
    Via = case Rest of
              [] -> none;
              [<<"via">>, T] -> T;
              _ -> load_error('bad-directive', "also ~s is not `also <key> [via <table>]`", [Key])
          end,
    P = case Via of
            none -> P0;
            _ -> late({via, Via}, P0)
        end,
    case seq_lines(P) of
        [{sfield, Keys, Len, Tr, LenS, Swap, Trim, Absent, With, SExt} | Before] ->
            seq_set_lines([{sfield, Keys ++ [{Key, Via}], Len, Tr, LenS, Swap, Trim, Absent, With, SExt}
                           | Before], P);
        _ -> load_error('bad-directive', "also ~s does not follow a field line", [Key])
    end;
seq_apply([<<"const">>, LenS, ValS], P) ->
    Len = seq_loc(LenS, 64),
    seq_add({sconst, Len, seq_value(ValS, Len)}, P);
seq_apply([<<"pad">>, LenS], P) -> seq_add({pad, seq_len(LenS, 0, infinity)}, P);
seq_apply([<<"align">>, NS], P) -> seq_add({align, seq_len(NS, 1, infinity)}, P);
seq_apply([<<"when">>, LenS, ValS, {as, Key, Opt}], P) -> seq_when(LenS, ValS, Key, none, Opt, P);
seq_apply([<<"when">>, LenS, ValS, {at, Off, Key, Opt}], P) ->
    %% a bad offset is reported after the module checks (when_form/2)
    seq_when(LenS, ValS, Key, case Off of bad -> 0; _ -> Off end, Opt, P);
seq_apply([<<"when">>, LenS, ValS], P) -> seq_when(LenS, ValS, none, none, false, P);
seq_apply([<<"presence">>, Name, SizeS], P) ->
    Size = case SizeS of
               <<"fx">> -> fx;
               _ -> seq_len(SizeS, 1, 64)
           end,
    seq_add({presence, Name, Size}, P);
seq_apply([<<"if">> | Conds], P) when Conds =/= [] ->
    seq_push(#{type => 'if', hdr => [seq_cond(C) || C <- Conds]}, P);
seq_apply([<<"opt">>], P) -> seq_push(#{type => opt, hdr => none}, P);
seq_apply([<<"chain">>], P) -> seq_push(#{type => chain, hdr => none}, P);
seq_apply([<<"fx">>], #{sstack := Stack} = P) ->
    case Stack of
        [#{type := chain} | _] -> seq_add(fx, P);
        _ -> load_error('bad-directive', "fx is a line of a chain", [])
    end;
%% `length @<name> units <u>` (0.83); a line with `units` and no `@` is refused
%% below
seq_apply([<<"length">>, <<"@", Name/binary>> | Rest], P) ->
    U = case Rest of
            [<<"units">>, US] when Name =/= <<>> -> uint(US);
            _ -> error
        end,
    case is_integer(U) andalso U >= 1 andalso U =< 65535 of
        true -> seq_push(#{type => length, hdr => {ref, Name, U}}, P#{has_lenref => true});
        false -> load_error('bad-directive', "length @~s is not `length @<name> units <u>`, u from 1 to 65535",
                            [Name])
    end;
seq_apply([<<"length">>, LenS | Rest], P) ->
    Len = seq_len(LenS, 1, 64),
    {Unit, Plus, Whole, Min} = seq_length_opts(Rest, {undefined, undefined, false, undefined}),
    case {Whole, Unit, Min} of
        {true, bits, _} -> load_error('bad-directive', "length ... bits whole", []);
        {true, _, undefined} -> seq_add({lenwhole, Len, default(Plus, 0)}, late(no_whole, P));
        {true, _, _} -> load_error('bad-directive', "length ... whole takes no min (0.60)", []);
        {false, _, _} ->
            %% 0.60: m is at most the largest extent the field can state,
            %% 2^len - 1 - n; a line with no min is not checked here
            N = default(Plus, 0),
            M = default(Min, 0),
            case Min =:= undefined orelse M =< (1 bsl Len) - 1 - N of
                true -> ok;
                false -> load_error('bad-directive',
                                    "length ~p plus ~p min ~p: m is above the largest extent the field can state",
                                    [Len, N, M])
            end,
            seq_push(#{type => length, hdr => {Len, default(Unit, bytes), N, M}}, P)
    end;
seq_apply([<<"group">>, List, <<"size">> | SizeToks], P) ->
    Mode = case SizeToks of
               [] -> {size, unc};
               [LbS, UbS] ->
                   case {uper_count(LbS), uper_count(UbS)} of
                       {Lb, Ub} when is_integer(Lb), is_integer(Ub), 0 =< Lb, Lb =< Ub, Ub < 65536 ->
                           {size, Lb, Ub};
                       _ -> load_error('bad-directive', "group ~s size ~s ~s: not 0 <= lb <= ub < 65536",
                                       [List, LbS, UbS])
                   end;
               _ -> load_error('bad-directive', "group ~s size takes no bounds or <lb> <ub>", [List])
           end,
    seq_push(#{type => group, hdr => {List, Mode}}, late({need_uper, "group ... size"}, P));
seq_apply([<<"group">>, List | ModeToks], P) ->
    Mode = case ModeToks of
               %% 0.21: a count named by an earlier `count` line
               [<<"count">>, <<"@", Name/binary>>] when Name =/= <<>> -> {countref, Name};
               [<<"count">>, <<"@">>] ->
                   load_error('bad-directive', "group ~s: count @ names no count", [List]);
               %% 0.31: one list counted by two count lines, which must agree
               [<<"count">>, <<"@", A/binary>>, <<"@", B/binary>>] when A =/= <<>>, B =/= <<>> ->
                   case A =:= B of
                       true -> load_error('bad-directive', "group ~s: count @~s @~s names one count twice",
                                          [List, A, B]);
                       false -> {countref2, A, B}
                   end;
               [<<"count">>, LenS] -> {count, seq_len(LenS, 1, 64)};
               [<<"while">>] -> while;
               [<<"more">>] -> more;
               [<<"fx">>] -> fx;
               [<<"rest">>] -> rest;
               [<<"last">>] -> last;
               _ -> load_error('bad-directive',
                               "group ~s is not `count <len>`, `count @<name>`, `while`, `more`, `fx`, `rest` or `last`",
                               [List])
           end,
    seq_push(#{type => group, hdr => {List, Mode}}, P);
seq_apply([<<"ext">>], P) ->
    seq_push(#{type => ext, hdr => none}, late({need_uper, "ext"}, P));
seq_apply([<<"choice">> | Args], P) ->
    {N, Ext} = case Args of
                   [NS] -> {uper_count(NS), false};
                   [NS, <<"ext">>] -> {uper_count(NS), true};
                   _ -> load_error('bad-directive', "choice is `choice <n> [ext]`", [])
               end,
    case is_integer(N) andalso N >= 1 andalso N =< 65536 of
        true -> ok;
        false -> load_error('bad-directive', "choice takes 1 to 65536 alternatives", [])
    end,
    seq_push(#{type => choice, hdr => {N, Ext}, alts => [], alt => none},
             late({need_uper, "choice"}, P));
seq_apply([<<"alt">>, IS], #{sstack := Stack} = P) ->
    case Stack of
        [#{type := choice, hdr := {N, _}} = F | Rest] ->
            I = uper_count(IS),
            case is_integer(I) andalso I >= 0 andalso I < N of
                true -> ok;
                false -> load_error('bad-directive', "alt ~s is not an index 0 to ~p", [IS, N - 1])
            end,
            #{alts := Alts} = F1 = seq_close_alt(F),
            case lists:keymember(I, 1, Alts) of
                true -> load_error('bad-directive', "alt ~p is given twice", [I]);
                false -> ok
            end,
            P#{sstack := [F1#{alt := I, lines := []} | Rest]};
        _ -> load_error('bad-directive', "alt ~s outside a choice", [IS])
    end;
%% `count <name> <len> [plus <n>]` (0.21): a count field named for a later
%% `group <list> count @<name>`
seq_apply([<<"count">> | Args], P) ->
    {Name, LenS, Plus} =
        case Args of
            [N, L] -> {N, L, 0};
            [N, L, <<"plus">>, NS] -> {N, L, count_plus(NS)};
            _ -> load_error('bad-directive', "count is `count <name> <len> [plus <n>]`", [])
        end,
    case binary:match(Name, [<<".">>, <<"!">>, <<"@">>]) of
        nomatch -> ok;
        _ -> load_error('bad-directive', "count name ~s holds . ! or @", [Name])
    end,
    seq_add({scount, Name, seq_len(LenS, 1, 64), Plus}, P);
%% `inner <format> [partial]` (0.34): the rest of the extent is one message of another
%% pack. It stands in the common lines, in a kind and inside `length`
%% blocks only, and not in a pack with `armor sixbit` or `encoding uper`;
%% every check is made after the file is read.
seq_apply([<<"inner">>, Format | Word], #{sstack := Stack} = P) ->
    Partial = case Word of
                  [] -> false;
                  [<<"partial">>] -> true;
                  [<<"run">>] -> run;                           % 0.92
                  _ -> load_error('bad-directive', "inner is `inner <format> [partial | run]`", [])
              end,
    case [T || #{type := T} <- Stack, T =/= length] of
        [] -> ok;
        [T | _] -> load_error('bad-directive', "inner ~s stands in a ~s block", [Format, T])
    end,
    %% the keys in reach are known when the file is read (inner_reach/2)
    seq_add({inner, Format, Partial, #{}}, late(inner_header, P));
%% `switch <key>` / `case <value>[,...]` / `else` / `end` (0.20)
seq_apply([<<"switch">> | Args], #{switch_n := N} = P) ->
    Key = case Args of
              [K] -> K;
              [] -> load_error('bad-directive', "switch names no key", []);
              _ -> load_error('bad-directive', "switch names one key, not ~p", [length(Args)])
          end,
    case lists:member(Key, scope_keys(P)) of
        true -> ok;
        false -> load_error('bad-directive',
                            "switch ~s: the key is not mapped by a field or also line before it in its scope",
                            [Key])
    end,
    seq_push(#{type => switch, hdr => {Key, N}, cases => [], phase => none, else_body => none},
             P#{switch_n := N + 1, has_switch := true});
seq_apply([<<"case">> | Args], #{sstack := Stack} = P) ->
    case Stack of
        [#{type := switch, phase := Phase, hdr := {Key, Ref}} = F | Rest] ->
            case Phase of
                in_else -> load_error('bad-directive', "switch ~s: a case after the else", [Key]);
                _ -> ok
            end,
            ValS = case Args of
                       [V] -> V;
                       [] -> load_error('bad-directive', "case lists no value", []);
                       _ -> load_error('bad-directive', "case: the values are one comma-separated list", [])
                   end,
            Vals = value_items(ValS, ["case ", ValS]),
            F1 = (switch_flush(F))#{phase := {'case', Vals}},
            vcheck({'case', Ref, Key, Vals}, P#{sstack := [F1 | Rest]});
        _ -> load_error('bad-directive', "case outside a switch", [])
    end;
seq_apply([<<"else">>], #{sstack := Stack} = P) ->
    case Stack of
        [#{type := switch, phase := none, hdr := {Key, _}} | _] ->
            load_error('bad-directive', "switch ~s: else before any case", [Key]);
        [#{type := switch, phase := in_else, hdr := {Key, _}} | _] ->
            load_error('bad-directive', "switch ~s has two else lines", [Key]);
        [#{type := switch} = F | Rest] ->
            P#{sstack := [(switch_flush(F))#{phase := in_else} | Rest]};
        _ -> load_error('bad-directive', "else outside a switch", [])
    end;
seq_apply([<<"end">>], #{sstack := Stack} = P) ->
    case Stack of
        [] -> load_error('bad-directive', "end with no open block", []);
        [Frame | Rest] -> seq_add(seq_close(Frame), P#{sstack := Rest})
    end;
seq_apply([<<"kind">>, Name] = Tokens, #{sstack := Stack} = P) ->
    case Stack of
        [] -> (apply_line(Tokens, P))#{has_kinds := true};
        [#{type := group, kind_names := Names} = F0 | Rest] ->
            case maps:is_key(Name, Names) of
                true -> load_error('duplicate-kind', "kind ~s is declared twice in a group", [Name]);
                false -> ok
            end,
            F = seq_close_kind(F0),
            %% a kind of a group body counts for "before the first kind"
            %% of `armor` (ruling 11 of 0.14)
            P#{body_kind_seen => true,
               sstack := [F#{cur := #{name => Name, requires => [], lines => [], defaults => []},
                             kind_names := Names#{Name => true}} | Rest]};
        _ -> load_error('bad-directive', "kind ~s inside a block", [Name])
    end;
seq_apply([<<"requires">> | Keys] = Tokens, #{sstack := Stack} = P) when Keys =/= [] ->
    case Stack of
        [] -> apply_line(Tokens, P);
        [#{type := group, cur := #{requires := R} = K} = F | Rest] ->
            {Terms, P1} = req_terms(Keys, P),
            P1#{sstack := [F#{cur := K#{requires := R ++ Terms}} | Rest]};
        _ -> load_error('bad-directive', "requires outside a kind", [])
    end;
seq_apply([<<"default">>, Key, Val] = Tokens, #{sstack := Stack} = P) ->
    %% a default belongs to the scope its block stands in: the nearest group
    %% body (its open kind), else the message
    %% (0.20) a default in a case or else belongs to that case
    {Inner, Outer} = lists:splitwith(fun(#{type := T}) -> T =/= group andalso T =/= switch end, Stack),
    case Outer of
        [] -> apply_line(Tokens, P);
        [#{cur := none, defaults := D} = F | Rest] ->
            P#{sstack := Inner ++ [F#{defaults := [{Key, Val} | D]} | Rest]};
        [#{cur := #{defaults := D} = K} = F | Rest] ->
            P#{sstack := Inner ++ [F#{cur := K#{defaults := [{Key, Val} | D]}} | Rest]}
    end;
seq_apply([Dir | Args], _P) ->
    case lists:member(Dir, known_directives()) of
        true -> load_error('bad-directive', "~s takes a different number of arguments than ~p",
                           [Dir, length(Args)]);
        false -> load_error('unknown-directive', "~s", [Dir])
    end.

%% A `when` line of a sequential pack; As is the key of `as <key>` (0.30)
%% or none.
seq_when(LenS, ValS, As, At, Opt, #{sstack := Stack} = P0) ->
    Len = seq_loc(LenS, 64),
    %% `at` stands on a `when` of a kind, not on a common `when` (0.33)
    Common = case Stack of
                 [] -> maps:get(cur, P0) =:= common;
                 [#{type := group, cur := none} | _] -> true;
                 _ -> false
             end,
    P = case At =/= none andalso Common of
            true -> at_error("when ~s ~s at: at on a common when", [LenS, ValS], P0);
            %% with the `as` syntax checks (ruling 3 of 0.52)
            false when Opt, Common ->
                late({bad, "when ~s ~s as ~s optional: optional on a common when", [LenS, ValS, As]}, P0);
            false -> P0
        end,
    %% a `when` stands among the common lines, or first in its kind
    First = fun(Ls) -> lists:all(fun(L) -> element(1, L) =:= swhen end, Ls) end,
    Ok = case Stack of
             [] -> maps:get(cur, P) =:= common orelse First(seq_lines(P));
             [#{type := group, cur := none} | _] -> true;
             [#{type := group} | _] -> First(seq_lines(P));
             _ -> false
         end,
    case Ok of
        true -> seq_add({swhen, Len, seq_when_value(ValS, Len), As, At, Opt}, P);
        false -> load_error('bad-directive',
                            "when ~s ~s stands after another line of its kind or inside a block",
                            [LenS, ValS])
    end.

%% An optional `-` then digits (leading zeros allowed) within signed 64 bits
%% (ruling 16 of 0.21).
count_plus(NS) ->
    {Neg, Digits} = minus(NS),
    case uint(Digits) of
        V when is_integer(V) ->
            N = sign(Neg, V),
            case N >= -(1 bsl 63) andalso N < (1 bsl 63) of
                true -> N;
                false -> load_error('bad-directive', "count plus ~s is outside signed 64 bits", [NS])
            end;
        error -> load_error('bad-directive', "count plus ~s is not an integer", [NS])
    end.

default(undefined, D) -> D;
default(V, _) -> V.

%% A bit length or count: an unsigned integer within Min .. Max. A positional
%% locator is not one.
seq_len(S, Min, Max) ->
    case uint(S) of
        N when is_integer(N), N >= Min, Max =:= infinity orelse N =< Max -> N;
        _ -> load_error('bad-directive', "~s is not a bit length a sequential pack allows", [S])
    end.

%% The locator of a `field`, `when` or `const` line of a sequential pack: a
%% bit length. A `<word>:<pos>:<len>` locator is bad-directive; text that is
%% not digits only, and a length of 0, are bad-locator (ruling 5a of 0.11).
seq_loc(S, _Max) when ?UPER_LOC(S) ->
    %% `when`, `const` and count fields take bit lengths only; a UPER
    %% locator there is refused after the file is read (rulings 10 and 26
    %% of 0.19)
    load_error('bad-directive', "the UPER locator ~s on a line that takes a bit length", [S]);
seq_loc(S, Max) ->
    case binary:match(S, <<":">>) of
        nomatch -> ok;
        _ -> line_error('bad-directive', "~s is a <word>:<pos>:<len> locator in a sequential pack", [S])
    end,
    case uint(S) of
        N when is_integer(N), N >= 1 ->
            case Max =:= infinity orelse N =< Max of
                true -> N;
                false -> load_error('bad-directive', "~s is more bits than this line allows", [S])
            end;
        _ -> line_error('bad-locator', "~s is not a bit length", [S])
    end.

seq_value(ValS, Len) ->
    case uint(ValS) of
        V when is_integer(V), V < (1 bsl Len) -> V;
        V when is_integer(V) ->
            load_error('bad-directive', "value ~s does not fit ~p bits", [ValS, Len]);
        error -> load_error('bad-directive', "value ~s is not an unsigned integer", [ValS])
    end.

%% `[!]<name>.<i>`
seq_cond(Tok) ->
    {Neg, Rest} = case Tok of
                      <<"!", R/binary>> -> {true, R};
                      _ -> {false, Tok}
                  end,
    case binary:split(Rest, <<".">>, [global]) of
        [Name, BitS] when Name =/= <<>> ->
            case uint(BitS) of
                Bit when is_integer(Bit), Bit >= 1 -> {Name, Bit, Neg};
                _ -> load_error('bad-directive', "if ~s names no presence bit", [Tok])
            end;
        _ -> load_error('bad-directive', "if ~s is not <name>.<i>", [Tok])
    end.

%% `[bytes|bits] [plus <n>] [whole] [min <m>]`, in any order, each at most
%% once (ruling 1 of 0.60); m is an unsigned decimal integer (0.11 ruling 2).
seq_length_opts([], Acc) -> Acc;
seq_length_opts([<<"bytes">> | R], {undefined, P, W, M}) -> seq_length_opts(R, {bytes, P, W, M});
seq_length_opts([<<"bits">> | R], {undefined, P, W, M}) -> seq_length_opts(R, {bits, P, W, M});
seq_length_opts([<<"whole">> | R], {U, P, false, M}) -> seq_length_opts(R, {U, P, true, M});
seq_length_opts([<<"plus">>, NS | R], {U, undefined, W, M}) ->
    N = case gt_num:int_text(NS) of
            {ok, I} -> I;
            error -> load_error('bad-directive', "length plus ~s is not integer text", [NS])
        end,
    seq_length_opts(R, {U, N, W, M});
seq_length_opts([<<"min">>, MS | R], {U, P, W, undefined}) ->
    M = case uint(MS) of
            I when is_integer(I) -> I;
            error -> load_error('bad-directive', "length min ~s is not an unsigned decimal integer", [MS])
        end,
    seq_length_opts(R, {U, P, W, M});
seq_length_opts([<<"min">>], _) ->
    load_error('bad-directive', "length: min with no <m>", []);
seq_length_opts([Tok | _], _) ->
    load_error('bad-directive', "length: ~s is not expected here", [Tok]).

seq_push(Frame, #{sstack := Stack} = P) ->
    no_line_before_alt(Stack),
    P#{sstack := [Frame#{lines => [], defaults => [], kinds => [], cur => none,
                         kind_names => #{}} | Stack]}.

%% A line between `choice` and its first `alt` is bad-directive (0.19).
no_line_before_alt([#{type := choice, alt := none} | _]) ->
    load_error('bad-directive', "a line stands between choice and its first alt", []);
no_line_before_alt(_) -> ok.

seq_close_alt(#{alt := none} = F) -> F;
seq_close_alt(#{alt := I, lines := Ls, alts := Alts} = F) ->
    F#{alts := [{I, lists:reverse(Ls)} | Alts], alt := none, lines := []}.

%% The lines read so far, latest first, of the body a line now goes to.
seq_lines(#{sstack := [#{type := group, cur := #{lines := Ls}} | _]}) -> Ls;
seq_lines(#{sstack := [#{lines := Ls} | _]}) -> Ls;
seq_lines(#{cur := common, common := C}) -> C;
seq_lines(#{cur := #{lines := Ls}}) -> Ls.

seq_set_lines(Ls, #{sstack := [#{type := group, cur := #{} = K} = F | Rest]} = P) ->
    P#{sstack := [F#{cur := K#{lines := Ls}} | Rest]};
seq_set_lines(Ls, #{sstack := [F | Rest]} = P) -> P#{sstack := [F#{lines := Ls} | Rest]};
seq_set_lines(Ls, #{cur := common} = P) -> P#{common := Ls};
seq_set_lines(Ls, #{cur := Cur} = P) -> P#{cur := Cur#{lines := Ls}}.

seq_add(Line, #{sstack := Stack} = P) ->
    no_line_before_alt(Stack),
    seq_set_lines([Line | seq_lines(P)], P).

seq_close_kind(#{cur := none} = F) -> F;
seq_close_kind(#{cur := #{lines := Ls, defaults := Ds} = K, kinds := Ks} = F) ->
    F#{cur := none,
       kinds := [K#{lines := lists:reverse(Ls), defaults := lists:reverse(Ds)} | Ks]}.

%% The line a closed block makes.
seq_close(#{type := 'if', hdr := Conds, lines := Ls}) -> {ifb, Conds, lists:reverse(Ls)};
seq_close(#{type := opt, lines := Ls}) -> {opt, lists:reverse(Ls)};
seq_close(#{type := ext, lines := Ls}) ->
    Lines = lists:reverse(Ls),
    %% a presence line of an ext block is its first line (ruling 15 of 0.19)
    case [L || L <- tl_or_empty(Lines), element(1, L) =:= presence] of
        [] -> {uext, Lines};
        _ -> load_error('bad-directive', "a presence line of an ext block is not its first line", [])
    end;
seq_close(#{type := choice, hdr := {N, Ext}} = F0) ->
    case seq_close_alt(F0) of
        #{alts := []} -> load_error('bad-directive', "choice has no alt line", []);
        #{alts := Alts} -> {uchoice, N, Ext, lists:reverse(Alts)}
    end;
seq_close(#{type := length, hdr := {ref, Name, U}, lines := Ls}) ->
    {lenref, Name, U, lists:reverse(Ls)};
seq_close(#{type := length, hdr := {Len, Unit, Plus, Min}, lines := Ls}) ->
    {len, Len, Unit, Plus, Min, lists:reverse(Ls)};
seq_close(#{type := chain, lines := Ls}) ->
    EndsFx = case Ls of [fx | _] -> true; _ -> false end,
    [First | Rest] = seq_parts(lists:reverse(Ls), [], []),
    %% the part after a closing fx line is empty and is not a part
    {chain, First, case EndsFx of true -> lists:droplast(Rest); false -> Rest end, EndsFx};
seq_close(#{type := switch, phase := none, hdr := {Key, _}}) ->
    load_error('bad-directive', "switch ~s has no case", [Key]);
seq_close(#{type := switch, hdr := {Key, Ref}} = F0) ->
    #{cases := Cs, else_body := Else} = switch_flush(F0),
    {switch, Key, Ref, lists:reverse(Cs), Else};
seq_close(#{type := group, hdr := {List, Mode}} = F0) ->
    #{lines := Ls, defaults := Ds, kinds := Ks} = seq_close_kind(F0),
    Common = lists:reverse(Ls),
    case Ks =:= [] andalso lists:any(fun(L) -> element(1, L) =:= swhen end, Common) of
        true -> load_error('bad-directive', "when in the body of group ~s, which has no kind", [List]);
        false -> ok
    end,
    {sgroup, List, Mode,
     #{lines => Common, defaults => lists:reverse(Ds), kinds => lists:reverse(Ks)}}.

tl_or_empty([]) -> [];
tl_or_empty([_ | T]) -> T.

%% The lines and defaults read for the open case or else, put in its place.
switch_flush(#{phase := none} = F) -> F;
switch_flush(#{phase := Phase, lines := Ls, defaults := Ds, cases := Cs} = F) ->
    Body = #{lines => lists:reverse(Ls), defaults => lists:reverse(Ds)},
    F1 = F#{lines := [], defaults := []},
    case Phase of
        {'case', Vals} -> F1#{cases := [Body#{vals => Vals} | Cs]};
        in_else -> F1#{else_body := Body#{vals => []}}
    end.

%% The keys mapped so far in the scope of the line being read (a `switch`
%% key must be one): the message's common lines and the open kind's, or,
%% inside a group body, the body's common lines and its open item kind's; at
%% any block depth, the cases of earlier switches and the earlier cases of
%% an open switch included. A group body is another scope.
scope_keys(#{sstack := Stack} = P) ->
    {Inner, Outer} = lists:splitwith(fun(#{type := T}) -> T =/= group end, Stack),
    Base = case Outer of
               [] ->
                   maps:get(common, P) ++ case maps:get(cur, P) of
                                              common -> [];
                                              #{lines := KLs} -> KLs
                                          end;
               [#{lines := GLs, cur := GCur} | _] ->
                   GLs ++ case GCur of
                              none -> [];
                              #{lines := KLs} -> KLs
                          end
           end,
    %% a `when ... as` key counts as mapped from its line on: the start of
    %% its kind, or its place among the common lines (ruling 2 of 0.30)
    as_keys(Base) ++ deep_keys(Base) ++
        lists:append([deep_keys(Ls) ++
                          case F of
                              #{type := switch, cases := Cs} ->
                                  deep_keys(lists:append([maps:get(lines, C) || C <- Cs]));
                              %% the earlier alts of an open choice (0.19), as
                              %% the earlier cases of an open switch
                              #{type := choice, alts := Alts} ->
                                  deep_keys(lists:append([B || {_, B} <- Alts]));
                              _ -> []
                          end || #{lines := Ls} = F <- Inner]).

%% The keys the `when ... as` lines among Lines bind (0.30), in line order.
as_keys(Lines) -> [K || {swhen, _, _, K, _, _} <- Lines, K =/= none].

deep_keys(Lines) ->
    lists:append([case L of
                      {sfield, Keys, _, _, _, _, _, _, _, _SExt} -> [K || {K, _} <- Keys];
                      {sgroup, _, _, _} -> [];
                      _ when is_tuple(L) -> deep_keys(lists:append(seq_bodies(L)));
                      _ -> []
                  end || L <- Lines]).

seq_parts([], Cur, Acc) -> lists:reverse([lists:reverse(Cur) | Acc]);
seq_parts([fx | Rest], Cur, Acc) -> seq_parts(Rest, [], [lists:reverse(Cur) | Acc]);
seq_parts([L | Rest], Cur, Acc) -> seq_parts(Rest, [L | Cur], Acc).

%% ---- look-ahead windows fixed in their kind (0.33) ----
%% The window of a `when ... at <offset>` of Len bits ends at Offset + Len
%% from the kind start. Walking the kind's lines from its first, skipping
%% `when ... at` lines (`also`, `requires` and `default` are no lines here),
%% every line up to the one where the sum of lengths reaches the window's
%% end must be a plain `when`, `const`, `pad` or a `field` of a bit length.
%% -> [{Fmt, Args}], message kinds first, then the item kinds of every group.
window_errors(Common, Kinds) ->
    [{"when ... at ~p: the look-ahead window of ~p bits is not fixed in kind ~s",
      [Off, Len, maps:get(name, K)]}
     || #{lines := Ls} = K <- Kinds, {swhen, Len, _, _, Off, _} <- Ls, Off =/= none,
        not window_fixed(Ls, Off + Len, 0)]
        ++ lists:append(
             [window_errors(GLs, GKs)
              || {sgroup, _, _, #{lines := GLs, kinds := GKs}}
                     <- seq_group_lines(lists:append([Common | [maps:get(lines, K) || K <- Kinds]]))]).

window_fixed(_Lines, End, Sum) when Sum >= End -> true;
window_fixed([], _End, _Sum) -> false;
window_fixed([{swhen, _, _, _, Off, _} | Rest], End, Sum) when Off =/= none -> window_fixed(Rest, End, Sum);
window_fixed([L | Rest], End, Sum) ->
    case L of
        {swhen, Len, _, _, none, _} -> window_fixed(Rest, End, Sum + Len);
        {sconst, Len, _} -> window_fixed(Rest, End, Sum + Len);
        {pad, Len} -> window_fixed(Rest, End, Sum + Len);
        {sfield, _, Len, _, _, _, _, _, _, _SExt} when is_integer(Len) -> window_fixed(Rest, End, Sum + Len);
        _ -> false
    end.

%% ---- the bans on a `when ... as` key (0.30, rulings 9, 21 and 33) ----
%% In one reading path (the common lines with one kind's, of the message or
%% of a group body) a key is bound by at most one `as` line, and a key an
%% `as` line binds is mapped by no `field` or `also` line, in any block of
%% that scope. A group body is a scope of its own.
as_bans(Common, Kinds) ->
    Paths = case Kinds of
                [] -> [Common];
                _ -> [Common ++ maps:get(lines, K) || K <- Kinds]
            end,
    lists:foreach(
      fun(Path) ->
              As = as_keys(Path),
              lists:foldl(fun(K, Seen) ->
                                  case maps:is_key(K, Seen) of
                                      true -> load_error('bad-directive',
                                                         "two when ... as lines of one reading path bind ~s", [K]);
                                      false -> Seen#{K => true}
                                  end
                          end, #{}, As),
              Mapped = deep_keys(Path),
              case [K || K <- As, lists:member(K, Mapped)] of
                  [] -> ok;
                  [K | _] -> load_error('bad-directive',
                                        "~s is bound by when ... as and mapped by a field or also line of one reading path",
                                        [K])
              end
      end, Paths),
    lists:foreach(
      fun({sgroup, _, _, #{lines := Ls, kinds := Ks}}) -> as_bans(Ls, Ks) end,
      lists:append([seq_group_lines(Ls) || Ls <- [Common | [maps:get(lines, K) || K <- Kinds]]])).

%% ---- presence names ----
%% A name is visible from its `presence` line to the end of the enclosing
%% block; a nested block may declare it again. The common lines and the lines
%% of a kind are one block.
seq_resolve(#{common := Common, kinds := Kinds, has_kinds := HasKinds} = P) ->
    case not HasKinds andalso lists:any(fun(L) -> element(1, L) =:= swhen end, Common) of
        true -> load_error('bad-directive', "when in a pack with no kind line", []);
        false -> ok
    end,
    {Common1, Kinds1, St} = seq_res_scope(Common, Kinds, #{}, {0, #{}, #{}, {[], #{}}}),
    seq_check_lists(Common1, Kinds1),
    seq_check_counts(Common1, Kinds1),
    rest_scope(Common1, Kinds1, false, top),
    inner_paths(Common1, Kinds1),
    {Common2, Kinds2} = inner_reach(Common1, Kinds1),
    case maps:get(framing, P) of
        self -> framing_rests(Common1, Kinds1);
        none -> ok
    end,
    P#{common := Common2, kinds := Kinds2, presence_named => element(2, St),
       presence_static => element(3, St),
       has_run => lists:any(fun({_, Mode}) -> Mode =:= run end,
                            inner_modes(Common1 ++ lists:append([maps:get(lines, K) || K <- Kinds1]))),
       inner_formats => lists:usort(inner_lines(Common1 ++ lists:append([maps:get(lines, K) || K <- Kinds1])))}.

%% ---- `inner` lines (0.34) ----
%% The formats of the `inner` lines of a scope, `length` blocks included
%% (the only blocks an `inner` line may stand in).
inner_lines(Lines) -> [F || {F, _Mode} <- inner_modes(Lines)].

%% -> [{Format, false | true | run}]: a plain line, one with `partial`, one
%% with `run` (0.92)
inner_modes(Lines) ->
    lists:append([case L of
                      {inner, F, Mode, _} -> [{F, Mode}];
                      {len, _, _, _, _, Body} -> inner_modes(Body);
                      {lenref, _, _, Body} -> inner_modes(Body);
                      _ -> []
                  end || L <- Lines]).

%% ---- `rest` groups of a pack with `framing self` (ruling 16 of 0.92) ----
%% A `rest` group whose extent is the message stands after a `length ... whole`
%% read whenever it is: in the common lines or its kind, outside every block,
%% or in a block that holds both. Items are judged by the group they stand in;
%% a `length` block is another extent.
framing_rests(Common, Kinds) ->
    W = framing_walk(Common, false),
    lists:foreach(fun(#{lines := Ls}) -> framing_walk(Ls, W) end, Kinds).

%% Whole: a whole length was read before, on this path and level -> the same
%% after Lines
framing_walk(Lines, Whole) ->
    lists:foldl(
      fun({lenwhole, _, _}, _W) -> true;
         ({sgroup, List, rest, _}, false) ->
              load_error('bad-directive',
                         "framing self: group ~s rest runs to the end of the message with no length ... whole before it",
                         [List]);
         ({sgroup, _, _, _}, W) -> W;
         ({len, _, _, _, _, _}, W) -> W;
         ({lenref, _, _, _}, W) -> W;
         %% the parts of a chain are one block
         ({chain, First, Parts, _}, W) -> framing_walk(lists:append([First | Parts]), W), W;
         (L, W) ->
              lists:foreach(fun(B) -> framing_walk(B, W) end, seq_bodies(L)),
              W
      end, Whole, Lines).

%% Every `inner` line with the keys the lines in its reach map, as entries of
%% model_keys (ruling 20 of 0.52): for a line in a kind the common lines and
%% that kind's, for one in the common lines the common lines and every kind's.
inner_reach(Common, Kinds) ->
    %% under `with` what the lines' `with` options name (ruling 9 of 0.92)
    Reach = fun(Lines) ->
                    (maps:from_list([{K, true} || K <- key_names(Lines, <<>>), is_binary(K)]))
                        #{with => with_names(Lines, <<>>)}
            end,
    Set = fun Set(Lines, Keys) ->
                  [case L of
                       {inner, F, Partial, _} -> {inner, F, Partial, Keys};
                       {len, Len, Unit, Plus, Min, Body} -> {len, Len, Unit, Plus, Min, Set(Body, Keys)};
                       {lenref, Id, U, Body} -> {lenref, Id, U, Set(Body, Keys)};
                       _ -> L
                   end || L <- Lines]
          end,
    Reached = fun(Lines, InReach) ->
                      case inner_lines(Lines) of
                          [] -> Lines;
                          _ -> Set(Lines, Reach(InReach))
                      end
              end,
    {Reached(Common, Common ++ lists:append([maps:get(lines, K) || K <- Kinds])),
     [K#{lines := Reached(Ls, Common ++ Ls)} || #{lines := Ls} = K <- Kinds]}.

%% The entries of model_keys a `with` of the lines names: a key, or a list.
with_names(Lines, Prefix) ->
    lists:append([case L of
                      {sfield, _, _, _, _, _, _, _, With, _} when With =/= none ->
                          [<<Prefix/binary, With/binary>>, <<Prefix/binary, With/binary, "[]">>];
                      {sgroup, List, _, #{lines := Ls, kinds := Ks}} ->
                          with_names(Ls ++ lists:append([maps:get(lines, K) || K <- Ks]),
                                     <<Prefix/binary, List/binary, "[].">>);
                      _ -> with_names(lists:append(seq_bodies(L)), Prefix)
                  end || L <- Lines]).

%% At most one `inner` line on any reading path (ruling 33 of 0.21 as 0.34
%% applies it): the common lines with each kind's.
inner_paths(Common, Kinds) ->
    N = length(inner_lines(Common)),
    Paths = [N | [N + length(inner_lines(maps:get(lines, K))) || K <- Kinds]],
    case lists:max(Paths) > 1 of
        true -> load_error('bad-directive', "two inner lines lie on one reading path", []);
        false -> ok
    end.

%% ---- a list in two groups (rulings 23 and 33 of 0.8) ----
%% Within one scope (the common lines with one kind's, of the message or of
%% a group body) two groups may map one list only when each sits in an `if`
%% or `opt` block and neither block encloses the other. The block of a group
%% is the nearest `if` or `opt` around it inside the scope, held here as the
%% path of such blocks down to it; each `alt` of a choice is one too (0.19);
%% `length`, `chain` and `ext` are not such blocks.
%% A block encloses itself.
seq_check_lists(Common, Kinds) ->
    Scopes = case Kinds of
                 [] -> [Common];
                 _ -> [Common ++ maps:get(lines, K) || K <- Kinds]
             end,
    lists:foreach(
      fun(Lines) ->
              lists:foldl(
                fun({List, Block}, Seen) ->
                        Before = maps:get(List, Seen, []),
                        case Before =/= [] andalso
                            lists:any(fun(B) ->
                                              lists:prefix(B, Block) orelse
                                                  lists:prefix(Block, B)
                                      end, Before) of
                            true ->
                                load_error('bad-directive',
                                           "list ~s is mapped by two groups of one scope whose if or opt blocks are not apart",
                                           [List]);
                            false -> Seen#{List => [Block | Before]}
                        end
                end, #{}, seq_groups(Lines, []))
      end, Scopes),
    lists:foreach(
      fun({sgroup, _, _, #{lines := Ls, kinds := Ks}}) -> seq_check_lists(Ls, Ks) end,
      lists:append([seq_group_lines(Ls)
                    || Ls <- [Common | [maps:get(lines, K) || K <- Kinds]]])).

%% The groups of a scope, each with the block it sits in -> [{List, Block}].
seq_groups(Lines, Block) ->
    lists:append(
      [case L of
           {sgroup, List, _, _} -> [{List, Block}];
           {ifb, _, Body} -> seq_groups(Body, Block ++ [make_ref()]);
           {opt, Body} -> seq_groups(Body, Block ++ [make_ref()]);
           %% each alt of a choice is a block of its own (ruling 20 of 0.19)
           {uchoice, _, _, Alts} ->
               lists:append([seq_groups(B, Block ++ [make_ref()]) || {_, B} <- Alts]);
           %% two cases are different blocks (ruling 10 of 0.20)
           {switch, _, _, Cases, Else} ->
               lists:append([seq_groups(maps:get(lines, C), Block ++ [make_ref()])
                             || C <- switch_bodies(Cases, Else)]);
           _ -> seq_groups(lists:append(seq_bodies(L)), Block)
       end || L <- Lines, is_tuple(L)]).

%% The `group` lines of a scope, at any depth of its blocks.
seq_group_lines(Lines) ->
    lists:append(
      [case L of
           {sgroup, _, _, _} -> [L];
           _ -> seq_group_lines(lists:append(seq_bodies(L)))
       end || L <- Lines, is_tuple(L)]).

%% Common lines, then each kind from where the common lines ended.
seq_res_scope(Common, Kinds, Env, St0) ->
    {Common1, Env1, Decl1, St1} = seq_res(Common, Env, #{}, St0, []),
    {Kinds1, St2} =
        lists:mapfoldl(
          fun(#{lines := Ls} = K, St) ->
                  {Ls1, _, _, StK} = seq_res(Ls, Env1, Decl1, St, []),
                  {K#{lines := Ls1}, StK}
          end, St1, Kinds),
    {Common1, Kinds1, St2}.

%% The id of the count a `count @<name>` of a group names, visible at the
%% group line (rulings 9 and 12 of 0.21).
count_id(List, Name, Env) ->
    case maps:find(Name, Env) of
        {ok, {count, Id}} -> Id;
        {ok, outside} ->
            load_error('bad-directive',
                       "group ~s: count ~s stands outside the group body (ruling 9 of 0.21)",
                       [List, Name]);
        {ok, _} -> load_error('bad-directive', "group ~s: ~s is a presence, not a count",
                              [List, Name]);
        error -> load_error('bad-directive', "group ~s: no count ~s is visible here",
                            [List, Name])
    end.

%% seq_res(Lines, Visible, DeclaredInThisBlock, {NextId, Named}, Acc)
seq_res([], Env, Decl, St, Acc) -> {lists:reverse(Acc), Env, Decl, St};
%% St = {NextId, Named, Static, CaseAcc}: Named the bits every `if` names,
%% Static those named by an `if` in no case; inside a case CaseAcc collects
%% the {Id, Bit} its own `if` lines name (ruling 21 of 0.20), else `top`.
seq_res([{scount, Name, Len, Plus} | Rest], Env, Decl, St, Acc) ->
    case maps:is_key(Name, Decl) of
        true -> load_error('bad-directive', "~s is declared twice in one block", [Name]);
        false -> ok
    end,
    Id = make_ref(),
    seq_res(Rest, Env#{Name => {count, Id}}, Decl#{Name => true}, St, [{scount, Id, Len, Plus} | Acc]);
seq_res([{presence, Name, Size} | Rest], Env, Decl, {Next, Named, Static, {CStack, _} = CA}, Acc) ->
    case maps:is_key(Name, Decl) of
        true -> load_error('bad-directive', "presence ~s is declared twice in one block", [Name]);
        false -> ok
    end,
    seq_res(Rest, Env#{Name => {Next, Size, CStack}}, Decl#{Name => true},
            {Next + 1, Named#{Next => []}, Static#{Next => []}, CA}, [{presence, Next, Size} | Acc]);
seq_res([{switch, Key, Ref, Cases, Else} | Rest], Env, Decl, St, Acc) ->
    {Cases1, St1} = lists:mapfoldl(fun(C, S) -> case_res(C, Env, S) end, St, Cases),
    {Else1, St2} = case Else of
                       none -> {none, St1};
                       _ -> case_res(Else, Env, St1)
                   end,
    seq_res(Rest, Env, Decl, St2, [{switch, Key, Ref, Cases1, Else1} | Acc]);
seq_res([{ifb, Conds, Body} | Rest], Env, Decl, {Next, Named0, Static0, CA0}, Acc) ->
    {Conds1, Named1} =
        lists:mapfoldl(
          fun({Name, Bit, Neg}, Named) ->
                  case maps:find(Name, Env) of
                      error ->
                          load_error('bad-directive', "if names presence ~s, which is not visible here", [Name]);
                      {ok, C} when element(1, C) =:= count; C =:= outside ->
                          load_error('bad-directive', "if names ~s, which is a count", [Name]);
                      {ok, {_, Size, _}} when is_integer(Size), Bit > Size ->
                          load_error('bad-directive', "if names bit ~p of presence ~s, which has ~p bits",
                                     [Bit, Name, Size]);
                      {ok, {Id, _, _}} ->
                          {{Id, Bit, Neg}, maps:update_with(Id, fun(Bs) -> ordsets:add_element(Bit, Bs) end, Named)}
                  end
          end, Named0, Conds),
    %% the `if` counts when the innermost case that holds it and not the
    %% presence is read; with no such case it always counts (ruling 30)
    {CStack, CNamed0} = CA0,
    {Static1, CNamed1} =
        lists:foldl(
          fun({{Name, _, _}, {Id, Bit, _}}, {S, CN}) ->
                  {ok, {_, _, PStack}} = maps:find(Name, Env),
                  case [C || C <- CStack, not lists:member(C, PStack)] of
                      [] -> {maps:update_with(Id, fun(Bs) -> ordsets:add_element(Bit, Bs) end, S), CN};
                      [C | _] -> {S, maps:update_with(C, fun(L) -> [{Id, Bit} | L] end, [{Id, Bit}], CN)}
                  end
          end, {Static0, CNamed0}, lists:zip(Conds, Conds1)),
    CA1 = {CStack, CNamed1},
    {Body1, St1} = seq_res_block(Body, Env, {Next, Named1, Static1, CA1}),
    seq_res(Rest, Env, Decl, St1, [{ifb, Conds1, Body1} | Acc]);
seq_res([{opt, Body} | Rest], Env, Decl, St, Acc) ->
    {Body1, St1} = seq_res_block(Body, Env, St),
    seq_res(Rest, Env, Decl, St1, [{opt, Body1} | Acc]);
seq_res([{uext, Body} | Rest], Env, Decl, St, Acc) ->
    {Body1, St1} = seq_res_block(Body, Env, St),
    seq_res(Rest, Env, Decl, St1, [{uext, Body1} | Acc]);
seq_res([{uchoice, N, Ext, Alts} | Rest], Env, Decl, St, Acc) ->
    {Alts1, St1} = lists:mapfoldl(fun({I, Body}, S) ->
                                          {Body1, S1} = seq_res_block(Body, Env, S),
                                          {{I, Body1}, S1}
                                  end, St, Alts),
    seq_res(Rest, Env, Decl, St1, [{uchoice, N, Ext, Alts1} | Acc]);
seq_res([{len, Len, Unit, Plus, Min, Body} | Rest], Env, Decl, St, Acc) ->
    {Body1, St1} = seq_res_block(Body, Env, St),
    seq_res(Rest, Env, Decl, St1, [{len, Len, Unit, Plus, Min, Body1} | Acc]);
%% a `length @` names a count as a group does (ruling 1 of 0.83)
seq_res([{lenref, Name, U, Body} | Rest], Env, Decl, St, Acc) ->
    Id = count_id("length", Name, Env),
    {Body1, St1} = seq_res_block(Body, Env, St),
    seq_res(Rest, Env, Decl, St1, [{lenref, Id, U, Body1} | Acc]);
seq_res([{chain, First, Parts, EndsFx} | Rest], Env, Decl, St, Acc) ->
    %% the parts of a chain are one block
    {[First1 | Parts1], {_, _, St1}} =
        lists:mapfoldl(
          fun(Part, {E, D, S}) ->
                  {Part1, E1, D1, S1} = seq_res(Part, E, D, S, []),
                  {Part1, {E1, D1, S1}}
          end, {Env, #{}, St}, [First | Parts]),
    seq_res(Rest, Env, Decl, St1, [{chain, First1, Parts1, EndsFx} | Acc]);
seq_res([{sgroup, List, Mode0, #{lines := Ls, kinds := Ks} = Body} | Rest], Env, Decl, St, Acc) ->
    Mode = case Mode0 of
               {countref, Name} -> {countref, count_id(List, Name, Env)};
               %% 0.31: both names resolve as 0.21's one name does
               {countref2, A, B} -> {countref2, count_id(List, A, Env), count_id(List, B, Env)};
               _ -> Mode0
           end,
    %% a count reference stays in the group body of its count (ruling 9)
    Inner = maps:map(fun(_, {count, _}) -> outside; (_, V) -> V end, Env),
    {Ls1, Ks1, St1} = seq_res_scope(Ls, Ks, Inner, St),
    seq_res(Rest, Env, Decl, St1, [{sgroup, List, Mode, Body#{lines := Ls1, kinds := Ks1}} | Acc]);
seq_res([L | Rest], Env, Decl, St, Acc) -> seq_res(Rest, Env, Decl, St, [L | Acc]).

%% Each case and else body is a block (ruling 8 of 0.20) and collects the
%% presence bits its own `if` lines name.
case_res(#{lines := Body} = C, Env, {N, Nm, Stt, {CStack, CNamed}}) ->
    Me = make_ref(),
    {Body1, _, _, {N1, Nm1, Stt1, {_, CNamed1}}} =
        seq_res(Body, Env, #{}, {N, Nm, Stt, {[Me | CStack], CNamed}}, []),
    {C#{lines := Body1, named => lists:usort(maps:get(Me, CNamed1, []))},
     {N1, Nm1, Stt1, {CStack, maps:remove(Me, CNamed1)}}}.

seq_res_block(Body, Env, St) ->
    {Body1, _, _, St1} = seq_res(Body, Env, #{}, St, []),
    {Body1, St1}.

%% ============================================================
%% ASN.1 unaligned PER locators (engine-spec Version 0.19)
%% ===================================================================
%% A UPER field is an sfield whose Len is {uper, Loc} (its With as any sfield):
%%   {int, Lb, Ub, Ext :: boolean()} | {semi, Lb} | unc
%%   {enum, N, Ext :: boolean()}
%%   {chars, Lb, Ub} | {chars, unc} | {octets, Lb, Ub} | {octets, unc}
%% Every refusal but a malformed locator is checked after the file is read.
uper_field(Key, LocS, TrS, OptToks, P0) ->
    %% the line checks of 5b of 0.11 in their order: the transform's name and
    %% parameters (step 7; an unknown name keeps unknown-transform), then the
    %% field options (step 9). A UPER locator has a `:`, so 5a raises no
    %% bad-locator for it; its form, like every other refusal of 0.19, is
    %% bad-directive after the file is read.
    {_Class, Tr} = transform(TrS),
    {Unlisted, {Via, Swap, Trim, Optional, Absent, With, SExt}} = field_opts(OptToks),
    {_, UnlistedChecks} = unlisted(Unlisted, Tr, TrS, Via),
    {Loc, LocChecks} = try {uper_loc(LocS), []}
                       catch error:{load_error, K, M} -> {{int, 0, 0, false}, [{raw, K, M}]}
                       end,
    Checks = LocChecks ++ UnlistedChecks ++
        [{bad, "optional is not a field option of a sequential pack", []} || Optional] ++
        [{need_uper, ["locator ", LocS]}] ++
        [{bad, "transform ~s is not one locator ~s takes", [TrS, LocS]}
         || not uper_transform_ok(Loc, Tr)] ++
        [{bad, "swap on the UPER locator ~s", [LocS]} || Swap] ++
        [{bad, "trim on the UPER locator ~s", [LocS]} || Trim] ++
        %% ruling 22 of 0.19: no raw value is stated for a UPER locator
        [{bad, "absent on the UPER locator ~s", [LocS]} || Absent =/= none] ++
        [{via, Via} || Via =/= none] ++
        ext_checks(bits, Tr, none, false, LocS, SExt),
    P1 = lists:foldl(fun late/2, P0, Checks),
    seq_add({sfield, [{Key, Via}], {uper, Loc}, Tr, LocS, false, false, none, With, SExt}, P1).

uper_transform_ok(Loc, Tr) ->
    case {Loc, Tr} of
        {{enum, _, _}, uint} -> true;
        {{enum, _, _}, _} -> false;
        {{chars, _, _}, ascii} -> true;
        {{chars, _}, ascii} -> true;
        {{octets, _, _}, T} -> T =:= hex orelse T =:= utf8;
        {{octets, _}, T} -> T =:= hex orelse T =:= utf8;
        {{chars, _, _}, _} -> false;
        {{chars, _}, _} -> false;
        {_, uint} -> true;
        {_, twos} -> true;
        {_, {uscale, _, _}} -> true;
        {_, {sscale, _, _}} -> true;
        _ -> false
    end.

-define(I64MIN, -9223372036854775808).
-define(I64MAX, 9223372036854775807).

uper_loc(S) ->
    Bad = fun() -> load_error('bad-directive', "~s is not a UPER locator", [S]) end,
    InI64 = fun(V) -> is_integer(V) andalso V >= ?I64MIN andalso V =< ?I64MAX end,
    Size = fun(LbS, UbS) ->
                   case {uper_num(LbS), uper_num(UbS)} of
                       {Lb, Ub} when is_integer(Lb), is_integer(Ub), 0 =< Lb, Lb =< Ub, Ub < 65536 ->
                           {Lb, Ub};
                       _ -> Bad()
                   end
           end,
    case binary:split(S, <<":">>, [global]) of
        [<<"int">>, <<>>, <<>>] -> unc;
        [<<"int">>, LbS, <<>>] ->
            Lb = uper_num(LbS),
            case InI64(Lb) of
                true -> {semi, Lb};
                false -> Bad()
            end;
        [<<"int">>, LbS, UbS | ExtT] when ExtT =:= []; ExtT =:= [<<"ext">>] ->
            Lb = uper_num(LbS),
            Ub = uper_num(UbS),
            case InI64(Lb) andalso InI64(Ub) andalso Lb =< Ub of
                true -> {int, Lb, Ub, ExtT =/= []};
                false -> Bad()
            end;
        [<<"enum">>, NS | ExtT] when ExtT =:= []; ExtT =:= [<<"ext">>] ->
            case uper_num(NS) of
                N when is_integer(N), N >= 1, N =< 65536 -> {enum, N, ExtT =/= []};
                _ -> Bad()
            end;
        [What, <<>>] when What =:= <<"chars">>; What =:= <<"octets">> ->
            {binary_to_atom(What), unc};
        [What, LbS, UbS] when What =:= <<"chars">>; What =:= <<"octets">> ->
            {Lb, Ub} = Size(LbS, UbS),
            {binary_to_atom(What), Lb, Ub};
        _ -> Bad()
    end.

%% An optional `-` and digits with no leading zero; `-0` is refused
%% (ruling 15 of 0.19) -> integer() | error.
uper_num(<<"0">>) -> 0;
uper_num(<<"-", R/binary>>) ->
    case uper_num(R) of
        N when is_integer(N), N > 0 -> -N;
        _ -> error
    end;
uper_num(<<C, _/binary>> = B) when C >= $1, C =< $9 ->
    case all_digits(B) of
        true -> binary_to_integer(B);
        false -> error
    end;
uper_num(_) -> error.

%% The number of a `choice`, `alt` or `group ... size` line: digits with no
%% leading zero, no sign (ruling 15 of 0.19).
uper_count(<<"-", _/binary>>) -> error;
uper_count(B) -> uper_num(B).

%% ===================================================================
%% six-bit armor (engine-spec Version 0.14)
%% ===================================================================
%% `armor <hex | sixbit>`: valid only on the bits wire, at most once, before
%% the first `kind`; `armor sixbit` needs `bit_order msb`. Every refusal is
%% bad-directive after the file is read (ruling 10 of 0.10).
armor_directive(V, #{armor_seen := Seen, cur := Cur, kind_names := Kinds} = P0) ->
    %% the wire is checked after the file is read, wherever the wire line
    %% stands (ruling 13 of 0.14)
    P1 = late({bits_only, "armor"}, P0),
    P2 = case Seen of
             true -> late({bad, "armor appears more than once", []}, P1);
             false -> P1
         end,
    P3 = case Cur =:= common andalso map_size(Kinds) =:= 0
             andalso not maps:get(body_kind_seen, P0, false) of
             true -> P2;
             false -> late({bad, "armor stands after the first kind", []}, P2)
         end,
    P = P3#{armor_seen := true},
    case V of
        <<"hex">> -> P#{armor := hex};
        <<"sixbit">> -> late(need_msb, P#{armor := sixbit});
        _ -> late({bad, "armor ~s is neither hex nor sixbit", [V]}, P)
    end.

%% `framing self` (ruling 16 of 0.92): in a `layout sequential` bits pack, at
%% most once, before the first `kind`; refusals after the file is read.
framing_directive(V, #{framing := Framing, cur := Cur, kind_names := Kinds, layout := Layout} = P) ->
    Bad = fun(true, Why) -> load_error('bad-directive', "framing: ~s", [Why]);
             (false, _) -> ok
          end,
    Bad(Layout =/= sequential orelse maps:get(wire, P) =/= bits,
        "valid only in a layout sequential bits pack"),
    Bad(V =/= <<"self">>, "the one argument is self"),
    Bad(Framing =/= none, "a second framing line"),
    %% a kind of the message; those of a group's items do not count
    Bad(Cur =/= common orelse map_size(Kinds) > 0, "it stands after the first kind"),
    late(framing_header, P#{framing := self}).

%% `encoding <none | uper>` (0.19): on the bits wire only, at most once,
%% before the first `kind`; refusals after the file is read.
encoding_directive(V, #{encoding_seen := Seen, cur := Cur, kind_names := Kinds} = P0) ->
    %% the wire is checked after the file is read, wherever the wire line
    %% stands (as for `armor`, ruling 13 of 0.14)
    P1 = late({bits_only, "encoding"}, P0),
    P2 = case Seen of
             true -> late({bad, "encoding appears more than once", []}, P1);
             false -> P1
         end,
    %% every `kind` line counts, one in a group body included (ruling 11 of 0.14)
    P3 = case Cur =:= common andalso map_size(Kinds) =:= 0
             andalso not maps:get(body_kind_seen, P0, false) of
             true -> P2;
             false -> late({bad, "encoding stands after the first kind", []}, P2)
         end,
    P = P3#{encoding_seen := true},
    case V of
        <<"none">> -> P;
        <<"uper">> -> late(uper_header, P#{encoding := uper});
        _ -> late({bad, "encoding ~s is neither none nor uper", [V]}, P)
    end.

%% ===================================================================
%% the `text` wire (engine-spec Version 0.10)
%% ===================================================================
%% `delimiter`, `start` and `checksum`: the value is checked as the line is
%% read; another wire, a second line and a line after the first `kind` are
%% refused after the file is read (rulings 2 and 10 of 0.10).
text_directive(Dir, V, #{text_seen := Seen, cur := Cur, kind_names := Kinds} = P0) ->
    %% the wire is checked after the file is read, wherever the wire line
    %% stands (ruling 10 of 0.10)
    P1 = late({text_only, Dir}, P0),
    P2 = case maps:is_key(Dir, Seen) of
             true -> late({bad, "~s appears more than once", [Dir]}, P1);
             false -> P1
         end,
    P3 = case Cur =:= common andalso map_size(Kinds) =:= 0 of
             true -> P2;
             false -> late({bad, "~s stands after the first kind", [Dir]}, P2)
         end,
    P = P3#{text_seen := Seen#{Dir => true}},
    case Dir of
        delimiter ->
            case V of
                <<"none">> -> P#{delimiter := none};
                <<C>> when C >= 16#21, C =< 16#7E, C =/= $" -> P#{delimiter := V};
                _ -> load_error('bad-directive',
                                "delimiter ~s is not one character from 0x21 to 0x7E other than \", nor none", [V])
            end;
        start ->
            case V =/= <<>> andalso lists:all(fun(C) -> C >= 16#21 andalso C =< 16#7E end,
                                              binary_to_list(V)) of
                true -> P#{start := V};
                false -> load_error('bad-directive',
                                    "start ~s is not one or more characters from 0x21 to 0x7E", [V])
            end;
        checksum ->
            case V of
                <<"none">> -> P#{checksum := none};
                <<"nmea">> -> P#{checksum := nmea};
                _ -> load_error('bad-directive', "checksum ~s is neither none nor nmea", [V])
            end
    end.

%% `<i>`, `<i>:<from>:<len>` (len from 1), `<i>+<j>` (i and j different).
text_loc(S) ->
    case binary:split(S, <<"+">>) of
        [A, B] ->
            case {uint(A), uint(B)} of
                {I, J} when is_integer(I), is_integer(J), I =/= J -> {pair, I, J};
                {I, I} when is_integer(I) ->
                    line_error('bad-directive', "pair ~s names one field twice", [S]);
                _ -> line_error('bad-directive', "text locator ~s is not <i>+<j>", [S])
            end;
        [_] ->
            case [uint(X) || X <- binary:split(S, <<":">>, [global])] of
                [I] when is_integer(I) -> {fld, I};
                [I, From, Len] when is_integer(I), is_integer(From), is_integer(Len), Len >= 1 ->
                    {col, I, From, Len};
                _ -> line_error('bad-directive',
                                "text locator ~s is not <i>, <i>:<from>:<len> or <i>+<j>", [S])
            end
    end.

no_pair({pair, _, _}, What, S) ->
    load_error('bad-directive', "~s takes a field or a column, not the pair ~s", [What, S]);
no_pair(_, _, _) -> ok.

%% A transform parameter: an unsigned integer from Min to Max.
tparam(T, Min, Max, S) ->
    case uint(T) of
        N when is_integer(N), N >= Min, N =< Max -> N;
        _ -> line_error('bad-directive', "transform ~s: parameter ~s is not from ~p to ~p",
                        [S, T, Min, Max])
    end.

%% After the file is read: the directives against one another and against
%% the locators, and the `when` and `const` values.
text_checks(#{delimiter := Delim, start := Start, checksum := Sum,
              common := Common, kinds := Kinds}) ->
    case Delim =/= none andalso binary:match(Start, Delim) =/= nomatch of
        true -> load_error('bad-directive', "start ~s holds the delimiter ~s", [Start, Delim]);
        false -> ok
    end,
    case {Delim, Sum} of
        {<<"*">>, nmea} -> load_error('bad-directive', "delimiter * with checksum nmea", []);
        _ -> ok
    end,
    All = all_lines(Common ++ lists:append([maps:get(lines, K) || K <- Kinds])),
    lists:foreach(
      fun({group, List, _, _, _, _}) when Delim =:= none ->
              load_error('bad-directive', "group ~s under delimiter none", [List]);
         ({group, _, _, _, _, _}) -> ok;
         (L) ->
              Loc = line_loc_of(L),
              case Delim =:= none andalso text_loc_indexes(Loc) =/= [0] of
                  true -> load_error('bad-directive', "a locator of a field other than 0 under delimiter none", []);
                  false -> ok
              end,
              case L of
                  {wh, _, present, _} -> ok;
                  {W, _, {text, V, _}, LocS} when W =:= wh; W =:= const ->
                      text_value_ok(V, Loc, Delim, Sum) orelse
                          load_error('bad-directive', "the value ~s at ~s cannot be written on this wire",
                                     [V, LocS]);
                  {const, _, {part, _, _, V}, LocS} ->
                      text_value_ok(V, Loc, Delim, Sum) orelse
                          load_error('bad-directive', "the value ~s at ~s cannot be written on this wire",
                                     [V, LocS]);
                  _ -> ok
              end
      end, All).

%% The lines of a scope and of its group bodies.
all_lines(Lines) ->
    lists:append([case L of
                      {group, _, _, _, #{lines := Ls}, _} -> [L | all_lines(Ls)];
                      _ -> [L]
                  end || L <- Lines]).

line_loc_of({field, _, Loc, _, _, _}) -> Loc;
line_loc_of({wh, Loc, _, _}) -> Loc;
line_loc_of({const, Loc, _, _}) -> Loc.

text_value_ok(V, Loc, Delim, Sum) ->
    Chars = binary_to_list(V),
    V =/= <<>>
        andalso lists:all(fun(C) -> C >= 16#20 andalso C =< 16#7E end, Chars)
        andalso (Delim =:= none orelse binary:match(V, Delim) =:= nomatch)
        andalso (Sum =/= nmea orelse binary:match(V, <<"*">>) =:= nomatch)
        andalso hd(Chars) =/= $\s andalso lists:last(Chars) =/= $\s
        andalso case Loc of
                    {col, _, _, Len} -> byte_size(V) =< Len;
                    _ -> true
                end.

%% A group is the last thing in its scope (common lines and one kind): one
%% group, and no field, when or const at its index or beyond.
text_scopes(#{common := Common, kinds := Kinds}) ->
    Scopes = case Kinds of
                 [] -> [Common];
                 _ -> [Common ++ maps:get(lines, K) || K <- Kinds]
             end,
    lists:foreach(
      fun(Lines) ->
              case [G || {group, _, _, _, _, _} = G <- Lines] of
                  [] -> ok;
                  [{group, List, Start, _, _, _}] ->
                      lists:foreach(
                        fun({group, _, _, _, _, _}) -> ok;
                           (L) ->
                                case lists:any(fun(I) -> I >= Start end,
                                               text_loc_indexes(line_loc_of(L))) of
                                    true -> load_error('bad-directive',
                                                       "a line of the scope lies at or beyond the index of group ~s",
                                                       [List]);
                                    false -> ok
                                end
                        end, Lines);
                  _ -> load_error('bad-directive', "a scope holds a second group", [])
              end
      end, Scopes).

%% ===================================================================
%% the `tlv` wire (engine-spec Version 0.13)
%% ===================================================================
%% A tlv pack also has tag_enc (ber_oid | 1 | 2 | 4), len_enc (ber | 1 | 2 |
%% 4), key (none | binary()) and sum16 (none | {sum16 | crc32, Tag}, 0.27). Its locators are
%% {[Tag], Size :: none | 1..8}; a `when` value is present | {uint, V}, a
%% `const` value {uint, V}.
%%
%% `tag`, `length`, `key` and `checksum`: another wire, a second line, a
%% line after the first `kind` and a value of another form are refused after
%% the file is read, before missing-distribution.
tlv_directive(Dir, Args, #{tlv_seen := Seen, cur := Cur, kind_names := Kinds} = P0) ->
    Text = lists:join(" ", [binary_to_list(A) || A <- Args]),
    %% the wire is checked after the file is read: tag, key and checksum may
    %% stand before the wire line (ruling 13 of 0.13)
    P1 = case Dir of
             tag -> late({tag_dir, Args}, P0);
             _ -> late({tlv_only, [atom_to_list(Dir), " ", Text]}, P0)
         end,
    P2 = case maps:is_key(Dir, Seen) of
             true -> late({bad, "~s appears more than once", [Dir]}, P1);
             false -> P1
         end,
    P3 = case Cur =:= common andalso map_size(Kinds) =:= 0 of
             true -> P2;
             false -> late({bad, "~s stands after the first kind", [Dir]}, P2)
         end,
    P = P3#{tlv_seen := Seen#{Dir => true}},
    case {Dir, tlv_value(Dir, Args)} of
        %% the value of a tag line is checked by the wire it stands on
        {tag, {ok, Field, V}} -> P#{Field := V, tag_args => Args};
        {tag, error} -> P#{tag_args => Args};
        {_, {ok, Field, V}} -> P#{Field := V};
        {_, error} -> late({bad, "~s ~s is not a form the tlv wire allows", [Dir, Text]}, P)
    end.

tlv_value(tag, [<<"ber-oid">>]) -> {ok, tag_enc, ber_oid};
tlv_value(tag, [N]) when N =:= <<"1">>; N =:= <<"2">>; N =:= <<"4">> ->
    {ok, tag_enc, binary_to_integer(N)};
tlv_value(length, [<<"ber">>]) -> {ok, len_enc, ber};
tlv_value(length, [N]) when N =:= <<"1">>; N =:= <<"2">>; N =:= <<"4">> ->
    {ok, len_enc, binary_to_integer(N)};
tlv_value(key, [H]) when byte_size(H) >= 2, byte_size(H) =< 128, byte_size(H) rem 2 =:= 0 ->
    case lists:all(fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end,
                   binary_to_list(H)) of
        true -> {ok, key, ?TLV(gt_hex:hex_to_bytes(H))};
        false -> error
    end;
tlv_value(checksum, [Alg, T]) when Alg =:= <<"sum16">>; Alg =:= <<"crc32">> ->
    case tag_text(T) of
        {ok, N} -> {ok, sum16, {binary_to_atom(Alg), N}};
        error -> error
    end;
tlv_value(_, _) -> error.

%% A tag: a decimal integer from 0 to 2^28-1 with no leading zero.
tag_text(<<$0, _, _/binary>>) -> error;
tag_text(S) ->
    case uint(S) of
        N when is_integer(N), N < 1 bsl 28 -> {ok, N};
        _ -> error
    end.

%% `<tag>[.<tag>...][:<n>]`, n one digit from 1 to 8 (ruling 6 of 0.13). The
%% tags are read here as digits; their form and range are checked after the
%% file is read (tlv_checks/1).
tlv_loc(S) ->
    {PathS, Size} =
        case binary:split(S, <<":">>, [global]) of
            [A] -> {A, none};
            [A, <<D>>] when D >= $1, D =< $8 -> {A, D - $0};
            _ -> load_error('bad-directive', "tlv locator ~s is not <path>[:<n>], n from 1 to 8", [S])
        end,
    Tags = [uint(T) || T <- binary:split(PathS, <<".">>, [global])],
    case lists:all(fun is_integer/1, Tags) of
        true -> {Tags, Size};
        false -> load_error('bad-directive', "tlv path ~s is not tags separated by .", [S])
    end.

%% The value transforms of the tlv wire.
tlv_transform(uint) -> true;
tlv_transform(twos) -> true;
tlv_transform(f32) -> true;
tlv_transform(f64) -> true;
tlv_transform({uscale, _, _}) -> true;
tlv_transform({sscale, _, _}) -> true;
tlv_transform(_) -> false.

%% A size against its transform -> ok | Why.
tlv_size_check(Tr, {_, Size}) ->
    Integer = lists:member(Tr, [uint, twos]) orelse
        (is_tuple(Tr) andalso lists:member(element(1, Tr), [uscale, sscale])),
    if
        Integer, Size =:= none -> "the transform needs a size :<n>";
        Integer -> ok;
        Tr =:= f32, Size =/= none, Size =/= 4 -> "f32 takes no size or :4";
        Tr =:= f64, Size =/= none, Size =/= 8 -> "f64 takes no size or :8";
        (Tr =:= utf8 orelse Tr =:= hex), Size =/= none -> "the transform takes no size";
        true -> ok
    end.

%% After the file is read: the form and range of every tag of a path and of
%% the checksum tag, and no field, when or const on the checksum tag.
tlv_checks(#{tag_enc := TagEnc, sum16 := Sum, common := Common, kinds := Kinds}) ->
    Limit = case TagEnc of
                ber_oid -> 1 bsl 28;
                N -> 1 bsl (8 * N)
            end,
    case Sum of
        {_, T} when T >= Limit ->
            load_error('bad-directive', "checksum tag ~p does not fit tag ~p", [T, TagEnc]);
        _ -> ok
    end,
    lists:foreach(
      fun(L) ->
              LocS = tlv_line_text(L),
              [PathS | _] = binary:split(LocS, <<":">>),
              lists:foreach(
                fun(TS) ->
                        case tag_text(TS) of
                            {ok, Tag} when Tag < Limit -> ok;
                            _ -> load_error('bad-directive',
                                            "tag ~s of ~s is not a decimal from 0 to ~p with no leading zero",
                                            [TS, LocS, Limit - 1])
                        end
                end, binary:split(PathS, <<".">>, [global])),
              {[First | _], _} = line_loc_of(L),
              case Sum of
                  {_, First} ->
                      load_error('bad-directive', "~s begins with the checksum tag ~p", [LocS, First]);
                  _ -> ok
              end
      end, Common ++ lists:append([maps:get(lines, K) || K <- Kinds])).

tlv_line_text({field, _, _, _, LocS, _}) -> LocS;
tlv_line_text({wh, _, _, LocS}) -> LocS;
tlv_line_text({const, _, _, LocS}) -> LocS.

%% Ruling 5 of 0.13: in one scope (the common lines with one kind's), no line
%% stands at a path under the path of another line.
tlv_scopes(#{common := Common, kinds := Kinds}) ->
    Scopes = case Kinds of
                 [] -> [Common];
                 _ -> [Common ++ maps:get(lines, K) || K <- Kinds]
             end,
    lists:foreach(
      fun(Lines) ->
              Paths = maps:from_list([{element(1, line_loc_of(L)), tlv_line_text(L)} || L <- Lines]),
              lists:foreach(
                fun(L) ->
                        {Path, _} = line_loc_of(L),
                        case [maps:get(Pre, Paths) || Pre <- prefixes(Path), maps:is_key(Pre, Paths)] of
                            [] -> ok;
                            [Pre | _] ->
                                load_error('bad-directive',
                                           "~s lies under ~s, which a line of the same scope reads as a value",
                                           [tlv_line_text(L), Pre])
                        end
                end, Lines)
      end, Scopes).
%% ---- count references (0.21, rulings 2, 9, 12, 15, 24, 25 and 33) ----
%% After seq_res every count line and `count @` reference holds the id of
%% the count it names. Each count must be referenced by exactly one group in
%% every reading path from its line to the end of its block; paths split
%% only at kinds and switch cases. A count among the common lines of a
%% scope with kinds reaches into every kind.
seq_check_counts(Common, Kinds) -> count_block(Common, Kinds).

count_block(Lines, Kinds) ->
    count_lines(Lines, Kinds),
    lists:foreach(fun(#{lines := Ls}) -> count_block(Ls, []) end, Kinds).

count_lines([], _Kinds) -> ok;
count_lines([L | Rest], Kinds) ->
    case L of
        {scount, Id, _, _} ->
            Paths = case Kinds of
                        [] -> count_refs(Id, Rest);
                        _ -> lists:usort(lists:append([count_add(count_refs(Id, Rest), count_refs(Id, Ls))
                                                       || #{lines := Ls} <- Kinds]))
                    end,
                    case Paths of
                        [1] -> ok;
                        _ -> load_error('bad-directive',
                                        "a count is not referenced by exactly one count @ group or length @ block in each reading path", [])
                    end;
        {sgroup, _, _, #{lines := Ls, kinds := Ks}} -> count_block(Ls, Ks);
        %% the parts of a chain are one block
        {chain, First, Parts, _} -> count_block(lists:append([First | Parts]), []);
        _ when is_tuple(L) -> lists:foreach(fun(B) -> count_block(B, []) end, seq_bodies(L));
        _ -> ok
    end,
    count_lines(Rest, Kinds).

%% The counts whose `length @` blocks stand in Lines, in any block of the scope,
%% every case and alternative included (ruling 9 of 0.83).
lenrefs(Lines) ->
    lists:append([case L of
                      {lenref, Id, _, Body} -> [Id | lenrefs(Body)];
                      _ -> lenrefs(lists:append(seq_bodies(L)))
                  end || L <- Lines]).

%% The numbers of references to count Id over the reading paths through
%% Lines, as an ordset of 0, 1 and 2 (2 standing for two or more).
count_refs(Id, Lines) -> lists:foldl(fun(L, S) -> count_add(S, count_refs1(Id, L)) end, [0], Lines).

count_refs1(Id, {sgroup, _, {countref, Id}, _}) -> [1];
count_refs1(Id, {sgroup, _, {countref2, A, B}, _}) when Id =:= A; Id =:= B -> [1];
count_refs1(_Id, {sgroup, _, _, _}) -> [0];
count_refs1(Id, {lenref, Id, _, Body}) -> count_add([1], count_refs(Id, Body));
count_refs1(Id, {switch, _, _, Cases, Else}) ->
    lists:usort(lists:append([count_refs(Id, maps:get(lines, C)) || C <- switch_bodies(Cases, Else)]));
count_refs1(Id, L) when is_tuple(L) -> count_refs(Id, lists:append(seq_bodies(L)));
count_refs1(_Id, _) -> [0].

count_add(A, B) -> lists:usort([min(X + Y, 2) || X <- A, Y <- B]).

%% ---- where a `rest` group may stand (0.21, rulings 10, 11, 26, 27, 32) ----
%% A `rest` group is the last wire line of its extent (the innermost
%% `length` block, else the message), in reading order: no wire line
%% follows the block holding it, up to the end of the extent, whatever case
%% is selected; the common lines of a scope are followed by every kind's.
%% Inside an item it stands within a `length` block of the item's body, or
%% last in an item of an outer `rest` group.
%% Ctx: top (directly in an extent), item (in a counted, while, more, fx or
%% last item, no length between), rest_item (in an item of a rest group).
rest_scope(Common, Kinds, After, Ctx) ->
    KindWire = lists:any(fun(#{lines := Ls}) -> wire_any(Ls) end, Kinds),
    rest_block(Common, After orelse KindWire, Ctx),
    lists:foreach(fun(#{lines := Ls}) -> rest_block(Ls, After, Ctx) end, Kinds).

rest_block([], _After, _Ctx) -> ok;
rest_block([L | Rest], After0, Ctx) ->
    After = After0 orelse wire_any(Rest),
    case L of
        {sgroup, List, rest, #{lines := Ls, kinds := Ks}} ->
            case Ctx of
                item -> load_error('bad-directive',
                                   "group ~s rest stands in an item outside a length block of the item (ruling 10 of 0.21)",
                                   [List]);
                _ -> ok
            end,
            case After of
                true -> load_error('bad-directive',
                                   "group ~s rest is not the last line of its extent (ruling 11 of 0.21)", [List]);
                false -> ok
            end,
            rest_scope(Ls, Ks, false, rest_item);
        {sgroup, _, _, #{lines := Ls, kinds := Ks}} -> rest_scope(Ls, Ks, true, item);
        %% an `inner` line is the last wire line of its extent as a `rest`
        %% group is (0.34)
        {inner, Format, _, _} when After ->
            load_error('bad-directive', "inner ~s is not the last line of its extent", [Format]);
        {len, _, _, _, _, Body} -> rest_block(Body, false, top);
        {lenref, _, _, Body} -> rest_block(Body, false, top);
        {chain, First, Parts, EndsFx} ->
            N = length(Parts),
            lists:foreach(fun({I, Part}) -> rest_block(Part, After orelse I < N orelse EndsFx, Ctx) end,
                          lists:zip(lists:seq(0, N), [First | Parts]));
        _ when is_tuple(L) -> lists:foreach(fun(B) -> rest_block(B, After, Ctx) end, seq_bodies(L));
        _ -> ok
    end,
    rest_block(Rest, After0, Ctx).

%% Does a line read or write bits (rulings 26 and 32)? An `if`, `switch` or
%% chain only when it holds a wire line (a chain's `fx` lines are).
wire_any(Lines) -> lists:any(fun wire_line/1, Lines).

wire_line({ifb, _, Body}) -> wire_any(Body);
wire_line({switch, _, _, Cases, Else}) ->
    lists:any(fun(C) -> wire_any(maps:get(lines, C)) end, switch_bodies(Cases, Else));
wire_line({chain, First, Parts, EndsFx}) -> Parts =/= [] orelse EndsFx orelse wire_any(First);
%% a choice reads bits when it has `ext`, more than one root alternative
%% (its index) or an alt that reads bits; an `ext` always does, its
%% extension bit (ruling 41)
wire_line({uchoice, N, IsExt, Alts}) ->
    IsExt orelse N > 1 orelse lists:any(fun({_, B}) -> wire_any(B) end, Alts);
wire_line(_) -> true.

%% ===================================================================
%% parts of a text token (Version 0.64)
%% ===================================================================
%% `part:<sep>:<n>` -> {part, Sep, N, Unlisted}; its parameters are a line
%% check (ruling 11).
part_transform(S) ->
    Bad = fun() -> line_error('bad-directive', "~s is not part:<sep>:<n>, n from 0 to 255", [S]) end,
    case S of
        <<"part:", Rest/binary>> ->
            {Sep, NS} = try gt_derive:sep_and_rest(Rest, S)
                        catch error:{load_error, _, _} -> Bad()
                        end,
            case uint(NS) of
                N when is_integer(N), N =< 255 ->
                    case integer_to_binary(N) of
                        NS -> {part, Sep, N, false};
                        _ -> Bad()
                    end;
                _ -> Bad()
            end;
        _ -> Bad()
    end.

%% The option `unlisted` on a transform -> {Tr, Checks}.
unlisted(false, Tr, _TrS, _Via) -> {Tr, []};
unlisted(true, {part, Sep, N, _}, TrS, Via) ->
    {{part, Sep, N, true}, [{bad, "unlisted on ~s without via", [TrS]} || Via =:= none]};
unlisted(true, Tr, TrS, _Via) -> {Tr, [{bad, "unlisted on ~s: valid only on part", [TrS]}]}.

%% Where a part line may stand: a whole text place of four wires.
part_place(Wire, Loc, LocS, PartS) ->
    Ok = case {Wire, Loc} of
             {text, {fld, _}} -> true;
             {geojson, {geom, _}} -> false;
             _ -> lists:member(Wire, [xml, json, geojson])
         end,
    case Ok of
        true -> ok;
        false -> load_error('bad-directive', "~s at ~s: not a place it is valid on", [PartS, LocS])
    end.

%% The part groups of every reading scope: the common lines with each kind,
%% or alone when there are no kinds (ruling 6), and every group body.
part_checks(#{common := Common, kinds := Kinds} = P) ->
    KLs = [maps:get(lines, K) || K <- Kinds],
    case any_part(Common) orelse lists:any(fun any_part/1, KLs) of
        false -> ok;
        true ->
            Scopes = case KLs of
                         [] -> [Common];
                         _ -> [Common ++ Ls || Ls <- KLs]
                     end,
            lists:foreach(fun(Ls) -> part_scope(Ls, P) end,
                          Scopes ++ lists:append([part_bodies(Ls) || Ls <- [Common | KLs]]))
    end.

any_part(Lines) ->
    lists:any(fun({field, _, _, {part, _, _, _}, _, _}) -> true;
                 ({const, _, {part, _, _, _}, _}) -> true;
                 ({group, _, _, _, #{lines := Ls}, _}) -> any_part(Ls);
                 (_) -> false
              end, Lines).

part_bodies(Lines) ->
    lists:append([[Ls | part_bodies(Ls)] || {group, _, _, _, #{lines := Ls}, _} <- Lines]).

part_scope(Lines, P) ->
    Locs = lists:usort([T || {field, _, _, {part, _, _, _}, T, _} <- Lines] ++
                           [T || {const, _, {part, _, _, _}, T} <- Lines]),
    lists:foreach(fun(LocT) -> part_group(LocT, [L || L <- Lines, part_loc(L) =:= LocT], P) end, Locs).

%% the locator of a line as text; an `element` line has a path
part_loc({field, _, _, _, T, _}) -> T;
part_loc({const, _, _, T}) -> T;
part_loc({wh, _, _, T}) -> T;
part_loc({group, _, _, _, _, T}) -> T;
part_loc(_) -> none.

part_group(LocT, Lines, #{wire := Wire, delimiter := Delim, checksum := Sum}) ->
    Bad = fun(true, Why) -> load_error('bad-directive', "the parts of ~s: ~s", [LocT, Why]);
             (false, _) -> ok
          end,
    Fields = [{S, N, K} || {field, K, _, {part, S, N, _}, _, _} <- Lines],
    Consts = [{S, N} || {const, _, {part, S, N, _}, _} <- Lines],
    %% a whole line takes none of the 0.56 options either (its ruling 15)
    Wholes = [K || {field, K, _, string, _, {none, false, false, Opt, none, none, Ext}} <- Lines,
                   Ext =:= #{},
                   Opt =:= false orelse Wire =:= text],
    Ns = [N || {_, N, _} <- Fields] ++ [N || {_, N} <- Consts],
    Seps = lists:usort([S || {S, _, _} <- Fields] ++ [S || {S, _} <- Consts]),
    Bad(length(Seps) > 1, "two separators"),
    Bad(length(Lines) > length(Ns) + length(Wholes), "another line on the locator"),
    Bad(length(Wholes) > 1, "a second whole line"),
    Bad(Fields =:= [], "no part field"),
    Bad([K || {_, _, K} <- Fields, lists:member(K, Wholes)] =/= [], "a whole line and a part line of one key"),
    Bad(length(lists:usort(Ns)) =/= length(Ns), "two lines for one part"),
    Bad(lists:max(Ns) =/= length(Ns) - 1, "a part below the highest that no line names"),
    [Sep] = Seps,
    Bad(Wire =:= text andalso Sep =:= Delim, "the separator is the delimiter"),
    Bad(Wire =:= text andalso Sum =:= nmea andalso Sep =:= <<"*">>, "the separator * under checksum nmea").

%% ===================================================================
%% character codes (Version 0.46)
%% ===================================================================
%% `charset <name> <characters> [<width>]`: every failure is checked after
%% the file (ruling 15).
charset_directive(Name, Chars, Width, #{cur := Cur, charsets := Sets} = P) ->
    Cs = binary_to_list(Chars),
    Ok = fun(true, _) -> ok;
            (false, Why) -> load_error('bad-directive', "charset ~s: ~s", [Name, Why])
         end,
    Ok(Cur =:= common, "it stands after the first kind"),
    Ok(Name =/= <<>> andalso lists:all(fun charset_name_char/1, binary_to_list(Name)),
       "the name is not A-Z, a-z, 0-9, _ and -"),
    Ok(Cs =/= [] andalso lists:all(fun(C) -> C >= 16#21 andalso C =< 16#7E end, Cs),
       "a character outside 0x21 to 0x7E, or none"),
    Ok(length(lists:usort(Cs)) =:= length(Cs), "a repeated character"),
    Ok(not lists:keymember(Name, 1, Sets), "a second charset of that name"),
    Size = length(Cs),
    P1 = lists:foldl(fun(W, Acc) -> late({charset_width, Name, Size, W}, Acc) end, P, Width),
    P1#{charsets := [{Name, Chars, Size, Width} | Sets]}.

charset_name_char(C) ->
    (C >= $A andalso C =< $Z) orelse (C >= $a andalso C =< $z) orelse
        (C >= $0 andalso C =< $9) orelse C =:= $_ orelse C =:= $-.

is_charcode({charcode, _, _}) -> true;
is_charcode(_) -> false.

%% The sets of a list, first position first -> [{Characters, Size, Width}].
charcode_sets(List, TrS, #{charsets := Sets, wire := Wire}) ->
    [case lists:keyfind(Name, 1, Sets) of
         {_, Chars, Size, [WidthS]} when Wire =:= bits ->
             case uint(WidthS) of
                 W when is_integer(W) -> {Chars, Size, W};
                 %% its charset line is refused too
                 _ -> load_error('bad-directive', "~s: the width of charset ~s", [TrS, Name])
             end;
         {_, Chars, Size, _} -> {Chars, Size, charset_width(Size, 1)};
         false -> load_error('bad-directive', "~s: no charset line declares the set '~s'", [TrS, Name])
     end || Name <- binary:split(List, <<",">>, [global])].

%% max(1, the least W with 2^W >= Size)
charset_width(Size, W) when 1 bsl W >= Size -> W;
charset_width(Size, W) -> charset_width(Size, W + 1).

%% The checks of a transform's list that need the whole file. Len: the bit
%% length of a `bits` field, else none.
charcode_check({charcode, Kind, List}, TrS, Len, #{wire := Wire, delimiter := Delim, checksum := Sum} = P) ->
    Sets = charcode_sets(List, TrS, P),
    Bad = fun(true, Why) -> load_error('bad-directive', "~s: ~s", [TrS, Why]);
             (false, _) -> ok
          end,
    Bad(length(Sets) > 16, "more than 16 positions"),
    Bad(Len =/= none andalso (Len > 64 orelse Len =/= lists:sum([W || {_, _, W} <- Sets])),
        "the bit length is not the sum of the widths, at most 64"),
    Bad(Kind =:= codenum andalso lists:foldl(fun({_, N, _}, A) -> A * N end, 1, Sets) > 1 bsl 63,
        "the product of the sizes is above 2^63"),
    Holds = fun(C) -> lists:any(fun({Cs, _, _}) -> binary:match(Cs, C) =/= nomatch end, Sets) end,
    Bad(Wire =:= text andalso Delim =/= none andalso Holds(Delim), "a set holds the delimiter"),
    Bad(Wire =:= text andalso Sum =:= nmea andalso Holds(<<"*">>), "a set holds * under checksum nmea").

%% Every transform of the pack's lines with its sets in place of their names
%% (a pack with none declares no charset).
charcode_lines(#{charsets := []} = P) -> P;
charcode_lines(#{common := Common, kinds := Kinds} = P) ->
    P#{common := charcode_term(Common, P), kinds := charcode_term(Kinds, P)}.

charcode_term({charcode, Kind, List}, P) when is_binary(List) ->
    {charcode, Kind, charcode_sets(List, List, P)};
charcode_term(T, P) when is_tuple(T) ->
    list_to_tuple([charcode_term(E, P) || E <- tuple_to_list(T)]);
charcode_term([H | T], P) -> [charcode_term(H, P) | charcode_term(T, P)];
charcode_term(M, P) when is_map(M) -> maps:map(fun(_, V) -> charcode_term(V, P) end, M);
charcode_term(X, _P) -> X.

%% ===================================================================
%% long and terminated fields (Version 0.22)
%% ===================================================================
%% `field <key> until:<code> chars:<set>` (0.22): characters up to a
%% terminator code; no `absent`, `swap`, `trim` or `stop`
until_field(Key, LocS, CodeS, TrS, OptToks0, P0) ->
    {Tr, TrChecks} = parse_transform(bits, TrS),
    {Stop, OptToks} = take_stop(OptToks0),
    {Unlisted, {Via, Swap, Trim, Optional, Absent, With, SExt}} = field_opts(OptToks),
    {_, UnlistedChecks} = unlisted(Unlisted, Tr, TrS, Via),
    Set = case Tr of
              {chars, S} -> S;
              _ -> load_error('bad-directive', "~s: until: takes chars:<set> only, not ~s", [LocS, TrS])
          end,
    Code = case uint(CodeS) of
               N when is_integer(N) -> N;
               error -> load_error('bad-directive', "~s: the terminator is not plain digits", [LocS])
           end,
    case Code < (1 bsl chars_width(Set)) of
        true -> ok;
        false -> load_error('bad-directive', "~s: the terminator does not fit the set's width", [LocS])
    end,
    [load_error('bad-directive', "~s with ~s", [LocS, What])
     || {What, true} <- [{"stop", Stop =/= none}, {"absent", Absent =/= none}, {"swap", Swap},
                         {"trim", Trim}, {"optional", Optional}]],
    Checks = TrChecks ++ UnlistedChecks ++ [{via, Via} || Via =/= none] ++
        ext_checks(bits, Tr, none, false, LocS, SExt),
    P1 = lists:foldl(fun late/2, P0, Checks),
    seq_add({sfield, [{Key, Via}], {until, Code}, Tr, LocS, false, false, none, With, SExt}, P1).

%% `stop <code>` among a field's options -> {none | CodeText, OtherOptions}.
%% Given twice, or with no code, it is bad-directive as the line is read
%% (ruling 28 of 0.22).
take_stop(Toks) -> take_stop(Toks, none, []).
take_stop([], Stop, Acc) -> {Stop, lists:reverse(Acc)};
take_stop([<<"stop">>], _, _) -> line_error('bad-directive', "stop names no code", []);
take_stop([<<"stop">>, C | Rest], none, Acc) -> take_stop(Rest, C, Acc);
take_stop([<<"stop">> | _], _, _) -> line_error('bad-directive', "field option stop is given twice", []);
%% the token after `absent` and `via` is their argument
take_stop([O, A | Rest], Stop, Acc) when O =:= <<"absent">>; O =:= <<"via">>; O =:= <<"with">> ->
    take_stop(Rest, Stop, [A, O | Acc]);
take_stop([T | Rest], Stop, Acc) -> take_stop(Rest, Stop, [T | Acc]).

%% A `chars` transform with `stop`: the code is plain digits below 2^w
%% (rulings 16 and 23 of 0.22); `stop` on another transform is bad-directive,
%% all of them checks after the file (ruling 28).
with_stop(none, Tr, _TrS) -> Tr;
with_stop(CodeS, {chars, Set}, _TrS) ->
    case uint(CodeS) of
        N when is_integer(N) ->
            case N < (1 bsl chars_width(Set)) of
                true -> {chars_stop, Set, N};
                false -> load_error('bad-directive', "stop ~s does not fit the set's width", [CodeS])
            end;
        _ -> load_error('bad-directive', "stop ~s is not plain digits", [CodeS])
    end;
with_stop(_CodeS, _Tr, TrS) -> load_error('bad-directive', "stop on ~s: valid only on chars:<set>", [TrS]).

%% with_stop/3 as a check after the file (ruling 28 of 0.22): the transform
%% stays as written when `stop` does not fit it -> {Tr, Checks}.
stop_checked(Stop, Tr0, TrS) ->
    try {with_stop(Stop, Tr0, TrS), []}
    catch error:{load_error, _, Msg} -> {Tr0, [{bad, "~s", [Msg]}]}
    end.

%% ===================================================================
%% the `cdr` wire (engine-spec Version 0.61)
%% ===================================================================
%% A cdr pack also has cdr (1 | 2) and representation (<<B0, B1>>).
%% Lines: {field, Key, {cdr, Type}, Transform, TypeText, Opts}
%%        {const, {cdr, Type}, Value, Text}
%%        {wh, N, Value, Text}: N the 1-based position of a common line
%%        {group, List, {cdr, seq | {array, N}}, none, Body, SpecText}
%% Type is an atom of gt_cdr:type/1, or `invalid` when the type is unknown
%% (the pack never loads then). Every failure of these lines is checked
%% after the file is read (rulings 3, 4, 10 to 14, 22 to 29, 31 to 34),
%% transform parameters that do not parse included (ruling 33), except an
%% unknown transform name (ruling 4) and the form of a field option and its
%% arguments (step 9 of ruling 5b of 0.11), which are line checks.

%% `cdr <1 | 2>` and `representation <hex>`: one argument each, checked as
%% the line is read (the argument count); the rest after the file.
cdr_header_line(Dir, V, #{cdr_seen := Seen, cur := Cur, gstack := Stack} = P0) ->
    P1 = late({cdr_only, Dir}, P0),
    P2 = case maps:is_key(Dir, Seen) of
             true -> late({bad, "a second ~s line", [Dir]}, P1);
             false -> P1
         end,
    P3 = case Cur =:= common andalso Stack =:= [] of
             true -> P2;
             false -> late({bad, "~s stands after the first kind line", [Dir]}, P2)
         end,
    P4 = P3#{cdr_seen := Seen#{Dir => true}},
    case {Dir, V} of
        {<<"cdr">>, <<"1">>} -> keep_first(cdr, 1, P4);
        {<<"cdr">>, <<"2">>} -> keep_first(cdr, 2, P4);
        {<<"cdr">>, _} -> late({bad, "cdr ~s is neither 1 nor 2", [V]}, P4);
        {<<"representation">>, _} ->
            case lower_hex4(V) of
                {ok, Rep} -> keep_first(representation, Rep, P4);
                error -> late({bad, "representation ~s is not four lowercase hex digits", [V]}, P4)
            end
    end.

keep_first(K, V, P) ->
    case maps:get(K, P) of
        undefined -> P#{K := V};
        _ -> P
    end.

lower_hex4(<<A, B, C, D>> = S) ->
    case lists:all(fun(X) -> (X >= $0 andalso X =< $9) orelse (X >= $a andalso X =< $f) end,
                   [A, B, C, D]) of
        true -> {ok, <<(binary_to_integer(S, 16)):16>>};
        false -> error
    end;
lower_hex4(_) -> error.

%% The option names that may stand as the third token: every field option
%% name (rulings 26 and 32). `wrap` is not one: as the third token it is an
%% unknown transform name.
cdr_opt_name(T) ->
    lists:member(T, [<<"via">>, <<"with">>, <<"absent">>, <<"optional">>, <<"swap">>,
                     <<"trim">>, <<"stop">>, <<"range">>, <<"null">>, <<"implicit">>,
                     <<"unlisted">>]).

cdr_field_line(Key, TypeS, Rest, P0) ->
    {TrS, OptToks} = case Rest of
                         [] -> {none, []};
                         [T | R] ->
                             case cdr_opt_name(T) of
                                 true -> {none, Rest};
                                 false -> {T, R}
                             end
                     end,
    {Type, C0} = case ?CDR(gt_cdr:type(TypeS)) of
                     {ok, Ty} -> {Ty, []};
                     error -> {invalid, [{bad, "field ~s: unknown cdr type ~s", [Key, TypeS]}]}
                 end,
    Default = case Type of
                  invalid -> int;
                  _ -> ?CDR(gt_cdr:default_transform(Type))
              end,
    {Tr, C1} =
        case TrS of
            none -> {Default, []};
            _ ->
                %% an unknown name is a line check; a known transform the
                %% type does not take, parameters that do not parse, a
                %% parameter on the type's default and a <places> argument
                %% are bad-directive after the file (rulings 4, 23, 29, 31
                %% and 33)
                case cdr_transform(TrS) of
                    {bad, Msg} ->
                        {Default, [{bad, "field ~s: transform ~s on a cdr wire: ~s", [Key, TrS, Msg]}]};
                    {ok, Tr0} ->
                        Ok = Type =:= invalid orelse Tr0 =:= Default orelse
                            (is_scale(Tr0) andalso ?CDR(gt_cdr:scalable(Type))),
                        case Ok of
                            true -> {Tr0, []};
                            false -> {Default, [{bad, "field ~s: transform ~s is not valid on cdr type ~s",
                                                 [Key, TrS, TypeS]}]}
                        end
                end
        end,
    {{Via, With}, C2} = cdr_opts(OptToks, {none, none}, []),
    Checks = C0 ++ C1 ++ C2 ++ [{via, Via} || Via =/= none],
    P1 = lists:foldl(fun late/2, P0, Checks),
    add_line({field, Key, {cdr, Type}, Tr, TypeS, {Via, false, false, false, none, With, #{}}}, P1).

%% A transform of a cdr field line -> {ok, Transform} | {bad, Message}.
%% Only an unknown name raises here, as the line is read (ruling 33).
cdr_transform(S) ->
    try transform(S) of
        {_Class, Tr} -> {ok, Tr}
    catch
        error:{line_error, 'unknown-transform', Msg} ->
            erlang:error({line_error, 'unknown-transform', Msg});
        error:{E, _, Msg} when E =:= load_error; E =:= line_error -> {bad, Msg}
    end.

%% uscale and sscale without <places> (a <places> argument is refused on
%% cdr, ruling 31)
is_scale({uscale, _, _}) -> true;
is_scale({sscale, _, _}) -> true;
is_scale(_) -> false.

%% Only `via` and `with` are field options on cdr; `absent`, `optional`,
%% `swap`, `trim` and `stop` (ruling 13), and `range [wrap]`, `null`,
%% `implicit` and `unlisted` (ruling 31), are bad-directive after the file.
%% The form of `range <min> <max> [wrap]` is a line check, as on every wire
%% (0.56, Load errors).
cdr_opts([], Acc, Checks) -> {Acc, lists:reverse(Checks)};
cdr_opts([<<"via">>, T | R], {none, W}, Checks) -> cdr_opts(R, {T, W}, Checks);
cdr_opts([<<"with">>, K | R], {V, none}, Checks) -> cdr_opts(R, {V, K}, Checks);
cdr_opts([O, _ | _], _Acc, _Checks) when O =:= <<"via">>; O =:= <<"with">> ->
    line_error('bad-directive', "field option ~s is given twice", [O]);
cdr_opts([<<"via">>], _, _) -> line_error('bad-directive', "via names no table", []);
cdr_opts([<<"with">>], _, _) -> line_error('bad-directive', "with names no key", []);
cdr_opts([O | R], Acc, Checks) when O =:= <<"absent">>; O =:= <<"stop">> ->
    Bad = {bad, "~s is not a field option on a cdr wire", [O]},
    case R of
        [_ | R1] -> cdr_opts(R1, Acc, [Bad | Checks]);
        [] -> cdr_opts([], Acc, [Bad | Checks])
    end;
cdr_opts([O | R], Acc, Checks) when O =:= <<"optional">>; O =:= <<"swap">>; O =:= <<"trim">>;
                                    O =:= <<"null">>; O =:= <<"implicit">>; O =:= <<"unlisted">> ->
    cdr_opts(R, Acc, [{bad, "~s is not a field option on a cdr wire", [O]} | Checks]);
cdr_opts([<<"range">>, Min, Max | R0], Acc, Checks) ->
    [line_error('bad-directive', "range ~s ~s: ~s is not number text", [Min, Max, A])
     || A <- [Min, Max], gt_num:num_text(A) =:= error],
    R = case R0 of
            [<<"wrap">> | R1] -> R1;
            _ -> R0
        end,
    cdr_opts(R, Acc, [{bad, "range is not a field option on a cdr wire", []} | Checks]);
cdr_opts([<<"range">> | _], _, _) -> line_error('bad-directive', "range takes <min> <max>", []);
cdr_opts([<<"wrap">> | _], _, _) ->
    line_error('bad-directive', "wrap does not stand directly after range <min> <max>", []);
cdr_opts([Other | _], _, _) -> line_error('bad-directive', "unknown field option ~s", [Other]).

%% `const <type> <value>`: an integer type, or bool with 0 or 1, the value
%% an unsigned decimal that fits the type's size (rulings 12, 27 and 29).
cdr_const_line(TypeS, ValS, P0) ->
    Text = <<"const ", TypeS/binary>>,
    {Type, P1} = case ?CDR(gt_cdr:type(TypeS)) of
                     {ok, Ty} ->
                         case ?CDR(gt_cdr:integral(Ty)) of
                             true -> {Ty, P0};
                             false -> {invalid, late({bad, "const ~s: a const takes an integer type or bool",
                                                       [TypeS]}, P0)}
                         end;
                     error -> {invalid, late({bad, "const: unknown cdr type ~s", [TypeS]}, P0)}
                 end,
    {V, P2} = case uint(ValS) of
                  error -> {0, late({bad, "const ~s ~s: not an unsigned decimal integer",
                                     [TypeS, ValS]}, P1)};
                  N when Type =:= invalid -> {N, P1};
                  N ->
                      case N =< ?CDR(gt_cdr:const_max(Type)) of
                          true -> {N, P1};
                          false -> {N, late({bad, "const ~s ~s: the value does not fit the type",
                                             [TypeS, ValS]}, P1)}
                      end
              end,
    add_line({const, {cdr, Type}, V, Text}, P2).

%% `when <n> <value>` (rulings 2, 3 and 24): n is resolved after the file.
cdr_when_line(NS, ValS, #{has_kinds := HasKinds} = P0) ->
    Text = <<"when ", NS/binary, " ", ValS/binary>>,
    P1 = case HasKinds of
             false -> late({bad, "~s in a pack with no kind line", [Text]}, P0);
             true -> P0
         end,
    Parsed = [num_item(I, Text) || I <- value_items(ValS, Text)],
    Val = case Parsed of
              [I] when is_integer(I) -> I;
              _ -> {anyof, Parsed}
          end,
    N = case uint(NS) of
            error -> 0;                         % refused after the file
            Num -> Num
        end,
    P2 = late({cdr_when, N, Val, Text}, P1),
    add_line({wh, N, Val, Text}, P2).

%% n counts the field, const and group lines of the common scope from 1;
%% it must name a field of an integer or bool type, or a const, and every
%% value must fit that line's size.
cdr_when_check(N, Val, Text, Common) ->
    Counted = [L || L <- Common, lists:member(element(1, L), [field, const, group])],
    case N >= 1 andalso N =< length(Counted) of
        false -> load_error('bad-directive', "~s names no common line", [Text]);
        true -> ok
    end,
    Type = case lists:nth(N, Counted) of
               {field, _, {cdr, T}, _, _, _} -> T;
               {const, {cdr, T}, _, _} -> T;
               {group, List, _, _, _, _} ->
                   load_error('bad-directive', "~s names the group ~s", [Text, List])
           end,
    case Type =/= invalid andalso ?CDR(gt_cdr:integral(Type)) of
        true -> ok;
        false -> load_error('bad-directive', "~s names a line of a string or float type", [Text])
    end,
    Bits = 8 * ?CDR(gt_cdr:size(Type)),
    Items = case Val of
                {anyof, Is} -> Is;
                _ -> [Val]
            end,
    case lists:all(fun(I) -> item_fits(I, Bits) end, Items) of
        true -> ok;
        false -> load_error('bad-directive', "~s: a value does not fit ~p bits", [Text, Bits])
    end.

%% `group <list> seq | array:<n>` (rulings 14).
cdr_group_line(List, Rest, #{gstack := Stack} = P0) ->
    {Spec, SpecS, P1} =
        case Rest of
            [<<"seq">>] -> {seq, <<"seq">>, P0};
            [<<"array:", NS/binary>> = S] ->
                case uint(NS) of
                    N when is_integer(N), N >= 1 -> {{array, N}, S, P0};
                    _ -> {seq, S, late({bad, "group ~s ~s: the array needs n of at least 1",
                                        [List, S]}, P0)}
                end;
            _ -> {seq, <<>>, late({bad, "group ~s: a cdr group is seq or array:<n>", [List]}, P0)}
        end,
    G = #{list => List, loc => {cdr, Spec}, spec => none, loct => SpecS,
          lines => [], defaults => []},
    P1#{gstack := [G | Stack]}.

%% After the file: both header lines are required (ruling 10).
cdr_checks(#{cdr := C, representation := R}) ->
    case C of
        undefined -> load_error('bad-directive', "a cdr pack needs a cdr line", []);
        _ -> ok
    end,
    case R of
        undefined -> load_error('bad-directive', "a cdr pack needs a representation line", []);
        _ -> ok
    end.
