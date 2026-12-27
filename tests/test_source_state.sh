#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
# Absolute, so tests can run chezmoi with a PATH that lacks it.
chezmoi_bin="$(command -v -- "${CHEZMOI:-chezmoi}")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/chezmoi-source-test.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT

test_home="$tmp/home"
mkdir -p "$test_home"

# chezmoi on Windows, run from MSYS2 or Git Bash, takes its home from
# USERPROFILE and renders native paths.
rendered_home="$test_home"
if command -v cygpath >/dev/null; then
    rendered_home="$(cygpath -m "$test_home")"
fi

cm() {
    LLM_GATEWAY_KEY="" HOME="$test_home" USERPROFILE="$rendered_home" \
        "$chezmoi_bin" \
        --source "$repo_root" \
        --destination "$test_home" \
        "$@"
}

# On Windows the shell and tmux files go to MSYS2's home through a config with
# msys2 set, and the Windows profile gets none of them; shell_cm stands in for
# that config, here applying to the same test home.
windows=false
[ "$(cm execute-template '{{ .chezmoi.os }}')" = windows ] && windows=true
shell_cm() {
    if $windows; then
        cm --override-data '{"msys2": true}' "$@"
    else
        cm "$@"
    fi
}

# Codex owns parts of config.toml at runtime; the modify_ template must enforce
# the managed keys and carry those sections through untouched.
mkdir -p "$test_home/.codex"
cat > "$test_home/.codex/config.toml" <<'TOML'
model = "stale-model"
model_catalog_json = "/stale/catalog.json"
notify = [
  "/seeded/notifier",
  "turn-ended",
]
web_search = "live"

[projects."/seeded/project"]
trust_level = "trusted"

[mcp_servers.node_repl]
command = "/seeded/node_repl"

[mcp_servers.node_repl.env]
SEEDED = "1"

[mcp_servers.stale]
url = "https://stale.invalid"

[windows]
sandbox = "elevated"

[features]
hooks = false
apps = false

[desktop]
codeFontSize = 13

[notice.model_migrations]
"old-model" = "new-model"

[marketplaces.superpowers-dev]
source_type = "local"
source = "/stale/superpowers"

[marketplaces.codex-owned]
source_type = "local"
source = "/seeded/marketplace"

[plugins."superpowers@superpowers-dev"]
enabled = false

[plugins."retired@superpowers-dev"]
enabled = true

[plugins."visualize@openai-bundled"]
enabled = true

[plugins."hand-added@elsewhere"]
enabled = true

[marketplaces.jinpei-skills]
source_type = "git"
source = "https://github.com/lijinpei-amd/skills.git"

[plugins."working-on-llvm@jinpei-skills"]
enabled = true

[marketplaces.i-have-adhd]
source_type = "git"
source = "https://github.com/ayghri/i-have-adhd.git"

[plugins."i-have-adhd@i-have-adhd"]
enabled = true
TOML

# Claude records model preferences at runtime; preserve them and unrelated env.
mkdir -p "$test_home/.claude"
cat > "$test_home/.claude/settings.json" <<'JSON'
{
  "env": {
    "KEEP_ME": "seeded-env",
    "ANTHROPIC_BASE_URL": "https://stale.invalid",
    "ANTHROPIC_CUSTOM_HEADERS": "stale-header",
    "CLAUDE_CODE_EFFORT_LEVEL": "xhigh",
    "CLAUDE_CODE_SHELL": "/bin/bash",
    "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"
  },
  "modelSettings": {
    "claude-opus-5-5": {"effortLevel": "xhigh", "other": true},
    "seeded-model": {"other": false}
  }
}
JSON

# pi rewrites settings.json the same way: it records the last-used model and
# changelog version itself, and writes no trailing newline.
mkdir -p "$test_home/.pi/agent"
printf '%s' '{
  "defaultModel": "seeded-model",
  "lastChangelogVersion": "9.9.9",
  "packages": ["stale-package"]
}' > "$test_home/.pi/agent/settings.json"

# Scripts call out to tools such as codex that the test does not provide.
retired_shell_targets=(
    "$test_home/.bash_login"
    "$test_home/.bashenv"
    "$test_home/.profile"
    "$test_home/.zlogin"
    "$test_home/.zshenv"
)
for target in "${retired_shell_targets[@]}"; do
    printf '%s\n' '# retired shell startup file' > "$target"
done

# The retired Codex publish guard.
mkdir -p "$test_home/.codex/hooks"
printf '%s\n' '{}' > "$test_home/.codex/hooks.json"
printf '%s\n' '#!/bin/bash' > "$test_home/.codex/hooks/confirm-publish.sh"

