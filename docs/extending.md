# Extending MBF: Custom Libraries, CLI Plugins & Templates

`mbf` is designed so your projects and team toolboxes are never limited to built-in modules. Any script, local directory, or Git repository can define its own **custom libraries**, **CLI-extending plugins**, and **`.tpl` templates** while remaining 100% compatible with `mbf::use`, tree-shaken standalone export (`mbf export`), live shell auto-completion, and diagnostics (`mbf doctor`).

---

## 1. Project & User Directory Resolution

When your project uses custom libraries, plugins, and templates alongside your scripts:

```text
my-devops-project/
├── deploy-magento.sh             # Main script (`mbf::use log args exec magento varnish`)
├── lib/                          # Custom project libraries (auto-discovered by `mbf::use`)
│   └── magento.sh
├── plugins/                      # Custom project plugins (auto-discovered by `mbf::use`)
│   └── varnish.sh
└── templates/                    # Custom or overridden `.tpl` files (auto-discovered by `mbf::template`)
    ├── magento/
    │   └── env.php.tpl
    └── script/
        └── script.sh.tpl         # Overrides MBF's built-in script/script.sh.tpl
```

### Module Resolution Order (`mbf::use <name>`)
1. **Explicit file path**: e.g. `mbf::use ./plugins/magento.sh`
2. **Custom & User-Installed Paths**:
   - Directories listed in `MBF_PLUGIN_PATH` (colon-separated: `export MBF_PLUGIN_PATH="/opt/shared/mbf-plugins:./plugins"`)
   - `<caller_script_dir>/lib/<name>.sh` and `<caller_script_dir>/plugins/<name>.sh`
   - User-installed plugins & libraries (`~/.local/share/mbf/plugins/<name>.sh` and `~/.local/share/mbf/lib/<name>.sh`, managed via `mbf plugin`)
3. **Built-in MBF Modules**:
   - `$MBF_HOME/lib/<name>.sh` and `$MBF_HOME/plugins/<name>.sh`

### Template Resolution Order (`mbf::template::resolve <name>`)
1. **Explicit file path**: `./my-vhost.conf.tpl`
2. **Custom & User-Installed Template Paths**:
   - Directories in `MBF_TEMPLATE_PATH` (colon-separated)
   - `<caller_script_dir>/templates/<name>[.tpl]` *(project override)*
   - `~/.local/share/mbf/templates/<name>[.tpl]` *(installed by 3rd-party plugins — also automatically bundled by `mbf export --bundle-dir`!)*
3. **Built-in MBF Templates**:
   - `$MBF_HOME/lib/templates/<name>[.tpl]`

---

## 2. Extending the `mbf` CLI (`mbf::<mod>::cli`)

Any built-in or user-installed plugin (`<mod>.sh`) can add top-level subcommands (`mbf <mod> ...`) with **zero extra header tags**—simply define `function mbf::<mod>::cli()`:

1. **Help Discovery (`--helper`)**: When `bin/mbf` renders `Plugin Commands:` (or right after `mbf plugin add`), it calls `mbf::<mod>::cli --helper` to print the plugin's essential commands and descriptions.
2. **Full MBF Runtime**: Before calling `mbf::<mod>::cli`, `bin/mbf` loads `framework.sh` and `mbf::use <mod>`, so your CLI tool can dynamically interact with all MBF core libraries (`args`, `ssh`, `exec`, `config`, `template`, `log`, `MBF_DRYRUN`) and other plugins.
3. **Live Auto-Completion**: `mbf` shell completion queries `mbf __complete` live on every `<TAB>` press:
   - **Zero-config default**: Subcommand names are extracted automatically from `mbf::<mod>::cli --helper` (`mbf <mod> <subcmd> ...`) as soon as a plugin is added—no shell restart needed.
   - **Dynamic completion (`--complete`)**: Add an optional `--complete)` branch in `mbf::<mod>::cli` (receiving `<cword> <words...>`) to dynamically complete runtime values such as `.sh` files, SSH hosts, or Git branches.
4. **Zero Export Bloat**: When an automation script loads `mbf::use <mod>` and compiles via `mbf export`, `mbf::<mod>::cli` is unreachable and **automatically stripped** from the standalone `.sh` output.

### Example: Local `git` CLI Plugin (`plugins/git.sh`)

