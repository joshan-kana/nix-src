#!/usr/bin/env bash

source ./common.sh

requireGit

# Test basic caching: trace should only appear on first evaluation
basicCacheDir="$TEST_ROOT/basic-cache-flake"
createGitRepo "$basicCacheDir" ""
cp "${config_nix}" "$basicCacheDir/"
git -C "$basicCacheDir" add config.nix
git -C "$basicCacheDir" commit -m "config.nix"

cat >"$basicCacheDir/flake.nix" <<EOF
{
  description = "Basic cache test";
  outputs = { self }: let inherit (import ./config.nix) mkDerivation; in {
    # Assert pure-eval is enabled (builtins.currentSystem is unavailable in pure mode)
    packages.$system.default = assert builtins ? currentSystem -> throw "pure-eval not enabled";
      builtins.trace "basic-test-evaluating" (mkDerivation {
        name = "cached-build";
        buildCommand = "echo hello > \\\$out";
      });
  };
}
EOF

git -C "$basicCacheDir" add flake.nix
git -C "$basicCacheDir" commit -m "Init"

clearBinaryCache

# First build should show trace
nix build --no-link "$basicCacheDir" 2>&1 | grepQuiet 'trace: basic-test-evaluating'

# Second build should use cache, no trace output
nix build --no-link "$basicCacheDir" 2>&1 | grepQuietInverse 'trace: basic-test-evaluating'

# Third build should also use cache, no trace output
nix build --no-link "$basicCacheDir" 2>&1 | grepQuietInverse 'trace: basic-test-evaluating'

# Test edge cases with separate flake
flake1Dir="$TEST_ROOT/eval-cache-flake"

createGitRepo "$flake1Dir" ""
cp ../simple.nix ../simple.builder.sh "${config_nix}" "$flake1Dir/"
git -C "$flake1Dir" add simple.nix simple.builder.sh config.nix
git -C "$flake1Dir" commit -m "config.nix"

cat >"$flake1Dir/flake.nix" <<EOF
{
  description = "Fnord";
  outputs = { self }: let inherit (import ./config.nix) mkDerivation; in {
    foo.bar = throw "breaks";
    drv = mkDerivation {
      name = "build";
      buildCommand = ''
        echo true > \$out
      '';
    };
    stack-depth =
      let
        f = x: if x == 0 then true else f (x - 1);
      in
        assert (f 100); self.drv;
    ifd = assert (import self.drv); self.drv;
  };
}
EOF

git -C "$flake1Dir" add flake.nix
git -C "$flake1Dir" commit -m "Init"

expect 1 nix build --no-link "$flake1Dir#foo.bar" 2>&1 | grepQuiet 'error: breaks'
expect 1 nix build --no-link "$flake1Dir#foo.bar" 2>&1 | grepQuiet 'error: breaks'

# Stack overflow error must not be cached
expect 1 nix build --no-link --max-call-depth 50 "$flake1Dir#stack-depth" 2>&1 \
  | grepQuiet 'error: stack overflow; max-call-depth exceeded'
# If the SO is cached, the following invocation will produce a cached failure; we expect it to succeed
nix build --no-link "$flake1Dir#stack-depth"

# Conditional error should not be cached
expect 1 nix build "$flake1Dir#ifd" --option allow-import-from-derivation false 2>&1 \
  | grepQuiet 'error: cannot build .* during evaluation because the option '\''allow-import-from-derivation'\'' is disabled'
nix build --no-link "$flake1Dir#ifd"

# Test that a store derivation is recreated when it has been deleted
# but the corresponding attribute is still cached.
if ! isTestOnNixOS; then
    nix build --no-link "$flake1Dir#drv"
    clearStore
    nix build --no-link "$flake1Dir#drv"
fi