cm --force --no-tty apply --exclude=scripts
cm verify --exclude=scripts
test -z "$(cm status --exclude=scripts)"
if $windows; then
    for target in .bashrc .zshrc .tmux.conf .profile; do
        if cm managed --include=all | grep -Fxq "$target"; then
            echo "error: Windows profile manages $target" >&2
            exit 1
        fi
    done
    test -e "$test_home/.profile"
    shell_cm --force --no-tty apply --exclude=scripts
    shell_cm verify --exclude=scripts
fi

for target in "${retired_shell_targets[@]}"; do
    test ! -e "$target"
    printf '%s\n' '# recreated shell startup file' > "$target"
done
shell_cm --force --no-tty apply --exclude=scripts "${retired_shell_targets[@]}"
for target in "${retired_shell_targets[@]}"; do
    test ! -e "$target"
done

test ! -e "$test_home/README.md"
test ! -e "$test_home/tests"

test ! -e "$test_home/.codex/hooks.json"
test ! -e "$test_home/.codex/hooks"
test -x "$test_home/.tmux/name-session.sh"

jq empty "$test_home/.claude/settings.json"
python3 - "$test_home/.claude/settings.json" <<'PY'
import json, sys

settings = json.load(open(sys.argv[1]))
assert settings["env"]["ANTHROPIC_BASE_URL"] == (
    "http://127.0.0.1:30101/Anthropic"
)
assert settings["env"]["ANTHROPIC_API_KEY"] == "dummy"
assert settings["effortLevel"] == "high"
assert set(settings["env"]) == {"ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL", "KEEP_ME"}
assert settings["env"]["KEEP_ME"] == "seeded-env"
assert settings["modelSettings"] == {
    "opus[1m]": {"effortLevel": "high"},
    "claude-opus-5-5": {"effortLevel": "high", "other": True},
    "seeded-model": {"other": False},
}
# Skills come from the skills CLI, not plugins.
assert settings["extraKnownMarketplaces"] == {}, settings["extraKnownMarketplaces"]
for retired in ("jinpei-skills", "mattpocock", "anthropic-agent-skills",
                "superpowers-dev", "i-have-adhd"):
    assert not any(p.endswith("@" + retired) for p in settings["enabledPlugins"])
    assert retired not in settings["extraKnownMarketplaces"]
PY
python3 -c 'import sys, tomllib; tomllib.load(open(sys.argv[1], "rb"))' \
    "$test_home/.codex/config.toml"

for bash_startup in \
    "$test_home/.bash_profile" \
    "$test_home/.bashrc" \
    "$test_home/.env_stow.sh" \
    "$test_home/.env_login_stow.sh" \
    "$test_home/.tmux/name-session.sh"; do
    bash -n "$bash_startup"
done
for zsh_startup in "$test_home/.zprofile" "$test_home/.zshrc"; do
    zsh -n "$zsh_startup"
done

grep -Fq "excludesfile = $rendered_home/.gitignore" "$test_home/.gitconfig"
if git config --file "$test_home/.gitconfig" --get-regexp '^(user|includeif|http)\.' \
    >/dev/null || grep -Fxq '[user]' "$test_home/.gitconfig"; then
    echo "error: gitconfig has an identity, includeIf, or proxy with none configured" >&2
    exit 1
fi
# The Git identity is per machine. gitIncludeIf sections come after [user], so a
# matching include can still override gitName and gitEmail.
git_config="$tmp/gitconfig"
cm --override-data '{"gitName": "Home Name", "gitEmail": "home@example.test",
    "gitIncludeIf":
    {"hasconfig:remote.*.url:git@work-alias:**/*": "/work/gitconfig"}}' \
    cat "$test_home/.gitconfig" > "$git_config"
test "$(git config --file "$git_config" user.name)" = "Home Name"
test "$(git config --file "$git_config" user.email)" = home@example.test
test "$(git config --file "$git_config" \
    'includeIf.hasconfig:remote.*.url:git@work-alias:**/*.path')" = /work/gitconfig
test "$(grep '^\[' "$git_config" | tail -n1)" = \
    '[includeIf "hasconfig:remote.*.url:git@work-alias:**/*"]'
cm --override-data '{"gitProxy": "http://proxy.test:7890"}' \
    cat "$test_home/.gitconfig" > "$git_config"
test "$(git config --file "$git_config" http.proxy)" = http://proxy.test:7890
cm --override-data '{"gitEmail": "home@example.test"}' \
    cat "$test_home/.gitconfig" > "$git_config"
test "$(git config --file "$git_config" --get-regexp '^user\.')" = \
    'user.email home@example.test'
grep -Fq "base_dir = $rendered_home/development" \
    "$test_home/.config/ccache/ccache.conf"
grep -Fq "_development_root = \"$rendered_home/development\"" \
    "$test_home/.config/gdb/gdbinit"
python3 - "$test_home/.codex/config.toml" <<'PY'
import sys, tomllib

with open(sys.argv[1], "rb") as config_file:
    config = tomllib.load(config_file)
