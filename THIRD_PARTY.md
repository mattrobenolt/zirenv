# Third-party code

## direnv

`src/stdlib.sh` is direnv's `stdlib.sh`, vendored and patched so that an
activation does not spawn a process for each bookkeeping step:

- `log_status` and `log_error` print with `printf` instead of calling
  `direnv log`.
- `watch_file` appends to `DIRENV_WATCHES` instead of calling `direnv watch`.
- `__main__` dumps the environment with bash's own `export -p` instead of
  `direnv dump json`.
- `source_env` builds its status message only when it will be printed.

Everything else is upstream.

Upstream: https://github.com/direnv/direnv

MIT License, Copyright (c) 2019 zimbatm and contributors. The full text is in
`LICENSE`, which this project also uses.
