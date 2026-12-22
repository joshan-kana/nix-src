#!/usr/bin/env bash

# Tests for the multi-threaded evaluator (`eval-cores`).

source common.sh

# `builtins.addErrorContext` evaluates its message after the body has
# thrown. If the message depends on a thunk that another fiber is
# evaluating, the current fiber has to wait for it. That must not
# happen inside the exception handler (which the fiber cannot suspend
# in), so the message is evaluated after leaving the handler.
cat > "$TEST_ROOT/add-error-context.nix" <<'NIX'
let
  big = builtins.foldl' (a: b: a + b) 0 (builtins.genList (x: x) 3000000);
in
{
  a = big;
  b = builtins.addErrorContext "context mentioning ${toString big}" (throw "boom");
}
NIX

expectStderr 1 nix eval --eval-cores 4 --json --file "$TEST_ROOT/add-error-context.nix" | grepQuiet "context mentioning 4499998500000"

# Likewise, the error trace of an attribute selection shows the
# attribute path, which evaluates dynamic attribute names that weren't
# reached before the error (here `${name}`), so this must also happen
# outside of the exception handler.
cat > "$TEST_ROOT/select-dynamic-attr.nix" <<'NIX'
let
  name = toString (builtins.foldl' (a: b: a + b) 0 (builtins.genList (x: x) 3000000));
  a = { b = throw "boom"; };
in
{
  x = name;
  y = a.b.c.${name};
}
NIX

expectStderr 1 nix eval --eval-cores 4 --json --file "$TEST_ROOT/select-dynamic-attr.nix" | grepQuiet "while evaluating the attribute 'b.c.\"4499998500000\"'"

cat > "$TEST_ROOT/parallel-list-ops.nix" <<'NIX'
{
  filtered = builtins.filter (x: x > 2) [ 1 2 3 4 5 6 7 8 9 10 ];
  concatMapped = builtins.concatMap (x: if x > 1 then [ x x ] else [ ]) [ 1 2 3 4 5 6 7 8 9 10 ];
  catted = builtins.catAttrs "a" [
    { a = 1; } { b = 2; } { a = 3; } { a = 4; } { c = 5; }
    { a = 6; } { d = 7; } { a = 8; } { a = 9; } { b = 10; }
  ];
  zipped = builtins.zipAttrsWith (name: values: values) [
    { a = 1; } { a = 2; b = 3; } { b = 4; } { c = 5; }
    { a = 6; } { d = 7; } { a = 8; b = 9; } { c = 10; }
    { a = 11; } { d = 12; }
  ];
}
NIX

nix eval --eval-cores 4 --json --file "$TEST_ROOT/parallel-list-ops.nix" \
    | jq -e '
        .filtered == [3, 4, 5, 6, 7, 8, 9, 10]
        and .concatMapped == [2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10]
        and .catted == [1, 3, 4, 6, 8, 9]
        and .zipped == {a: [1, 2, 6, 8, 11], b: [3, 4, 9], c: [5, 10], d: [7, 12]}
      ' > /dev/null

# A stack overflow on a fiber must be reported as such, rather than
# killing Nix with SIGSEGV. This requires the worker thread running the
# fiber to have an alternate signal stack. (The stack overflow handler
# only recognises overflows on x86_64 Linux.)
if [[ $(uname -ms) = "Linux x86_64" ]]; then
    expectStderr 1 nix eval --eval-cores 4 --max-call-depth 10000000 --json --file ./fiber-stack-overflow.nix | grepQuiet "stack overflow (possible infinite recursion)"
fi