assert config["model"] == "gpt-6.2-sol", config["model"]
assert config["model_provider"] == "amd_llm_dvue", config["model_provider"]
assert config["tui"].get("alternate_screen") == "never", config["tui"]
assert "model_catalog_json" not in config
assert config["notify"] == ["/seeded/notifier", "turn-ended"], config
assert config["web_search"] == "live", config
assert config["windows"] == {"sandbox": "elevated"}, config
assert config["mcp_servers"]["node_repl"] == {
    "command": "/seeded/node_repl", "env": {"SEEDED": "1"},
}, config["mcp_servers"]
assert "stale" not in config["mcp_servers"], config["mcp_servers"]
assert config["desktop"] == {"codeFontSize": 13}, config
assert config["features"] == {
    "auth_elicitation": True, "hooks": True, "memories": True, "apps": False,
}, config["features"]
routes = {
    "amd_llm": "OpenAI",
    "amd_llm_dvue": "OpenAI-dvue",
    "amd_llm_pdue": "OpenAI-pdue",
}
assert set(config["model_providers"]) == set(routes)
for provider_id, route in routes.items():
    provider = config["model_providers"][provider_id]
    assert provider["name"] == route, provider
    assert provider["base_url"] == f"http://127.0.0.1:30101/{route}/", provider
    assert provider["wire_api"] == "responses", provider
    assert provider["supports_websockets"] is False, provider
    assert "env_http_headers" not in provider, provider
PY
test ! -e "$test_home/.codex/amd-pinned-models.json"
if grep -Fq 'stale-model' "$test_home/.codex/config.toml"; then
    echo "error: Codex config kept a stale managed key" >&2
    exit 1
fi
grep -Fq '[projects."/seeded/project"]' "$test_home/.codex/config.toml"
grep -Fq '"old-model" = "new-model"' "$test_home/.codex/config.toml"
if grep -Fq '/stale/superpowers' "$test_home/.codex/config.toml"; then
    echo "error: Codex config kept a stale superpowers-dev marketplace" >&2
    exit 1
fi
for retired in jinpei-skills superpowers-dev i-have-adhd; do
    if grep -Fq "$retired" "$test_home/.codex/config.toml"; then
        echo "error: Codex config kept the retired $retired plugins" >&2
        exit 1
    fi
done
python3 - "$test_home/.codex/config.toml" <<'PY'
import sys, tomllib
config = tomllib.load(open(sys.argv[1], "rb"))
assert config["model_reasoning_effort"] == "high"
plugins = config["plugins"]
# Other plugins stay, disabled: skills come only from the skills CLI.
assert plugins == {
    "visualize@openai-bundled": {"enabled": False},
    "hand-added@elsewhere": {"enabled": False},
}, plugins
assert config["marketplaces"] == {
    "codex-owned": {"source_type": "local", "source": "/seeded/marketplace"},
}, config["marketplaces"]
PY

pi_settings="$test_home/.pi/agent/settings.json"
test "$(jq -r .defaultThinkingLevel "$pi_settings")" = high
test "$(jq -r .defaultModel "$pi_settings")" = seeded-model
test "$(jq -r .lastChangelogVersion "$pi_settings")" = 9.9.9
for retired in git:github.com/lijinpei-amd/skills git:github.com/DietrichGebert/ponytail \
    https://github.com/ayghri/i-have-adhd; do
    if jq -e --arg p "$retired" '.packages | index($p)' "$pi_settings" >/dev/null; then
        echo "error: pi settings kept the retired $retired package" >&2
        exit 1
    fi
done
test "$(jq -c .skills "$pi_settings")" = "[]"
jq -e '.packages | any(type == "object" and
    .source == "git:github.com/lijinpei/pi-extensions@feat/models-discovery-catalog-and-tests")' \
    "$pi_settings" >/dev/null
if jq -e '.packages | index("stale-package")' "$pi_settings" >/dev/null; then
    echo "error: pi settings kept a stale managed key" >&2
    exit 1
fi
test "$(tail -c1 "$pi_settings")" = "}"

for settings_file in "$test_home/.claude/settings.json" "$pi_settings"; do
    python3 - "$settings_file" <<'PY'
import json, sys
from pathlib import Path

path = Path(sys.argv[1])
settings = json.loads(path.read_bytes())
reordered = dict(reversed(settings.items()))
path.write_bytes((json.dumps(reordered) + "\n").encode())
PY
    cm cat "$settings_file" > "$tmp/rendered-settings.json"
    cmp "$settings_file" "$tmp/rendered-settings.json"
done

# models.json needs the machine-local llmProxyBaseUrl; without it the file is
# left alone rather than failing the whole apply.
test ! -e "$test_home/.pi/agent/models.json"
for proxy_url in http://proxy.test:1 http://proxy.test:1/; do
    proxy_data=$(jq -cn --arg url "$proxy_url" \
        '{llmProxyBaseUrl: $url, agentReasoningEffort: "medium", claudeModel: "sonnet"}')
    cm --override-data "$proxy_data" cat "$test_home/.claude/settings.json" \
        > "$tmp/claude-settings.json"
    python3 - "$tmp/claude-settings.json" <<'PY'