```bash
#!/usr/bin/env bash
# @mbf-module: git
# @mbf-api: 1
# mbf:requires log exec

function mbf::git::status() {
    local repo="${1:-.}"
    git -C "$repo" status -sb
}

function mbf::git::sync() {
    local branch
    branch="$(git rev-parse --abbrev-ref HEAD)" || return 1
    mbf::exec::run git pull --rebase origin "$branch"
    mbf::exec::run git push origin "$branch"
}

function mbf::git::cli() {
    local sub="${1:-}"
    shift 1 2>/dev/null || true
    case "$sub" in
        ""|--helper)
            printf '  %-43s %s\n' \
                "mbf git status [dir]" "Show concise branch and working-tree status" \
                "mbf git sync" "Rebase current branch on origin and push"
            ;;
        --complete)
            local cword="${1:-2}"
            shift 1 2>/dev/null || true
            local -a words=("$@")
            local cur="${words[$cword]:-}"
            if [ "$cword" -eq 2 ]; then
                compgen -W "status sync" -- "$cur"
            elif [ "$cword" -eq 3 ] && [ "${words[2]:-}" == "status" ]; then
                compgen -d -- "$cur"
            fi
            ;;
        status) mbf::git::status "$@" ;;
        sync)   mbf::git::sync "$@" ;;
        *)      mbf::log::error "Unknown command: mbf git ${sub}"; mbf::git::cli --helper >&2; return 1 ;;
    esac
}
```

Install it directly from a local folder and run immediately:
```bash
mbf plugin add ./my-git-plugin     # Injects `mbf git` commands & auto-completion immediately
mbf git status
mbf plugin update my-git-plugin    # Re-syncs local edits from ./my-git-plugin
```

---

## 3. Scaffolding & Strict Rules for Export-Compatible Plugins

Generate a compliant skeleton with `mbf new --plugin plugins/magento.sh` and follow these 7 rules so `mbf export` can tree-shake both built-in and 3rd-party modules cleanly:

1. **Header Metadata**: Include `# @mbf-module: <name>` and `# @mbf-api: 1` at the top of the file.
2. **Declarative Dependencies**: Declare module dependencies using `# mbf:requires log exec` so `mbf::use` and `mbf export` resolve them in topological order (across both built-in and 3rd-party libraries/plugins).
3. **State Blocks**: Wrap module-level defaults inside `# mbf:state_start` and `# mbf:state_end` (include `MBF_REQUIREMENTS="git"` if `--bundle-dir` `INSTALL.md` should list OS packages).
4. **`function` Keyword & Naming**: Declare functions as `function mbf::<module>::<fn>() {` (public) or `function _mbf_<module>_<fn>() {` (internal). Core command names (`init`, `new`, `list`, `plugin`, `doctor`, `export`, `remote`, `version`, `test`) are reserved and cannot be overridden by `mbf::<module>::cli`.
5. **Column-0 Closing Brace**: Place the closing `}` of every multi-line function at column 0 on its own line (`^}$`).
6. **Return Codes, Not `exit`**: Return `0` or `1` inside library/plugin functions so callers can handle errors cleanly.
7. **Use `lib/exec.sh` & Dry-Run / Strict-Mode Safety**: Route all mutating external commands through `mbf::exec::run` (for unified logging, yellow `[DRYRUN]` command previews, debug visibility, and future hooks). Keep read-only probes, interactive TTY shells, and pipelines outside verbose `mbf::exec::run` (use `MBF_EXEC_QUIET=1` or `mbf::is_dryrun "Would ..." && return 0`), and ensure compatibility with `mbf::strict` (`set -Eeuo pipefail`).

Validate any script or plugin before exporting:
```bash
mbf doctor plugins/git.sh          # Verifies @mbf-api, requires, naming & mbf::git::cli --helper
mbf export my_job.sh -o dist/job.sh
```

---

## 4. Installing & Publishing Packages (`mbf plugin`)

`mbf plugin add` accepts **4 source types**:
1. **GitHub shorthand**: `mbf plugin add github.com/<owner>/<repo>`
2. **Git HTTPS/SSH URL**: `mbf plugin add https://git.example.com/ops/mbf-git.git --ref v1.0.0`
3. **Local directory**: `mbf plugin add ./my-git-plugin` *(uses `README.md` manifest if present, or auto-discovers `lib/*.sh`, `plugins/*.sh`, `# @mbf-module:` `*.sh`, and `templates/`)*
4. **Single `.sh` file**: `mbf plugin add ./git.sh`

### `README.md` Manifest Table Specification

For shared Git repositories, place a Markdown manifest table at the top of `README.md`:

```markdown
<!-- mbf:manifest:start -->
| Field | Value | Requirement |
| :--- | :--- | :--- |
| **name** | `mbf-git-tools` | Mandatory |
| **version** | `1.0.0` | Mandatory |
| **mbf-compat** | `>=1.0.0 <2.0.0` | Mandatory |
| **libs** | `lib/semver.sh` | Optional *(at least one of `libs`, `plugins`, or `scripts` required)* |
| **plugins** | `plugins/git.sh` | Optional |
| **requires** | `log`, `exec` | Optional |
| **mbf-api** | `1` | Optional |
| **scripts** | `audit.sh` | Optional *(run via `mbf plugin run <name> <script.sh>`)* |
| **templates** | `templates/` | Optional *(installed to `~/.local/share/mbf/templates/`)* |
| **system-deps** | `git` | Optional |
<!-- mbf:manifest:end -->
```
