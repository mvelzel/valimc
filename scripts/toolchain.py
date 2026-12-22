"""The pinned Elixir and Erlang for scripts that start several `mix` commands."""
import os, pathlib, subprocess

root = pathlib.Path(__file__).resolve().parent.parent


def environment():
    """The pinned Elixir and Erlang ahead of asdf's shims, which cost seconds per `mix` call on a
    loaded host (8 s against 2 s, October 2026), with the Mix home the Elixir shim would set."""
    env, found = {}, []
    for tool in ('elixir', 'erlang'):
        try:
            where = subprocess.run(['asdf', 'where', tool], cwd=root, capture_output=True, text=True,
                                   check=True).stdout.strip()
        except (OSError, subprocess.CalledProcessError):
            return env  # no asdf: whatever PATH finds
        found.append(where + '/bin')
        if tool == 'elixir':
            env['MIX_HOME'] = os.environ.get('MIX_HOME') or where + '/.mix'
            env['MIX_ARCHIVES'] = os.environ.get('MIX_ARCHIVES') or env['MIX_HOME'] + '/archives'
    env['PATH'] = os.pathsep.join(found + [os.environ.get('PATH', '')])
    return env