import json, sys

settings = json.load(open(sys.argv[1]))
assert settings["env"]["ANTHROPIC_BASE_URL"] == (
    "http://proxy.test:1/Anthropic"
)
assert settings["effortLevel"] == "medium"
assert settings["model"] == "sonnet"
assert settings["modelSettings"]["sonnet"]["effortLevel"] == "medium"
assert settings["modelSettings"]["claude-opus-5-5"]["effortLevel"] == "medium"
PY
    cm --override-data "$proxy_data" cat "$test_home/.codex/config.toml" \
        > "$tmp/codex-config.toml"
    python3 - "$tmp/codex-config.toml" <<'PY'
import sys, tomllib

config = tomllib.load(open(sys.argv[1], "rb"))
assert config["model_reasoning_effort"] == "medium"
providers = config["model_providers"]
assert {key: value["base_url"] for key, value in providers.items()} == {
    "amd_llm": "http://proxy.test:1/OpenAI/",
    "amd_llm_dvue": "http://proxy.test:1/OpenAI-dvue/",
    "amd_llm_pdue": "http://proxy.test:1/OpenAI-pdue/",
}, providers
PY
    cm --override-data "$proxy_data" cat "$pi_settings" |
        jq -e '.defaultThinkingLevel == "medium" and .defaultModel == "GPT-6.2-Sol"' >/dev/null
    cm --override-data "$proxy_data" cat "$test_home/.pi/agent/models.json" \
        > "$tmp/pi-models.json"
    python3 - "$tmp/pi-models.json" <<'PY'
import json, sys

providers = json.load(open(sys.argv[1]))["providers"]
assert {key: value["baseUrl"] for key, value in providers.items()} == {
    "amd-openai": "http://proxy.test:1/OpenAI/",
    "amd-openai-dvue": "http://proxy.test:1/OpenAI-dvue/",
    "amd-openai-pdue": "http://proxy.test:1/OpenAI-pdue/",
    "amd-anthropic": "http://proxy.test:1/Anthropic/",
    "amd-gemini": "http://proxy.test:1/amd-llm-api/Unified/v1/",
}, providers
gemini = providers["amd-gemini"]
assert gemini["api"] == "openai-completions", gemini
assert gemini["discoverModels"] is True, gemini
assert gemini["modelIdRegex"] == "^gemini-", gemini
assert gemini["metadataUrl"] == "https://models.dev/api.json", gemini
assert gemini["metadataProvider"] == "google", gemini
assert "modelOverrides" not in gemini, gemini
PY
done

# Linux manages AGY even without a configured gateway, using the shared fallback.
agy_settings="$test_home/.gemini/antigravity-cli/settings.json"
agy_launcher="$test_home/.local/bin/agy"
if [ "$(cm execute-template '{{ .chezmoi.os }}')" = linux ]; then
    if ! test -f "$agy_settings" || ! test -x "$agy_launcher"; then
        echo 'Linux AGY settings and launcher must be managed without proxy opt-in' >&2
        exit 1
    fi
    mkdir -p "$test_home/.local/lib/antigravity"
    cat > "$test_home/.local/lib/antigravity/agy" <<'SH'
#!/bin/sh
test "$GEMINI_API_KEY" = dummy &&
test "$GOOGLE_GEMINI_BASE_URL" = "$AGY_EXPECTED_URL" &&
test "$#" = 2 && test "$1" = -p && test "$2" = "two words"
SH
    chmod +x "$test_home/.local/lib/antigravity/agy"
    HOME="$test_home" AGY_EXPECTED_URL=http://127.0.0.1:30101/amd-llm-api/Antigravity \
        "$agy_launcher" -p "two words"
    printf '%s\n' '{"trustedWorkspaces":["/project"],"model":"Gemini 4 Neon (XHigh)"}' > "$agy_settings"
    agy_data='{"llmProxyBaseUrl":"http://proxy.test:2/"}'
    cm --override-data "$agy_data" --force apply --exclude=scripts,externals "$agy_settings" "$agy_launcher"
    cm --override-data "$agy_data" verify "$agy_settings" "$agy_launcher"
    jq -e '.model == "Gemini 4 Neon (High)" and .modelProvider == "gemini" and
        .toolPermission == "always-proceed" and .trustedWorkspaces == ["/project"]' "$agy_settings" >/dev/null
    cm --override-data '{"agyModel":"Gemini 4 Hydrogen","agentReasoningEffort":"xhigh"}' \
        cat "$agy_settings" | jq -e '.model == "Gemini 4 Hydrogen (XHigh)"' >/dev/null
    HOME="$test_home" AGY_EXPECTED_URL=http://proxy.test:2/amd-llm-api/Antigravity \
        "$agy_launcher" -p "two words"
    cm --force apply --exclude=scripts,externals "$agy_launcher"