# String results are served from the evaluation cache by `nix eval --raw`
# and `--json` without re-evaluating the flake.
stringEvalDir="$TEST_ROOT/eval-cache-string"
createGitRepo "$stringEvalDir" ""
cat >"$stringEvalDir/flake.nix" <<EOF
{
  outputs = { self }: {
    foo = builtins.trace "evaluated-foo" "bar";
    baz = builtins.trace "evaluated-baz" "qux";
  };
}
EOF
git -C "$stringEvalDir" add flake.nix
git -C "$stringEvalDir" commit -m "Init"

nix eval --raw "$stringEvalDir#foo" 2>&1 | grepQuiet 'trace: evaluated-foo'
nix eval --raw "$stringEvalDir#foo" 2>&1 | grepQuietInverse 'trace: evaluated-foo'
[[ $(nix eval --json "$stringEvalDir#foo") == '"bar"' ]]

nix eval --json "$stringEvalDir#baz" 2>&1 | grepQuiet 'trace: evaluated-baz'
nix eval --json "$stringEvalDir#baz" 2>&1 | grepQuietInverse 'trace: evaluated-baz'
[[ $(nix eval --raw "$stringEvalDir#baz") == 'qux' ]]

# Dirty working trees in repositories that contain submodules must
# still get an eval-cache fingerprint when the submodules themselves
# are not requested.
dirtySubmoduleDir="$TEST_ROOT/eval-cache-dirty-submodule"
createGitRepo "$dirtySubmoduleDir" ""
cat >"$dirtySubmoduleDir/flake.nix" <<EOF
{
  outputs = { self }: {
    foo = builtins.trace "evaluated-dirty-submodule" "bar";
  };
}
EOF
git -C "$dirtySubmoduleDir" add flake.nix
git -C "$dirtySubmoduleDir" commit -m "Init"
git -C "$dirtySubmoduleDir" update-index --add --cacheinfo 160000,1111111111111111111111111111111111111111,sub
cat >"$dirtySubmoduleDir/.gitmodules" <<EOF
[submodule "sub"]
	path = sub
	url = https://example.invalid/sub.git
EOF
git -C "$dirtySubmoduleDir" add .gitmodules
git -C "$dirtySubmoduleDir" commit -m "Add submodule"
mkdir -p "$dirtySubmoduleDir/sub"

# Dirty the working tree without committing.
echo "# dirty" >>"$dirtySubmoduleDir/flake.nix"
nix eval --raw "$dirtySubmoduleDir#foo" 2>&1 | grepQuiet 'trace: evaluated-dirty-submodule'
nix eval --raw "$dirtySubmoduleDir#foo" 2>&1 | grepQuietInverse 'trace: evaluated-dirty-submodule'

# Changing the uncommitted contents must change the fingerprint.
echo "# dirty again" >>"$dirtySubmoduleDir/flake.nix"
nix eval --raw "$dirtySubmoduleDir#foo" 2>&1 | grepQuiet 'trace: evaluated-dirty-submodule'
nix eval --raw "$dirtySubmoduleDir#foo" 2>&1 | grepQuietInverse 'trace: evaluated-dirty-submodule'

# Path flakes without a Git repository are fingerprinted by content.
pathEvalDir="$TEST_ROOT/eval-cache-path"
rm -rf "$pathEvalDir"
mkdir -p "$pathEvalDir"
cat >"$pathEvalDir/flake.nix" <<EOF
{
  outputs = { self }: {
    foo = builtins.trace "evaluated-path" "path-result";
  };
}
EOF
nix eval --raw "path:$pathEvalDir#foo" 2>&1 | grepQuiet 'trace: evaluated-path'
nix eval --raw "path:$pathEvalDir#foo" 2>&1 | grepQuietInverse 'trace: evaluated-path'
echo "# changed" >>"$pathEvalDir/flake.nix"
nix eval --raw "path:$pathEvalDir#foo" 2>&1 | grepQuiet 'trace: evaluated-path'
nix eval --raw "path:$pathEvalDir#foo" 2>&1 | grepQuietInverse 'trace: evaluated-path'
