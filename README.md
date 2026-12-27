# dotfiles

Personal dotfiles managed by [chezmoi](https://www.chezmoi.io/).

The repository manages:

- shell environment and prompt fragments;
- Git identity, defaults, and global ignore rules;
- Readline, tmux, and Neovim configuration;
- ccache and GDB configuration for LLVM worktrees;
- Claude Code, Codex, pi, Antigravity CLI (`agy`), and acpx settings;
- local Linux nginx LLM gateway proxy config and tests (`~/proot/nginx`);
- agent skills shared by Claude Code, Codex, pi, and `agy`.

The ccache, GDB, Git, and coding agent templates render absolute paths from
the home directory chezmoi applies to.

## Per-Machine Settings

Values that differ between machines live in that machine's
`~/.config/chezmoi/chezmoi.toml`, which is not part of this repository:

```toml
[data]
    llmProxyBaseUrl = "http://<host>:<port>"
    agentReasoningEffort = "high"
    claudeModel = "opus[1m]"
    piDefaultProvider = "amd-openai-dvue"
    piDefaultModel = "GPT-6.2-Sol"
    agyModel = "Gemini 4 Neon"
    nginxListenAddress = "127.0.0.1:30101"
    llmGatewayKey = ""
    deepseekApiKey = ""
    gitName = "<name>"
    gitEmail = "<address>"
    gitProxy = "http://<host>:<port>"

[data.gitIncludeIf]
    "hasconfig:remote.*.url:git@<ssh-host-alias>:**/*" = "<path to a gitconfig>"
```

| Key | Used by |
| --- | --- |
| `llmProxyBaseUrl` | The LLM gateway proxy for Claude Code, Codex, pi, and AGY, before the API route. A trailing slash is optional. |
| `agentReasoningEffort` | Claude Code, Codex, pi, and AGY default to `high`. Select a level supported by all configured models. |
| `claudeModel` | Claude Code's model or alias. Defaults to `opus[1m]`. Apply sets the effort for that model and updates existing per-model effort settings. |
| `piDefaultProvider`, `piDefaultModel` | With a gateway, each apply restores the startup provider and exact model ID. The defaults are `amd-openai-dvue` and `GPT-6.2-Sol`. |
| `agyModel` | Native Gemini display name without the effort suffix. Defaults to `Gemini 4 Neon`. |
| `nginxListenAddress` | Optional listen address and port for the local Linux nginx proxy. If omitted, nginx listens on `127.0.0.1` at the port from `llmProxyBaseUrl`, or 30101 when the URL has no port. |
| `llmGatewayKey` | Optional AMD APIM subscription key for the local Linux nginx proxy (`~/proot/nginx/conf`). Unset or empty leaves `~/proot/nginx` unmanaged. Set only in machine-local `chezmoi.toml` (`chmod 600`), never in this repository. |
| `deepseekApiKey` | Optional official DeepSeek API key for pi. A nonempty value adds the `deepseek` provider and includes its models in pi's scope; omitted, empty, or whitespace-only values add nothing. |
| `gitName`, `gitEmail` | `~/.gitconfig`'s `user.name` and `user.email`. There is no default: each is written only when set and non-empty. |
| `gitProxy` | `~/.gitconfig`'s `http.proxy`, such as `http://127.0.0.1:7890`, which git uses for both HTTP and HTTPS remotes. Unset or empty, none is written. |
| `gitIncludeIf` | `~/.gitconfig`'s `[includeIf]` sections: each key is a condition, each value the file to include when it holds. They come last, so an included `user.name` or `user.email` overrides `gitName` or `gitEmail`. Unset, none are written. |
| `msys2` | When true, only what MSYS2 uses is managed: the bash, zsh, and tmux setup, Git, ccache, Neovim, and GDB; see [Windows](#windows). Other per-machine keys, such as the Git identity, go in the same config. |

When `llmProxyBaseUrl` is unset or empty, Claude Code, Codex, and AGY default to
`http://127.0.0.1:30101`. Pi's `models.json` is left unmanaged when neither a
nonempty `llmProxyBaseUrl` nor `deepseekApiKey` is configured. On existing
machines, use `llmProxyBaseUrl` in place of `codexProxyBaseUrl`, `piProxyBaseUrl`,
or `agyProxyBaseUrl`.

Codex appends routes to `llmProxyBaseUrl`, with providers
`amd_llm` (`/OpenAI/`), `amd_llm_dvue` (`/OpenAI-dvue/`, the default), and
`amd_llm_pdue` (`/OpenAI-pdue/`). The pinned routes select deployment instances
while Codex uses canonical model names and its bundled model metadata.
Configure these Nginx routes at the chosen proxy before using Codex on a fresh
machine. Nginx injects the gateway subscription key for all three Codex routes.

Pi discovers GPT models on the same three OpenAI routes. The discovery and
Responses API patterns accept mixed-case GPT prefixes. Compaction overrides
use exact, case-sensitive `provider/modelId` keys. When adding a model, check
the gateway's context length and add its ID to the appropriate reserve list
in `private_dot_pi/private_agent/modify_settings.json`. A reserve of 778,000
leaves 272,000 tokens before compaction on a 1,050,000-token model.

Claude Code uses `/Anthropic` with a dummy API key. Nginx supplies the
gateway subscription key. Avoid exporting `ANTHROPIC_CUSTOM_HEADERS` or
`CLAUDE_CODE_EFFORT_LEVEL` in the parent shell because the client inherits them.

After changing the machine's `llmProxyBaseUrl` or `agentReasoningEffort`, apply
the agent configs.

```sh
chezmoi apply ~/.claude/settings.json ~/.codex/config.toml ~/.pi/agent/{models,settings}.json
```

To enable official DeepSeek, set `deepseekApiKey` only in the machine-local
chezmoi config, never in this repository. Pi uses `https://api.deepseek.com`
and its built-in DeepSeek model catalog; the gateway URL and default model
stay unchanged. DeepSeek also works without an LLM gateway. Apply both pi files,
then restart pi to rebuild its model scope:

```sh
chmod 600 ~/.config/chezmoi/chezmoi.toml
chezmoi apply ~/.pi/agent/models.json ~/.pi/agent/settings.json
```

The rendered `models.json` is owner-only because it can contain this key.

## Antigravity CLI on Linux

Chezmoi always manages the Linux launcher at `~/.local/bin/agy` and the
settings at `~/.gemini/antigravity-cli/settings.json`. Install the native AGY
binary at `~/.local/lib/antigravity/agy`. If it is already installed at
`~/.local/bin/agy`, move it before applying the launcher. The settings select
the native Gemini provider, the model with its effort suffix, and the
`always-proceed` tool policy. The template preserves workspace trust.

The launcher sets `GOOGLE_GEMINI_BASE_URL` to `llmProxyBaseUrl` followed by
`/amd-llm-api/Antigravity`, and sets a dummy `GEMINI_API_KEY` for AGY alone.
The proxy's `/amd-llm-api/Antigravity/` route translates Gemini's
`/v1beta/` paths to `/VertexGen/v1/` and converts streamed JSON into the
server-sent events the Gemini client expects. The proxy supplies the real key.

```sh
chezmoi apply ~/.local/bin/agy ~/.gemini/antigravity-cli/settings.json
```

## Antigravity CLI on Windows

Install `Google.AntigravityCLI` with WinGet and keep `~/.local/bin` ahead of
WinGet's `Links` directory on `PATH`. In the native Windows chezmoi profile,
apply the launchers (`agy` for Git Bash and `agy.ps1` for PowerShell), AGY
settings, and ACPX config:

```powershell
chezmoi apply "$HOME/.local/bin/agy" "$HOME/.local/bin/agy.ps1" `
  "$HOME/.gemini/antigravity-cli/settings.json" "$HOME/.acpx/config.json"
```

Both launchers call WinGet's `agy.exe` directly and set the same gateway URL
and dummy key as the Linux launcher. ACPX sets those variables on its Windows
`agy acp` process without changing the agent command. Use Git Bash or
PowerShell for the proxy; bare `agy` in Command Prompt finds WinGet's binary
and does not use the launchers. Chezmoi sets `modelProvider` to `gemini` and
preserves the other native Antigravity settings, including tool permissions
and workspace trust.

## Agent Skills

`.chezmoidata/skills.yaml` lists the skills for Claude Code, Codex, pi, and
Antigravity CLI (`agy`) by GitHub source. On `chezmoi apply`, the
[skills CLI](https://github.com/vercel-labs/skills) (`npx skills`, Node.js 22.20
or later) installs them into `~/.agents/skills`, which Codex and pi read. It
also links them into `~/.claude/skills` and `agy`'s global
`~/.gemini/config/skills`. To add or drop a skill, edit the list and apply.
Without `npx` on `PATH`, apply warns once and installs them on the first apply
that has it.

The skill directories `~/.agents/skills`, `~/.claude/skills`,
`~/.codex/skills`, and `~/.pi/agent/skills` are exact. Unlisted skills show in
`chezmoi status` and `chezmoi diff` as deletions (`D`) and are removed on apply,
including hand-made skills. A skill the
skills CLI installed is removed through `npx skills remove` first, so
`npx skills update` does not bring it back; without `npx`, apply stops instead.
This also removes the links in `agy`'s global directory. Hand-installed `agy`
skills can live alongside those links.
So a skill used only for a while, such as `amdgpu-isa-builder` for a rebuild of
the amd-gpu-isa skill, goes in the list for that while. Codex's bundled skills
in `~/.codex/skills/.system` are left alone.

Each source is pinned to a full commit, so every machine gets the same
reviewed version, and `npx skills update` leaves the skills there. To update a
source, set its `commit` to a newer one, such as the output of
`git ls-remote https://github.com/<source> HEAD`, review the change, and apply.
A source marked `submodules: false`, such as the ROCm/rocm-systems monorepo
with its profiling skills, is cloned without its git submodules.

Claude Code and pi enable only the managed plugins and
packages, and every Codex plugin, one Codex bundles or one added with
`codex plugin add`, is kept but disabled. superpowers and ponytail come as
skills alone, without superpowers' SessionStart hook, which loaded
`using-superpowers` into every session, or ponytail's pi extension, which added
its mode to every pi system prompt; their skills run when the model picks one
or it is called. The plugins and packages the skills replaced, and the dropped
i-have-adhd plugin with the always-on block it wrote into `~/.claude/CLAUDE.md`
and the agents' `AGENTS.md`, are removed on each apply until none are left.

## Windows

The Claude Code, Codex, and pi settings are `modify_` templates rather than
scripts, so they need no shell. The scripts in `.chezmoiscripts` are bash, which
Windows cannot run by itself; point chezmoi at Git Bash in
`~/.config/chezmoi/chezmoi.toml`:

```toml
[interpreters.sh]
    command = "C:/Program Files/Git/bin/bash.exe"
```

Git Bash's `$HOME` is the Windows profile, the same home chezmoi applies to.

The Windows profile also gets Git, and Neovim and ccache under
`%LOCALAPPDATA%`, where their native Windows builds look:
`AppData/Local/nvim/init.lua`, vim-plug under `AppData/Local/nvim-data`, and
`AppData/Local/ccache/ccache.conf`, rendered from the same sources as their
`~/.config` counterparts.

MSYS2 keeps its own home, `/home/<user>` under the MSYS2 root. The bash, zsh,
and tmux setup and GDB go there rather than to the Windows profile, along with
their own Git, ccache, and Neovim. Apply them through a second config,
`~/.config/chezmoi/msys2.toml`:

```toml
destDir = "C:/msys64/home/<user>"

[data]
    msys2 = true
    gitName = "<name>"
    gitEmail = "<address>"
```

```sh
chezmoi -c ~/.config/chezmoi/msys2.toml diff
chezmoi -c ~/.config/chezmoi/msys2.toml apply
```

Everything else, scripts included, is ignored under that config; the main
config leaves those files out of the Windows profile. MSYS2's Neovim and ccache
are native Windows builds too, so MSYS2 login shells set `XDG_CONFIG_HOME`,
`XDG_DATA_HOME`, and `CCACHE_CONFIGPATH` to point them at this home: config in
`~/.config`, and vim-plug under `~/.local/share/nvim-data`. ccache keeps its one
cache under `%LOCALAPPDATA%`.

The Git template adds the Git LFS filter when chezmoi finds `git-lfs` on its
own `PATH`, which on Windows is the Windows one. MSYS2's Git needs `git-lfs` on
its `PATH` as well, or LFS repositories fail there: such as
`mingw-w64-ucrt-x86_64-git-lfs`, which the UCRT64 shell puts on `PATH`.

## Fresh Machine

Install chezmoi, then initialize and apply the repository:

```sh
chezmoi init --apply git@github.com:lijinpei-amd/dotfiles.git
```

The repository is public, so HTTPS also works:

```sh
chezmoi init --apply https://github.com/lijinpei-amd/dotfiles.git
```

Bash's `~/.bash_profile` and `~/.bashrc`, plus zsh's `~/.zprofile` and
`~/.zshrc`, are managed directly. Bash login setup
lives in `~/.bash_profile`, which replaces `~/.profile`.

Removal markers keep retired startup files absent on every `chezmoi apply`:

| Target kept absent | Removal marker |
| --- | --- |
| `~/.bashenv` | `remove_dot_bashenv` |
| `~/.zshenv` | `remove_dot_zshenv` |
| `~/.zlogin` | `remove_dot_zlogin` |
| `~/.profile` | `remove_dot_profile` |
| `~/.bash_login` | `remove_dot_bash_login` |

| Shell startup | Managed script | Optional private script |
| --- | --- | --- |
| Interactive only | `~/.env_stow.sh` | `~/.env.sh` |
| Login only | `~/.env_login_stow.sh` | `~/.env_login.sh` |

Each managed script sources its corresponding private script after its own
settings. Shell startup files source only the managed scripts.

Interactive scripts load through `~/.zshrc` or `~/.bashrc`. Login scripts load
through `~/.zprofile` or `~/.bash_profile`. Interactive login shells load the
login pair before the interactive pair in both shells; noninteractive login
shells load only the login pair. Noninteractive,
non-login shells inherit exported environment variables without sourcing either
pair. `BASH_ENV` is not set.

## Daily Use

```sh
chezmoi edit ~/.codex/config.toml
chezmoi diff
chezmoi apply
chezmoi cd
git status
```

Commit and push changes from the shell opened by `chezmoi cd`. To pull and apply
the latest committed state on another machine:

```sh
chezmoi update
```

## Validation

From the source directory:

```sh
./tests/test_source_state.sh
python3 -m unittest tests.test_pi_providers
python3 -m unittest tests.test_shell_startup
```

Only intentional configuration belongs here. Private `~/.env.sh` and
`~/.env_login.sh`, Claude and Codex credentials, shell histories, caches,
sessions, project state, generated files, backups, and `~/.claude.json` are not
managed.
