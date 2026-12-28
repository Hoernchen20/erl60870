#!/bin/sh
# Install the committed state (HEAD) into an empty project, the way README.md tells
# users to, and start it. The other checks build from the top of the repository
# and do not notice a dependency missing in apps/iec60870/rebar.config.
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
ref=$(git -C "$repo" rev-parse HEAD)
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT

mkdir "$dir/src"
cd "$dir"
cat > rebar.config <<END
{deps, [
    {iec60870, {git_subdir, "file://$repo", {ref, "$ref"}, "apps/iec60870"}}
]}.
END
cat > src/install_test.app.src <<END
{application, install_test, [
    {description, "Installation test"},
    {vsn, "1"},
    {registered, []},
    {applications, [kernel, stdlib, iec60870]}
]}.
END

rebar3 compile
# shellcheck disable=SC2046
erl -noshell -pa $(find _build/default/lib -type d -name ebin) -eval '
    case application:ensure_all_started(install_test) of
        {ok, Started} -> io:format("started: ~p~n", [Started]), halt(0);
        Error -> io:format("~p~n", [Error]), halt(1)
    end.'