elif $windows; then
    agy_ps1="$test_home/.local/bin/agy.ps1"
    agy_data='{"llmProxyBaseUrl":"http://proxy.test:2/"}'
    mkdir -p "$(dirname "$agy_settings")"
    printf '%s\n' '{"modelProvider":"google","toolPermission":"ask","trustedWorkspaces":["C:/project"]}' > "$agy_settings"
    cm --override-data "$agy_data" --force apply --exclude=scripts,externals \
        "$agy_settings" "$agy_launcher" "$agy_ps1" "$test_home/.acpx/config.json"
    node -e '
        const assert = require("node:assert/strict");
        assert.deepEqual(require(process.argv[1]), {
            modelProvider: "gemini", toolPermission: "ask", trustedWorkspaces: ["C:/project"],
        });
    ' "$(cygpath -w "$agy_settings")"

    # Use a native executable to check the environment, arguments, and exit status.
    agy_appdata="$tmp/agy appdata"
    mkdir -p "$agy_appdata/Microsoft/WinGet/Links"
    cp -- "$(command -v node.exe)" "$agy_appdata/Microsoft/WinGet/Links/agy.exe"
    cat > "$tmp/check-agy.cjs" <<'JS'
const assert = require('node:assert/strict');
assert.equal(process.env.GEMINI_API_KEY, 'dummy');
assert.equal(process.env.GOOGLE_GEMINI_BASE_URL, 'http://proxy.test:2/amd-llm-api/Antigravity');
assert.deepEqual(process.argv.slice(2), ['-p', 'two words & more | "quoted"']);
process.exit(23);
JS
    check_agy() {
        local status=0
        LOCALAPPDATA="$(cygpath -w "$agy_appdata")" "$@" || status=$?
        test "$status" = 23
    }
    agy_prompt='two words & more | "quoted"'
    check_agy "$agy_launcher" "$(cygpath -w "$tmp/check-agy.cjs")" -p "$agy_prompt"
    AGY_WRAPPER="$(cygpath -w "$agy_ps1")" AGY_CHECK="$(cygpath -w "$tmp/check-agy.cjs")" \
        AGY_PROMPT="$agy_prompt" check_agy pwsh -NoProfile -Command '
        $env:GEMINI_API_KEY = "parent"
        & $env:AGY_WRAPPER $env:AGY_CHECK -p $env:AGY_PROMPT
        if ($env:GEMINI_API_KEY -ne "parent") { throw "Launcher leaked the dummy key" }
        exit $LASTEXITCODE
    '
    node -e '
        const assert = require("node:assert/strict");
        const { agents } = require(process.argv[1]);
        for (const name of ["agy", "antigravity"]) {
            assert.deepEqual(agents[name], {
                argv: ["agy", "acp"],
                env: { GEMINI_API_KEY: "dummy", GOOGLE_GEMINI_BASE_URL: "http://proxy.test:2/amd-llm-api/Antigravity" },
            });
        }
    ' "$(cygpath -w "$test_home/.acpx/config.json")"
    cm --force apply --exclude=scripts,externals "$agy_launcher" "$agy_ps1" "$test_home/.acpx/config.json"
else
    test ! -e "$agy_settings"
    test ! -e "$agy_launcher"
fi

skills_cli="$(cm execute-template '{{ .skillsCli }}')"
read -r -a listed_skills <<< \
    "$(cm execute-template '{{ range .agentSkills }}{{ join " " .skills }} {{ end }}')"
listed="${listed_skills[0]}"
last_listed="${listed_skills[${#listed_skills[@]} - 1]}"

# The skill directories are exact_ and ignore the listed skills, so chezmoi
# status shows every other entry as one to delete, apply deletes it, and
# Codex's bundled .system skills are left alone.
mkdir -p "$test_home/.agents/skills/$listed/references" \
    "$test_home/.agents/skills/stray-dir" \
    "$test_home/.codex/skills/.system/imagegen" \
    "$test_home/.codex/skills/stray-codex"
ln -s "../../.agents/skills/$listed" "$test_home/.claude/skills/$listed"
ln -s ../../.agents/skills/stray-dir "$test_home/.claude/skills/stray-link"
test "$(cm status --exclude=scripts)" = "$(printf ' D %s\n' \
    .agents/skills/stray-dir .claude/skills/stray-link .codex/skills/stray-codex)"
cm --force --no-tty apply --exclude=scripts
test -z "$(cm status --exclude=scripts)"
test -d "$test_home/.agents/skills/$listed/references"
test -e "$test_home/.claude/skills/$listed"
test -d "$test_home/.codex/skills/.system/imagegen"
test ! -e "$test_home/.agents/skills/stray-dir"
test ! -L "$test_home/.claude/skills/stray-link"
test ! -e "$test_home/.codex/skills/stray-codex"

