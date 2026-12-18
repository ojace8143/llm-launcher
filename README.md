# llm-launcher

A small llama.cpp launcher with an fzf interface, per-model settings, and a
health check.

I originally wrote this as a little tool for me to use personally, but I came back to this with my recent rediscovery with local llms. So I'm now beefing it up with Opencode (Mainly Big Pickle, Qwen3.8, and DeepSeek V4.1 Flash) Rest of README written mostly by DeepSeek.

To clear things up: The actual llm backend was NOT created by me (it's llama.cpp). This is supposed to be a tool for quality of life and convenience, with configs and stuff.

Note: original project was created a few months ago, and llama.cpp has progressed a lot, so this tool isn't as useful as it was back then.

## Requirements

- Linux with a bash shell
- `git`, `cmake`, `make`, a C++ compiler (`g++` or `clang++`), `curl`, `fzf`
- Optional: CUDA toolkit (`nvcc`) and/or a Vulkan runtime for GPU builds
- Optional: OpenCode or pi for the local OpenAI-compatible provider setup
- Optional: `python3` if you use `llm opencode merge` or `llm pi merge`

`setup.sh` can install the basic dependencies on xbps, pacman, emerge, and
apt-based systems. (More support should come later)

## Setup

```bash
./setup.sh
```

The setup script:

- installs missing base packages (asks first)
- clones and builds llama.cpp
- lets you choose CPU, CUDA, Vulkan, or CUDA + Vulkan
- optionally configures single-GPU or multi-GPU device selection
- writes your personal settings to `config/config.local.sh` (gitignored)
- optionally downloads a default model (Qwen 8b Instruct)
- offers to symlink `llm` into `~/.local/bin`
- non interactive setup if you so desire

Non-interactive example:

```bash
./setup.sh --yes --no-deps --backend=vulkan
```

Options:

```text
-y, --yes             Accept defaults
    --no-deps         Skip package installation
    --backend=NAME    cpu | cuda | vulkan | cuda+vulkan | custom
    --fresh           Delete the llama.cpp build directory first
-h, --help            Show setup help
```

## Usage

```text
llm help                     Full command list
llm help <command>           Help for one command

llm launch                   Launch the default model
llm launch select            Pick a model with fzf
llm launch <model>           Launch by full or partial model name
llm launch <model> -- ...    Pass extra flags to llama-cli
llm launch --dry-run         Print the command without running it

llm config show [--json]     Show the effective configuration
llm config edit              Interactive configuration menu
llm config get <key>         Print a value
llm config set <key> <val>   Set a value
llm config unset <key>       Remove an override
llm config reset             Reset local config (backs up first)
llm config check             Validate the configuration

llm health                   Check the installation
llm version                  Show version and paths

llm devices                  List GPUs and free VRAM
llm serve                    Run llama-server (OpenAI-compatible API + UI)
llm serve --engine ENGINE    Choose engine: llama.cpp (default), strata, polystrata
llm serve --all              Serve every llama.cpp profile (router mode)
llm opencode config          Print an OpenCode provider snippet
llm opencode merge           Merge it into an existing OpenCode config
llm pi config                Print a pi provider snippet
llm pi run <model>           Start pi with that model's profile and PI_ARGS
llm pi merge                 Merge it into ~/.pi/agent/models.json
llm agent                    Web UI agent with read/search/edit tools
llm sync <host> --pi         Push pi config to another machine over SSH
llm sync <host> --opencode   Push opencode config
llm sync <host> --key        Push the local server key (env file, mode 600)
llm sync host add <n> <t>    Save a host under a short name

llm models list              List local models
llm models info <name>       Show size/path/profile/settings
llm models config [model]    Per-model context, GPU, and split settings
llm models config --profile  Edit a named profile (e.g. 16k, 92k)
llm models add <path>        Add a .gguf to the models directory
llm models remove <target>   Delete a model or a named profile
llm models remove            Pick models and profiles to delete
llm models download <url>    Download a .gguf file
llm models alias <a> <m>     Set a readable model alias
llm models aliases           List model aliases
llm completion bash|zsh      Print shell completion
llm setup                    Run the setup script
```

Examples:

```bash
llm launch select
llm launch Qwen3-1.7B-Q4_K_M.gguf -- --temp 0.2
llm config set CONTEXT_SIZE 32768
llm models alias fast Qwen3.6-35B-A3B-UD-IQ4_XS.gguf
llm models config fast set CONTEXT_SIZE 131072
llm models config deep set DEVICE CUDA0,Vulkan1
llm serve --all --background --no-tools
llm opencode merge
llm pi merge
llm health
```

## Engines

`llama.cpp` is the default engine for `llm serve`. PolyStrata and Strata are
opt-in through engine profiles or `--engine`:

```bash
llm serve inkling --background                    # llama.cpp profile (default)
llm serve --engine polystrata inkling --background
llm serve inkling@200k --background                # default PolyStrata profile
```

- Engine profiles are profile variants that set `ENGINE` (for example
  `config/profiles/Inkling-2-Mini-GSQ-RCO-IQ3_S.200k.sh` sets `ENGINE=polystrata`,
  `ENGINE_DEFAULT=1`; `.256k.sh` is the explicit 256K max variant) plus
  `POLYSTRATA_MODEL`/`POLYSTRATA_CONFIG`
  or `STRATA_MODEL`/`STRATA_CONFIG`. Select them with `@<variant>` or
  `--engine`: `--engine` first looks for an engine-named variant, then picks the
  unique profile variant whose `ENGINE` matches. The global default is
  `DEFAULT_ENGINE` (`llama.cpp`).
- PolyStrata profiles point at an installed PolyStrata tree (`POLYSTRATA_HOME`,
  default `~/src/PolyStrata`) and a model config (`POLYSTRATA_MODEL=inkling-iq3_s`
  uses `$POLYSTRATA_CONFIG_DIR/strata-inkling-iq3_s.json`). The launcher passes
  host, port, and API key; profile/CLI context or `ENGINE_REASONING_EFFORT`
  overrides are written to a generated run-config copy under `run/`.
- PolyStrata/Strata serve one model at a time. Router (`--all`),
  `--agent`/`--tools`/`--mcp`, GPU tuning flags (`--ngl`, `--device`, split
  options, `--parallel`), `llm launch`, and `llm bench` remain llama.cpp-only.
  `llm serve status` and `stop` are engine-aware; stop terminates the whole
  PolyStrata process group.
- Strata-engine configs use the same PolyStrata server wrapper
  (`--engine strata`) via `STRATA_MODEL`/`STRATA_CONFIG`; a standalone Strata
  desktop install is not wired yet.
- `llm config check` and `llm health` validate the configured engines and only
  apply llama.cpp GPU checks to llama.cpp profiles.
- `llm pi config` / `llm pi merge` group models into one provider per server
  port: the default port uses `<provider>` (`local`), and profiles with their
  own `SERVER_PORT` use `<provider>-<port>` (`local-9932`, `local-9933`,
  `local-9934`), each with its own `baseUrl`. `llm pi run <model>@<variant>`
  chooses the matching provider automatically. `llm pi merge --prune` replaces
  the generated providers' model lists with the current ones, removes stale
  `<provider>` / `<provider>-<port>` providers, and preserves unrelated
  providers and models; it creates a timestamped backup.

## Syncing to another machine

`llm sync` pushes your pi and opencode configs, the server key, and any extra
files to another machine over SSH with rsync. It is push only, and the remote
does not need llm-launcher.

```bash
llm sync 192.168.1.20 --pi --opencode --key   # first run; offers to save a name
llm sync laptop --pi --dry-run                # preview, change nothing
llm sync laptop --file ~/.bashrc              # one extra file under $HOME
llm sync host list
llm sync host remove laptop
```

- A target is always required. Nothing is sent by default.
- Connection details come from `~/.ssh/config`, so a saved name can be an alias.
- Pi and opencode files are copied through an include list. Sessions, auth,
  and service files are not sent.
- `127.0.0.1` in the synced provider URLs becomes this machine's address. Use
  `--server-ip <ip>` to override the detected address.
- The server must bind beyond loopback for the remote to reach it, for example
  `llm config set SERVER_HOST 0.0.0.0`.
- The key goes to `~/.config/llm-sync/env` (mode 600). The remote shell rc
  sources that file. Replaced remote files are kept as `<name>.bak.<timestamp>`.
- Saved hosts live in `config/sync-hosts.conf`, which is gitignored.

## Using `llm` from anywhere

`setup.sh` can create the symlink for you. Manually:

```bash
mkdir -p ~/.local/bin
ln -sf "$PWD/llm" ~/.local/bin/llm
```

Make sure `~/.local/bin` is in your `PATH`. `llm` resolves symlinks, so it
works when linked.

## CUDA toolkit outside the package manager

If `nvcc` is not available from your distro repositories, install the NVIDIA
runfile toolkit somewhere user-writable (for example `~/src/cuda-13.2.2`):

```bash
CUDA_VERSION=13.2.2
CUDA_RUNFILE=cuda_${CUDA_VERSION}_595.71.05_linux.run

mkdir -p ~/src
cd ~/src
curl -fLO "https://developer.download.nvidia.com/compute/cuda/${CUDA_VERSION}/local_installers/${CUDA_RUNFILE}"

# --silent implies EULA acceptance; --toolkit skips the driver
env -u DISPLAY sh "$CUDA_RUNFILE" \
  --silent --toolkit \
  --toolkitpath="$HOME/src/cuda-$CUDA_VERSION" \
  --no-opengl-libs --no-man-page --override \
  --tmpdir="$HOME/src/.cuda-tmp"
```

Then point llm-launcher at it:

```bash
llm config set CUDA_HOME "$HOME/src/cuda-13.2.2"
./setup.sh --backend=cuda --fresh
```

`CUDA_HOME` adds `$CUDA_HOME/bin` to `PATH` and `$CUDA_HOME/lib64` to
`LD_LIBRARY_PATH` for setup and launches. Setup also auto-detects
`~/src/cuda-*/bin/nvcc` if `CUDA_HOME` is not set.

## Multi-GPU

List devices and their free memory:

```bash
llm devices
```

Select one or more devices with fzf (TAB multi-selects):

```bash
llm config device
```

Then choose how layers are split:

```bash
llm config split          # none | layer | row | tensor
llm config tensor-split   # auto (by free VRAM) | even | manual
llm config main-gpu
```

`llm config device` automatically writes a VRAM-proportional tensor split when
more than one device is selected. You can also set everything directly:

```bash
llm config set DEVICE "CUDA0,CUDA1"
llm config set SPLIT_MODE layer
llm config set TENSOR_SPLIT "3,1"
```

One-off launches:

```bash
llm launch --device CUDA0,CUDA1 --split-mode layer
llm launch --dry-run        # verify the generated flags
```

## Per-model configuration

Global settings are the fallback. A profile overrides them for one model, and
command-line flags override both.

Create or edit a profile interactively:

```bash
llm models config                    # pick a model with fzf
llm models config Qwen3.6-35B        # partial name works
llm models config deep               # aliases work too
```

Scriptable commands:

```bash
llm models config <model> show       # effective values and where they come from
llm models config <model> set CONTEXT_SIZE 32768
llm models config <model> set DEVICE CUDA0
llm models config <model> unset TEMP
llm models config <model> edit       # open the profile in $EDITOR
llm models config <model> remove
```

Delete a named profile without touching the model:

```bash
llm models remove bonsai@16k         # only config/profiles/...16k.sh
llm models remove bonsai.16k         # same, model-ID form
llm models remove bonsai@16k bonsai@32k
llm models remove                    # fzf picker: models and profiles, TAB to multi-select
llm models remove bonsai             # .gguf plus every profile for that model
llm models remove --keep-profiles bonsai
```

Removing a whole model also removes its aliases and clears `DEFAULT_MODEL` if it
pointed at that model. The picker asks for confirmation; exact names delete
immediately, and `--yes` skips the picker prompt.

Profiles live in `config/profiles/<model-name-without-.gguf>.sh` and are
gitignored. A typical pair looks like this:

```bash
# config/profiles/Qwen3.6-35B-A3B-UD-IQ4_XS.sh
# Fast model: 128k context, experts on CPU, 4060 only.
CONTEXT_SIZE=131072
DEVICE="CUDA0"
NGL=99
EXTRA_ARGS="--n-cpu-moe 32 -lm none --cache-ram 6144 --ctx-checkpoints 32"
```

```bash
# config/profiles/Qwen3.8-27B-UD-IQ4_XS.sh
# Deep model: 50/50 across both GPUs, 92k context.
CONTEXT_SIZE=94208
DEVICE="CUDA0,Vulkan1"
SPLIT_MODE="layer"
TENSOR_SPLIT="50,50"
NGL=99
```

### Named profiles

A model can have any number of named profiles. The default profile is
`<model>.sh`; named profiles add a suffix:

```text
config/profiles/<model>.sh           default, optional
config/profiles/<model>.<variant>.sh named, e.g. .16k.sh or .92k.sh
```

Variant names use letters, numbers, underscore, and dash. Select one with
`--profile` or the `@` shorthand:

```bash
llm serve bonsai --profile 92k
llm serve bonsai@92k
llm launch bonsai@16k
LLM_PROFILE=92k llm serve bonsai
```

Selection order is `--profile`, then `@variant`, then `LLM_PROFILE`, then the
default `<model>.sh`. Passing conflicting `--profile` and `@variant` values is
an error. When a model has named profiles but no default profile, a command
without a selection stops and lists the variants instead of guessing.

Manage named profiles with the same commands plus `--profile`:

```bash
llm models config bonsai --profile 92k show
llm models config bonsai@92k show            # same as --profile 92k
llm models config bonsai --profile 92k set CONTEXT_SIZE 94208
llm models config bonsai --profile 92k edit
llm models config bonsai --profile 92k remove
llm models config bonsai --all remove        # default and every named profile
llm models info bonsai@92k
```

`set` and `edit` create the variant file on first use. Model IDs follow the
profile: the default profile keeps the alias (`bonsai`), and a named profile
adds the variant (`bonsai.92k`). Router mode exposes one section per profile,
so `llm serve --all` can load `bonsai.16k` or `bonsai.92k` on demand.

`DEFAULT_MODEL` may also contain a variant, for example
`DEFAULT_MODEL="bonsai@92k"`.

Allowed profile keys:

```text
CONTEXT_SIZE  NGL  THREADS  THREADS_BATCH  FLASH_ATTN  PARALLEL
TEMP  TOP_P  EXTRA_ARGS  PI_ARGS  PI_REASONING  DEVICE  SPLIT_MODE  TENSOR_SPLIT
MAIN_GPU  FIT
LLAMA_HOME  LLAMA_BIN  LLAMA_SERVER_BIN
```

Behavior worth knowing:

- A single device ignores `SPLIT_MODE`, `TENSOR_SPLIT`, and `MAIN_GPU`. The
  profile above can therefore sit on top of a global two-GPU configuration
  without clearing the split values.
- `DEVICE="none"` forces CPU-only for one model.
- Router mode generates a section per model profile, so `llm serve --all`
  honors the default and named profiles. Server options such as host, port, API
  key, and tools remain global.
- `llm serve <model>` and `llm launch <model>` load the selected profile after
  the global configuration.
- `llm opencode config` and `llm pi config` emit one entry per profile and use
  that profile's context size for model limits.

`llm config check` validates every profile, and `llm serve --all --dry-run`
prints the generated preset.

## Benchmarking

Compare backends and devices with `llm bench` (uses `llama-bench`):

```bash
llm bench                        # Interactive device/context selection
llm bench --quick                # Fast comparison (512,1024,2048)
llm bench --devices CUDA0,Vulkan0,Vulkan1
llm bench --contexts 512,1024,2048,4096
llm bench --dry-run              # Print llama-bench commands
```

Notes:
- Compares CUDA and Vulkan across available devices
- Warns if comparing `CUDA0` and `Vulkan0` (same physical GPU)
- Runs sequentially by default to avoid contention
- Results are written to a temp directory during the run; use `--save <path>` to persist

## Server mode

`llm serve` starts `llama-server` with the same model and GPU settings:

```bash
llm serve                      # foreground, default model
llm serve <model>              # foreground, one model
llm serve --background         # background
llm serve status
llm serve logs -f
llm serve stop
llm serve restart
```

### Logs

`llama-server` output is reformatted for the terminal: timestamps and slot
bookkeeping are dropped, progress is shown as a percentage, and timings are
summarized. The full stream is always kept on disk:

- `logs/server.log` - clean view
- `logs/server.raw.log` - untouched llama.cpp output

```bash
llm serve --raw           # raw output on the terminal
llm serve logs            # clean log
llm serve logs --raw      # raw log
llm serve logs -f --raw   # follow the raw log
llm serve logs -f         # follow the clean log, colored on a terminal
llm serve logs --no-color # plain text, e.g. for pipes and files
llm serve logs --color=always -f | less -R
```

`--raw` changes only the terminal view; both files are still written.

The clean log file stores plain text. Color is applied when the log is
displayed, so `llm serve logs` is colored regardless of whether the server was
started in the foreground, in the background, or by a non-interactive process.
`--color` defaults to `auto`, which enables color only when stdout is a
terminal. Older log files that already contain escape codes are normalized on
display.

Both files rotate at 50 MiB and keep three older copies (`server.log.1` through
`server.log.3`, same for `server.raw.log`), so a long-running server cannot fill
the disk with logs. Override the limit with `LLM_LOG_MAX_BYTES` and the copy
count with `LLM_LOG_KEEP`.

The server listens on `127.0.0.1:9931` by default and exposes an
OpenAI-compatible API at `/v1`, plus the llama.cpp Web UI.

```bash
curl http://127.0.0.1:9931/v1/models
curl http://127.0.0.1:9931/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"local","messages":[{"role":"user","content":"hello"}],"stream":true}'
```

### Multiple models

`llama-server` supports a router mode that loads models on demand and unloads
them when they are no longer needed. llm-launcher exposes this with:

```bash
llm serve --all --background
```

Router mode uses a generated preset in `run/models.ini`. Every installed model
is listed through `/v1/models` and can be requested by name. With
`SERVER_MODELS_MAX=1` (the default), only one model is loaded at a time, which
is the sensible choice for an 8 GB GPU.

```bash
llm models alias fast Qwen3.6-35B-A3B-UD-IQ4_XS.gguf
llm models alias deep Qwen3.8-27B-UD-IQ4_XS.gguf
llm serve --all --background --no-tools
```

Aliases become preset section names, `--alias` values for single-model mode,
and OpenCode or pi model IDs. Without an alias, the GGUF filename stem is
sanitized and used as the model ID.

Router mode applies each model profile when it loads that model, so context,
device, split, and generation settings can differ per profile. Named profiles
become their own sections (`bonsai.16k`, `bonsai.92k`). Configure them with
`llm models config`. Server-level options such as host, port, and tools remain
global.

The first request for a model waits for it to load. Switching models can take
several seconds while the previous model is unloaded.

## OpenCode integration

OpenCode can use the local server through its OpenAI-compatible provider
package. The recommended setup is router mode plus explicit aliases:

```bash
llm models alias fast Qwen3.6-35B-A3B-UD-IQ4_XS.gguf
llm models alias deep Qwen3.8-27B-UD-IQ4_XS.gguf
llm serve --all --background --no-tools
llm opencode merge
```

`llm opencode config` prints a valid OpenCode V2 configuration snippet. It does
not modify your OpenCode config unless you ask it to:

```bash
llm opencode merge                   # merge into the existing global config
llm opencode config --merge --yes    # non-interactive
llm opencode config --merge --dry-run
llm opencode config --write          # write only if no global config exists
llm opencode config --output FILE    # write or merge at FILE
llm opencode config --model NAME     # one model instead of all
```

`llm opencode merge` merges the generated provider into an existing
`~/.config/opencode/opencode.json` or `opencode.jsonc`:

- unrelated top-level settings are preserved
- unrelated providers and models are preserved
- matching generated model entries are updated
- `settings.baseURL`, `name`, `package`, and `env` are updated when generated
- a timestamped backup is created before writing
- the write is atomic and keeps the original file permissions
- JSONC comments are not preserved in the rewritten file; the backup keeps the
  original

The merge prompts before writing. Use `--yes` for scripts. Use
`--dry-run` to print the merged config without changing anything.

`--write` still refuses to overwrite an existing config and prints the snippet
for manual merging instead.

Merging requires `python3`; the rest of llm-launcher does not.

The generated provider looks like this:

```jsonc
{
  "$schema": "https://opencode.ai/config.json",
  "providers": {
    "local": {
      "name": "llama.cpp (local)",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": {
        "baseURL": "http://127.0.0.1:9931/v1"
      },
      "models": {
        "deep": {
          "name": "deep (Qwen3.8-27B-UD-IQ4_XS)",
          "modelID": "deep",
          "limit": { "context": 94208, "output": 8192 },
          "capabilities": {
            "tools": true,
            "input": ["text"],
            "output": ["text"]
          }
        },
        "fast": {
          "name": "fast (Qwen3.6-35B-A3B-UD-IQ4_XS)",
          "modelID": "fast",
          "limit": { "context": 131072, "output": 8192 },
          "capabilities": {
            "tools": true,
            "input": ["text"],
            "output": ["text"]
          }
        }
      }
    }
  }
}
```

OpenCode does not auto-discover custom OpenAI-compatible providers, so each
model is listed explicitly. The server still exposes `/v1/models` for clients
that do use discovery.

### API key

If `SERVER_API_KEY` is set, the generated provider uses
`LLM_LOCAL_API_KEY`:

```jsonc
"env": ["LLM_LOCAL_API_KEY"]
```

Export the key in the environment that launches OpenCode:

```bash
export LLM_LOCAL_API_KEY='your-key'
```

Start llm-launcher with the same `SERVER_API_KEY`.

### OpenCode notes

- Use `llm serve --all --no-tools`, not `llm agent`. OpenCode supplies its own
  tools; enabling llama-server's built-in tools creates a second, competing
  tool layer.
- `limit.context` comes from the active model profile, or from the global
  `CONTEXT_SIZE` when the model has no profile. Each named profile gets its own
  entry, for example `bonsai.92k`. llama.cpp reports the model's maximum
  context in `/v1/models`, not the configured value, so OpenCode needs this
  explicitly.
- Tool calling depends on the model's chat template and on `--jinja`, which is
  enabled by default in the current llama.cpp build.
- Changing models in OpenCode may trigger a load and unload cycle. This is
  normal in router mode.

## pi integration

pi (pi.dev) reads providers from `~/.pi/agent/models.json`. The launcher
generates the same provider for every alias:

```bash
llm models alias fast Qwen3.6-35B-A3B-UD-IQ4_XS.gguf
llm serve fast --background
llm pi merge
llm pi run fast
```

`llm pi run` resolves the model (aliases, partial names, and `@variant` work),
loads its profile, and execs `pi` with the matching model ID plus that profile's
`PI_ARGS`. Pi's own flags go after `--`:

```bash
llm pi run bonsai@52k
llm pi run fast -- --thinking high
llm pi run bonsai@52k --dry-run
```

Pi has no per-model tool settings in `models.json`, so tool changes have to come
from CLI flags. `PI_ARGS` keeps those flags in the model profile:

```bash
# config/profiles/Ternary-Bonsai-2.5-27B-PTQ1_0-mtp.52k.sh
PI_ARGS="--exclude-tools SubagentWorkflow,Agent,get_subagent_result,steer_subagent,subagent"
```

`llm pi config` prints a valid snippet without touching anything:

```bash
llm pi merge                   # merge into ~/.pi/agent/models.json
llm pi config --merge --yes    # non-interactive
llm pi config --merge --dry-run
llm pi config --write          # write only if no models.json exists
llm pi config --output FILE    # write or merge at FILE
llm pi config --model NAME     # one model instead of all
llm pi config --reasoning      # mark models as supporting thinking
```

The generated provider looks like this:

```jsonc
{
  "$schema": "https://pi.dev/schemas/models.schema.json",
  "providers": {
    "local": {
      "name": "llama.cpp (local)",
      "baseUrl": "http://127.0.0.1:9931/v1",
      "api": "openai-completions",
      "apiKey": "llm-local",
      "models": [
        {
          "id": "fast",
          "name": "fast (Qwen3.6-35B-A3B-UD-IQ4_XS)",
          "input": ["text"],
          "contextWindow": 131072,
          "maxTokens": 8192
        }
      ]
    }
  }
}
```

Merge behavior matches the OpenCode integration: unrelated providers and
models are preserved, entries are merged by `id`, a timestamped backup is
created, and the write is atomic. `models` is an array in pi, not an object.

### API key

If `SERVER_API_KEY` is set, the provider uses `$LLM_LOCAL_API_KEY` and
`authHeader: true`:

```jsonc
"apiKey": "$LLM_LOCAL_API_KEY",
"authHeader": true
```

Export it in the environment that launches pi:

```bash
export LLM_LOCAL_API_KEY='your-key'
```

Otherwise a literal placeholder (`llm-local`) is written, because pi requires
a non-empty `apiKey` even when llama-server ignores it.

### pi notes

- `--reasoning` adds `"reasoning": true` to every model. Leave it off unless
  the model's chat template emits thinking content that pi should display.
- `PI_REASONING=true` in a model profile adds `"reasoning": true` and a
  `thinkingLevelMap` (`off` -> `none`, plus `minimal` through `max`) only for
  that model profile. Use it for servers that accept `reasoning_effort`, such
  as the PolyStrata Inkling profiles. The map is regenerated by `llm pi merge`.
- `maxTokens` defaults to `PI_MAX_OUTPUT` (8192) and is clamped to a quarter of
  the model's context window.
- pi reads `models.json` at startup, so rerun `llm pi merge` after changing
  aliases or profiles.
- pi resolves its agent directory from `PI_CODING_AGENT_DIR` when that is set;
  `llm pi` writes to the same location.

## Agent mode

`llm agent` starts the server with llama.cpp's built-in file tools and opens
the Web UI:

```bash
llm agent
llm agent --workspace ~/projects/my-app
llm agent --shell                 # also allow shell commands
llm agent --sandbox docker:ubuntu # run tools in a container
llm agent --mcp config/mcp.example.json
```

By default the agent can read files, search with glob/grep, write files, and
edit files. Shell execution is opt-in.

> **Security:** `--agent`/`--tools` grant file read/write access. The server
> binds to loopback by default. Set `SERVER_API_KEY` before binding to a
> non-loopback address.

MCP servers can add tools. See `config/mcp.example.json`.

## Configuration

- `config/config.sh` contains defaults and is never edited by the tools.
- `config/config.local.sh` contains your settings and is gitignored.
- Set values with `llm config set KEY VALUE` or edit them through
  `llm config edit`.
- Per-model overrides live in `config/profiles/<model>.sh`, and named profiles
  in `config/profiles/<model>.<variant>.sh` (gitignored; see
  `config/profiles/example.sh`). Manage them with `llm models config`.
- Model aliases are stored as `MODEL_ALIASES="alias=model,..."` in the local
  config. Prefer `llm models alias <alias> <model>` over editing the string by
  hand.

Useful keys:

```text
DEFAULT_MODEL  MODEL_DIR       LLAMA_BIN        LLAMA_SERVER_BIN
MEMORY_DIR     MEMORY_FILE     MEMORY_ENABLED
CONTEXT_SIZE   NGL             THREADS          FLASH_ATTN
DEVICE         SPLIT_MODE      TENSOR_SPLIT     MAIN_GPU
SERVER_HOST    SERVER_PORT     SERVER_API_KEY
SERVER_TOOLS   AGENT_WORKSPACE MCP_CONFIG
SERVER_MODELS_MAX  SERVER_MEMORY_MARGIN  SERVER_START_TIMEOUT
MODEL_ALIASES  OPENCODE_PROVIDER_ID  OPENCODE_MAX_OUTPUT
PI_PROVIDER_ID  PI_MAX_OUTPUT
```

Environment overrides are available for temporary changes:
`LLM_MODEL`, `LLM_CTX`, `LLM_NGL`, `LLM_DEVICE`, `LLM_SPLIT`,
`LLM_TENSOR_SPLIT`, `LLM_THREADS`, `LLM_TEMP`, `LLM_HOST`, `LLM_PORT`.

## Shell completion

```bash
# bash
llm completion bash > ~/.local/share/bash-completion/completions/llm

# zsh
llm completion zsh > "${fpath[1]}/_llm"
```

## Troubleshooting

```bash
llm health
```

This checks the configuration, llama.cpp binaries, models, devices, GPU split
settings, memory file, server/agent paths, and fzf. Also run:

```bash
llm config check
llm devices
llm serve status
llm serve logs
```

If a port is already occupied, `llm serve` refuses to start rather than
attaching to an unrelated process. Stale PID files are detected and removed
automatically. Use `llm serve --port <port>` to run another instance on a
different port.

Re-run `./setup.sh` if a path or build is missing.

## Notes

Backend selection is per build. Switching backends reuses the same
`llama.cpp/build` directory; use `./setup.sh --fresh` if CMake keeps stale
settings.

Device selection depends on the built backend. A CPU-only build reports no
devices, so `llm devices` will be empty.