# The skill scripts render and run against the test home with a controlled
# PATH: $tmp/minbin holds only rm, cat, grep, and sed, and $tmp/bin holds stubs
# for npx, node, and claude that record their arguments.
mkdir -p "$tmp/minbin" "$tmp/bin"
for tool in rm cat grep sed; do
    ln -s "$(command -v "$tool")" "$tmp/minbin/$tool"
done
for tool in npx node claude; do
    printf '#!/bin/sh\necho "$*" >> "%s/%s-args"\n' "$tmp" "$tool" > "$tmp/bin/$tool"
    chmod +x "$tmp/bin/$tool"
done
stubs="$tmp/bin:$tmp/minbin"
render_script() { # name path
    PATH="$2" XDG_STATE_HOME="" cm execute-template \
        < "$repo_root/.chezmoiscripts/$1" > "$tmp/script.sh"
}
run_script() { # name path
    render_script "$@"
    HOME="$test_home" XDG_STATE_HOME="" PATH="$2" "$BASH" "$tmp/script.sh" \
        2> "$tmp/stderr"
}
renders_empty() { # name path
    render_script "$@"
    ! grep -q '[^[:space:]]' "$tmp/script.sh"
}

# With nothing to remove, the prune and retire scripts render empty, so
# chezmoi status and diff stay clean.
renders_empty run_before_skills-prune.sh.tmpl "$stubs"
renders_empty run_before_retire-skill-plugins.sh.tmpl "$stubs"
lock="$test_home/.agents/.skill-lock.json"
printf '{"version": 3, "skills": {"%s": {}}}' "$listed" > "$lock"
renders_empty run_before_skills-prune.sh.tmpl "$stubs"

# A skill the lock tracks but the list lacks is removed through the skills
# CLI, so `npx skills update` cannot reinstall it; without npx the script fails,
# stopping the apply before chezmoi deletes the folder.
printf '{"version": 3, "skills": {"%s": {}, "stray-tracked": {}}}' "$listed" \
    > "$lock"
run_script run_before_skills-prune.sh.tmpl "$stubs"
test "$(cat "$tmp/npx-args")" = "-y $skills_cli remove --global --yes stray-tracked"
if run_script run_before_skills-prune.sh.tmpl "$tmp/minbin"; then
    echo "error: the prune script passed without npx" >&2
    exit 1
fi
grep -Fq 'stray-tracked' "$tmp/stderr"
rm -- "$lock" "$tmp/npx-args"

# The install script adds each source's listed skills to all four agents,
# then fails while a listed skill is missing from a required directory, as
# when the stub npx installs nothing, and without npx warns instead.
agy_skills="$test_home/.gemini/config/skills"
mkdir -p "$agy_skills"
for name in "${listed_skills[@]}"; do
    [ "$name" = "$last_listed" ] && continue
    mkdir -p "$test_home/.agents/skills/$name"
    touch "$test_home/.agents/skills/$name/SKILL.md"
    ln -sfn "../../.agents/skills/$name" "$test_home/.claude/skills/$name"
    ln -sfn "../../../.agents/skills/$name" "$agy_skills/$name"
done
if run_script run_onchange_after_skills-install.sh.tmpl "$stubs"; then
    echo "error: the install script passed with $last_listed missing" >&2
    exit 1
fi
grep -Fq "not installed: $last_listed." "$tmp/stderr"
test "$(cat "$tmp/npx-args")" = "$(cm execute-template \
    '{{ range $source, $pin := .agentSkills }}-y {{ $.skillsCli }} add {{ $source }}@{{ $pin.commit }} --global --agent claude-code codex pi antigravity-cli --yes --skill {{ join " " $pin.skills }}{{ "\n" }}{{ end }}')"
mkdir -p "$test_home/.agents/skills/$last_listed"
touch "$test_home/.agents/skills/$last_listed/SKILL.md"
ln -s "../../.agents/skills/$last_listed" "$test_home/.claude/skills/$last_listed"
if run_script run_onchange_after_skills-install.sh.tmpl "$stubs"; then
    echo "error: the install script passed with $last_listed missing from Antigravity CLI" >&2
    exit 1
fi
grep -Fq "not installed: $last_listed." "$tmp/stderr"
ln -s "../../../.agents/skills/$last_listed" "$agy_skills/$last_listed"
run_script run_onchange_after_skills-install.sh.tmpl "$stubs"
run_script run_onchange_after_skills-install.sh.tmpl "$tmp/minbin"
grep -Fq 'npx is not on PATH' "$tmp/stderr"
# A source marked submodules: false is added with submodule.active matching
# no path, so the CLI's `git submodule update --init` clones none; others keep
# their submodules.
cm --override-data '{"agentSkills": {"anthropics/skills": {"submodules": false}}}' \
    execute-template < "$repo_root/.chezmoiscripts/run_onchange_after_skills-install.sh.tmpl" \
    > "$tmp/script.sh"
grep -B2 -F 'add anthropics/skills@' "$tmp/script.sh" | grep -Fq 'GIT_CONFIG_KEY_0=submodule.active'
grep -B2 -F 'add mattpocock/skills@' "$tmp/script.sh" > "$tmp/mattpocock"
if grep -Fq 'GIT_CONFIG' "$tmp/mattpocock"; then
    echo "error: the install script skipped submodules of an unmarked source" >&2
    exit 1
fi
# Each source is pinned to a full commit: the CLI would take a short one for a
# skill name, so the install script refuses to render with one.
if cm --override-data '{"agentSkills": {"anthropics/skills": {"commit": "e4bb5d9"}}}' \
    execute-template < "$repo_root/.chezmoiscripts/run_onchange_after_skills-install.sh.tmpl" \
    > /dev/null 2>&1; then
    echo "error: the install script rendered with a short commit" >&2
    exit 1
fi

# The retire script deletes Codex's and pi's caches of the retired plugins,
# strips i-have-adhd's always-on block from each instructions file, deleting
# one left empty, uninstalls Claude's plugins through the claude CLI, warns
# when claude is missing, and renders empty once nothing is left.
mkdir -p "$test_home/.codex/plugins/cache/jinpei-skills/working-on-llvm/1.0.0" \
    "$test_home/.codex/plugins/cache/superpowers-dev/superpowers/7.0.2" \
    "$test_home/.codex/plugins/cache/i-have-adhd/i-have-adhd/0.4.1" \
    "$test_home/.pi/agent/git/github.com/lijinpei-amd/skills" \
    "$test_home/.pi/agent/git/github.com/DietrichGebert/ponytail" \
    "$test_home/.pi/agent/git/github.com/ayghri/i-have-adhd" \
    "$test_home/.claude/plugins" "$test_home/.codex"
adhd_block='<!-- BEGIN i-have-adhd (always-on) -->
# i-have-adhd
<!-- END i-have-adhd -->'
printf '# Mine\n\nKeep this.\n\n%s\n' "$adhd_block" > "$test_home/.claude/CLAUDE.md"
printf '\n%s\n' "$adhd_block" > "$test_home/.codex/AGENTS.md"
printf '\n%s\n' "$adhd_block" > "$test_home/.pi/agent/AGENTS.md"
printf '%s' '{"version": 2, "plugins": {"working-on-llvm@jinpei-skills": [],
    "i-have-adhd@i-have-adhd": [], "superpowers@superpowers-dev": [],
    "clangd-lsp@claude-plugins-official": []}}' \
    > "$test_home/.claude/plugins/installed_plugins.json"
printf '%s' '{"jinpei-skills": {}, "i-have-adhd": {}, "superpowers-dev": {},
    "claude-plugins-official": {}}' \
    > "$test_home/.claude/plugins/known_marketplaces.json"
run_script run_before_retire-skill-plugins.sh.tmpl "$tmp/minbin"
test ! -e "$test_home/.codex/plugins/cache/jinpei-skills"
test ! -e "$test_home/.codex/plugins/cache/superpowers-dev"
test ! -e "$test_home/.codex/plugins/cache/i-have-adhd"
test ! -e "$test_home/.pi/agent/git/github.com/lijinpei-amd/skills"
test ! -e "$test_home/.pi/agent/git/github.com/DietrichGebert/ponytail"
test ! -e "$test_home/.pi/agent/git/github.com/ayghri/i-have-adhd"
test "$(cat "$test_home/.claude/CLAUDE.md")" = "$(printf '# Mine\n\nKeep this.\n')"
test ! -e "$test_home/.codex/AGENTS.md"
test ! -e "$test_home/.pi/agent/AGENTS.md"
grep -Fq 'claude is not on PATH' "$tmp/stderr"
run_script run_before_retire-skill-plugins.sh.tmpl "$stubs"
test "$(cat "$tmp/claude-args")" = "$(printf '%s\n' \
    'plugin uninstall i-have-adhd@i-have-adhd' \
    'plugin uninstall superpowers@superpowers-dev' \
    'plugin uninstall working-on-llvm@jinpei-skills' \
    'plugin marketplace remove i-have-adhd' \
    'plugin marketplace remove jinpei-skills' \
    'plugin marketplace remove superpowers-dev')"
printf '%s' '{"version": 2, "plugins": {"clangd-lsp@claude-plugins-official": []}}' \
    > "$test_home/.claude/plugins/installed_plugins.json"
printf '%s' '{"claude-plugins-official": {}}' \
    > "$test_home/.claude/plugins/known_marketplaces.json"
renders_empty run_before_retire-skill-plugins.sh.tmpl "$stubs"


for script in "$repo_root"/.chezmoiscripts/*; do
    if [[ $script == *.tmpl ]]; then
        cm execute-template < "$script" | bash -n
    else
        bash -n "$script"
    fi
done

# A config with msys2 set manages only what MSYS2 uses, for its own home on
# Windows: the shell and tmux setup, Git, ccache, Neovim, and GDB.
test "$(cm --override-data '{"msys2": true}' managed --exclude=externals)" = \
    "$(printf '%s\n' .bash_login .bash_profile .bashenv .bashrc .config \
        .config/ccache .config/ccache/ccache.conf .config/gdb \
        .config/gdb/gdbinit .config/nvim .config/nvim/init.lua \
        .env_login_stow.sh .env_stow.sh .gitconfig .gitignore .inputrc \
        .profile .tmux .tmux.conf .tmux/name-session.sh .zlogin .zprofile \
        .zshenv .zshrc)"
test "$(cm --override-data '{"msys2": true}' managed --include=externals |
    grep -v '^\.oh-my-zsh/\|^\.tmux/plugins/[^/]*/' | sort -u)" = \
    "$(printf '%s\n' .local/share/nvim-data/site/autoload/plug.vim .oh-my-zsh \
        .tmux/plugins/tmux .tmux/plugins/tpm .tmux/plugins/vim-tmux-navigator)"

# Native Windows Neovim and ccache read %LOCALAPPDATA%, so the Windows profile
# takes them under AppData, from the same sources as ~/.config; elsewhere
# AppData is not managed.
if $windows; then
    test "$(cm managed --include=files,externals | grep -v '^\.\(claude\|codex\|pi\)/')" = \
        "$(printf '%s\n' .acpx/config.json .gemini/antigravity-cli/settings.json \
            .gitconfig .gitignore .local/bin/agy .local/bin/agy.ps1 \
            AppData/Local/ccache/ccache.conf \
            AppData/Local/nvim-data/site/autoload/plug.vim \
            AppData/Local/nvim/init.lua)"
    cmp "$test_home/AppData/Local/nvim/init.lua" \
        "$repo_root/dot_config/nvim/init.lua"
    grep -Fxq "base_dir = $rendered_home/development" \
        "$test_home/AppData/Local/ccache/ccache.conf"
else
    if cm managed --include=all | grep -q '^AppData'; then
        echo "error: AppData is managed outside Windows" >&2
        exit 1
    fi
    cm managed --include=externals |
        grep -Fxq .local/share/nvim/site/autoload/plug.vim
fi

# Local nginx LLM proxy config is Linux-only and gated on llmGatewayKey.
test ! -e "$test_home/proot"
if [ "$(cm execute-template '{{ .chezmoi.os }}')" = linux ]; then
    mkdir -p "$test_home/proot/nginx/conf"
    printf '%s\n' '# stale legacy include' > "$test_home/proot/nginx/conf/amd-openai-proxy.conf"
    cm --override-data '{"llmGatewayKey": "test-gateway-key"}' \
        --force --no-tty apply --exclude=scripts "$test_home/proot/nginx"
    test ! -e "$test_home/proot/nginx/conf/amd-openai-proxy.conf"
    test "$(stat -c '%a' "$test_home/proot/nginx/conf/amd-upstream.conf")" = 600
    grep -Fxq 'proxy_set_header Ocp-Apim-Subscription-Key test-gateway-key;' \
        "$test_home/proot/nginx/conf/amd-upstream.conf"
    grep -Fxq 'proxy_ssl_verify on;' "$test_home/proot/nginx/conf/amd-upstream.conf"
    grep -Fxq 'proxy_ssl_name llm-api.amd.com;' "$test_home/proot/nginx/conf/amd-upstream.conf"
    grep -Fq 'listen       127.0.0.1:30101;' "$test_home/proot/nginx/conf/nginx.conf"
    cm --override-data '{"llmGatewayKey": "test-gateway-key", "llmProxyBaseUrl": "http://127.0.0.1:30104/"}' \
        cat "$test_home/proot/nginx/conf/nginx.conf" |
        grep -Fq 'listen       127.0.0.1:30104;'
    cm --override-data '{"llmGatewayKey": "test-gateway-key", "llmProxyBaseUrl": "http://127.0.0.1:30104/", "nginxListenAddress": "127.0.0.2:30105"}' \
        cat "$test_home/proot/nginx/conf/nginx.conf" |
        grep -Fq 'listen       127.0.0.2:30105;'
    grep -Fq 'keepalive 32;' "$test_home/proot/nginx/conf/nginx.conf"
    if grep -Fq 'test-gateway-key' "$test_home/proot/nginx/conf/nginx.conf"; then
        echo "error: nginx.conf must not contain the gateway key" >&2
        exit 1
    fi
    python3 -m py_compile \
        "$test_home/proot/nginx/tests/test_model_pinning.py" \
        "$test_home/proot/nginx/tests/test_antigravity.py"
fi

echo "source-state tests passed"
