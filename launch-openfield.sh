#!/usr/bin/env bash
set -euo pipefail

# Default GitHub repository locations (can be overridden via --ofpd-parser-repo / --openfield-repo)
DEFAULT_OFPD_PARSER_REPO="https://github.com/MarchSnow-1/OFPD-Parser"
DEFAULT_OPENFIELD_REPO="https://github.com/MarchSnow-1/OpenField"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# CLI options
OVERFIELD_CLI=""
OFPD_PARSER_REPO_CLI=""
OPENFIELD_REPO_CLI=""
PUBLIC_IP="127.0.0.1"
LOCAL_MODE=0

# Colors
if [[ -t 1 ]]; then
    C_CYAN='\033[0;36m'
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[0;33m'
    C_RED='\033[0;31m'
    C_GRAY='\033[0;90m'
    C_RESET='\033[0m'
else
    C_CYAN='' C_GREEN='' C_YELLOW='' C_RED='' C_GRAY='' C_RESET=''
fi

log_info()  { printf "${C_CYAN}%s${C_RESET}\n" "$*"; }
log_ok()    { printf "${C_GREEN}%s${C_RESET}\n" "$*"; }
log_warn()  { printf "${C_YELLOW}%s${C_RESET}\n" "$*"; }
log_gray()  { printf "${C_GRAY}%s${C_RESET}\n" "$*"; }
log_err()   { printf "${C_RED}%s${C_RESET}\n" "$*" >&2; }

die() {
    log_err ""
    log_err "[Error] $*"
    exit 1
}

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  -o, --overfield <path>           Path to Overfield game directory (for tables.ofpd)
      --ofpd-parser-repo <repo>    Override OFPD-Parser GitHub repo (URL or owner/repo)
      --openfield-repo <repo>      Override OpenField GitHub repo (URL or owner/repo)
      --public-ip <ip>             Set public_gate_ip & public_log_ip when creating config.yaml (default: 127.0.0.1)
      --local                      Also install data/tls/server.crt into Linux CA trust & update /etc/hosts
  -h, --help                       Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -o|--overfield)
            [[ $# -ge 2 ]] || die "Missing value for $1"
            OVERFIELD_CLI="$2"
            shift 2
            ;;
        --ofpd-parser-repo)
            [[ $# -ge 2 ]] || die "Missing value for $1"
            OFPD_PARSER_REPO_CLI="$2"
            shift 2
            ;;
        --openfield-repo)
            [[ $# -ge 2 ]] || die "Missing value for $1"
            OPENFIELD_REPO_CLI="$2"
            shift 2
            ;;
        --public-ip)
            [[ $# -ge 2 ]] || die "Missing value for $1"
            PUBLIC_IP="$2"
            shift 2
            ;;
        --local)
            LOCAL_MODE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown argument: $1 (use --help for usage)"
            ;;
    esac
done

# ---------------------------------------------------------------------------
# Dependency checks
# ---------------------------------------------------------------------------
command -v curl >/dev/null 2>&1 || die "'curl' is required. Please install curl and try again."
command -v sha256sum >/dev/null 2>&1 || die "'sha256sum' is required (coreutils)."

JSON_TOOL=""
if command -v python3 >/dev/null 2>&1; then
    JSON_TOOL="python3"
elif command -v jq >/dev/null 2>&1; then
    JSON_TOOL="jq"
else
    die "Either 'python3' or 'jq' is required to parse GitHub API responses and metadata."
fi

detect_arch() {
    local machine
    machine="$(uname -m)"
    case "$machine" in
        x86_64|amd64)  echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *) die "Unsupported Linux CPU architecture: '$machine'" ;;
    esac
}
TARGET_ARCH="$(detect_arch)"

# ---------------------------------------------------------------------------
# Load .env file (without overriding already-set environment variables)
# ---------------------------------------------------------------------------
import_dotenv() {
    local env_path="$1"
    [[ -f "$env_path" ]] || return 0

    log_info "[*] Loading environment variables from $env_path"
    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
        # Strip CR if CRLF
        raw_line="${raw_line%$'\r'}"
        # Trim leading/trailing whitespace
        local line
        line="$(printf '%s' "$raw_line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        [[ -z "$line" || "$line" == \#* ]] && continue

        if [[ "$line" =~ ^export[[:space:]]+(.+)$ ]]; then
            line="$(printf '%s' "${BASH_REMATCH[1]}" | sed -e 's/^[[:space:]]*//')"
        fi

        [[ "$line" == *=* ]] || continue
        local key="${line%%=*}"
        local val="${line#*=}"
        key="$(printf '%s' "$key" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        val="$(printf '%s' "$val" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

        [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue

        if [[ ${#val} -ge 2 ]]; then
            if [[ ( "$val" == \"*\" ) || ( "$val" == \'*\' ) ]]; then
                val="${val:1:${#val}-2}"
            fi
        fi

        if [[ -z "${!key:-}" ]]; then
            export "$key=$val"
        fi
    done < "$env_path"
}

import_dotenv "$SCRIPT_DIR/.env"

GITHUB_TOKEN_VAL=""
if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    GITHUB_TOKEN_VAL="$(printf '%s' "$GITHUB_TOKEN" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
elif [[ -n "${GH_TOKEN:-}" ]]; then
    GITHUB_TOKEN_VAL="$(printf '%s' "$GH_TOKEN" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
fi

if [[ -n "$GITHUB_TOKEN_VAL" ]]; then
    log_gray "[*] Using GitHub token from environment/.env."
fi

# ---------------------------------------------------------------------------
# Metadata & GitHub Release Helpers
# ---------------------------------------------------------------------------
META_PATH="$SCRIPT_DIR/.openfield-meta.json"

resolve_github_repo_slug() {
    local input="$1"
    local val
    val="$(printf '%s' "$input" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's:/*$::')"

    local re_url='^https?://github\.com/([^/]+/[^/]+)(/.*)?$'
    local re_slug='^[^/[:space:]]+/[^/[:space:]]+$'

    if [[ "$val" =~ $re_url ]]; then
        local slug="${BASH_REMATCH[1]}"
        echo "${slug%.git}"
        return 0
    fi
    if [[ "$val" =~ $re_slug ]]; then
        echo "${val%.git}"
        return 0
    fi
    die "Invalid GitHub repository location '$input'. Expected 'owner/repo' or 'https://github.com/owner/repo'."
}

get_local_sha256() {
    local file_path="$1"
    if [[ -f "$file_path" ]]; then
        sha256sum "$file_path" | awk '{print tolower($1)}'
    fi
}

normalize_sha256_digest() {
    local digest="$1"
    digest="${digest#sha256:}"
    printf '%s' "$digest" | tr '[:upper:]' '[:lower:]' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

fetch_latest_github_release() {
    local repo="$1"
    local url="https://api.github.com/repos/$repo/releases/latest"
    local tmp_body
    tmp_body="$(mktemp)"

    local -a headers=(
        -H "Accept: application/vnd.github+json"
        -H "User-Agent: OpenField-LocalServer-Installer"
    )
    if [[ -n "$GITHUB_TOKEN_VAL" ]]; then
        headers+=(-H "Authorization: Bearer $GITHUB_TOKEN_VAL")
    fi

    local http_code
    http_code="$(curl -sS -L -o "$tmp_body" -w '%{http_code}' "${headers[@]}" "$url")" || {
        rm -f "$tmp_body"
        die "Network error while fetching latest release for $repo."
    }

    if [[ "$http_code" == "403" || "$http_code" == "429" ]]; then
        rm -f "$tmp_body"
        die "GitHub API rate limit reached while querying $repo. Set GITHUB_TOKEN (or GH_TOKEN) in your environment or .env file and try again."
    fi

    if [[ "$http_code" -lt 200 || "$http_code" -ge 300 ]]; then
        local err_msg
        err_msg="$(cat "$tmp_body")"
        rm -f "$tmp_body"
        die "Failed to fetch latest release for $repo (HTTP $http_code): $err_msg"
    fi

    cat "$tmp_body"
    rm -f "$tmp_body"
}

# Prints 4 lines: tag_name, asset_name, browser_download_url, digest
parse_release_asset() {
    local release_json="$1"
    local arch="$2"

    if [[ "$JSON_TOOL" == "python3" ]]; then
        RELEASE_JSON="$release_json" python3 - "$arch" <<'PY'
import json, os, re, sys

arch = sys.argv[1]
data = json.loads(os.environ["RELEASE_JSON"])
tag = data.get("tag_name") or ""
assets = data.get("assets") or []

arch_pats = [r"amd64|x86_64"] if arch == "amd64" else [r"arm64|aarch64"]
skip_pat = re.compile(r"\.(sha256|sha512|md5|sig|asc|txt|md|json)$", re.I)

def pick(patterns):
    for a in assets:
        name = a.get("name") or ""
        if skip_pat.search(name):
            continue
        if all(re.search(p, name, re.I) for p in patterns):
            return a
    return None

chosen = (
    pick([r"linux", arch_pats[0], r"\.(tar\.gz|tgz|tar\.xz|zip)$"])
    or pick([r"linux", arch_pats[0]])
    or pick([r"linux"])
)

print(tag)
if chosen:
    print(chosen.get("name") or "")
    print(chosen.get("browser_download_url") or "")
    print(chosen.get("digest") or "")
else:
    print("")
    print("")
    print("")
PY
    else
        local arch_regex="amd64|x86_64"
        [[ "$arch" == "arm64" ]] && arch_regex="arm64|aarch64"

        jq -r --arg arch_re "$arch_regex" '
            .tag_name as $tag |
            (.assets // [] | map(select(.name | test("\\.(sha256|sha512|md5|sig|asc|txt|md|json)$"; "i") | not))) as $valid |
            (
                ($valid | map(select((.name | test("linux"; "i")) and (.name | test($arch_re; "i")) and (.name | test("\\.(tar\\.gz|tgz|tar\\.xz|zip)$"; "i")))) | .[0])
                // ($valid | map(select((.name | test("linux"; "i")) and (.name | test($arch_re; "i")))) | .[0])
                // ($valid | map(select(.name | test("linux"; "i"))) | .[0])
            ) as $a |
            $tag,
            ($a.name // ""),
            ($a.browser_download_url // ""),
            ($a.digest // "")
        ' <<<"$release_json"
    fi
}

meta_get() {
    local tool="$1"
    local field="$2"
    [[ -f "$META_PATH" ]] || return 0

    if [[ "$JSON_TOOL" == "python3" ]]; then
        python3 - "$META_PATH" "$tool" "$field" <<'PY' 2>/dev/null || true
import json, sys
path, tool, field = sys.argv[1:4]
with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)
val = (data.get(tool) or {}).get(field, "")
print(val if val is not None else "")
PY
    else
        jq -r --arg t "$tool" --arg k "$field" '.[$t][$k] // ""' "$META_PATH" 2>/dev/null || true
    fi
}

meta_set() {
    local tool="$1"
    local repo="$2"
    local tag="$3"
    local asset_name="$4"
    local asset_sha="$5"
    local bin_sha="$6"

    if [[ "$JSON_TOOL" == "python3" ]]; then
        python3 - "$META_PATH" "$tool" "$repo" "$tag" "$asset_name" "$asset_sha" "$bin_sha" <<'PY'
import json, os, sys
path, tool, repo, tag, asset_name, asset_sha, bin_sha = sys.argv[1:8]
data = {}
if os.path.isfile(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            data = {}
    except Exception:
        data = {}
data[tool] = {
    "repo": repo,
    "tag": tag,
    "asset_name": asset_name,
    "asset_sha256": asset_sha,
    "bin_sha256": bin_sha,
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PY
    else
        local base="{}"
        if [[ -f "$META_PATH" ]]; then
            base="$(jq -c 'if type == "object" then . else {} end' "$META_PATH" 2>/dev/null || echo "{}")"
        fi
        local tmp_meta
        tmp_meta="$(mktemp)"
        jq --arg t "$tool" \
           --arg repo "$repo" \
           --arg tag "$tag" \
           --arg asset "$asset_name" \
           --arg asha "$asset_sha" \
           --arg bsha "$bin_sha" \
           '.[$t] = {repo: $repo, tag: $tag, asset_name: $asset, asset_sha256: $asha, bin_sha256: $bsha}' \
           <<<"$base" > "$tmp_meta"
        mv -f "$tmp_meta" "$META_PATH"
    fi
}

meta_get_value() {
    local key="$1"
    [[ -f "$META_PATH" ]] || return 0

    if [[ "$JSON_TOOL" == "python3" ]]; then
        python3 - "$META_PATH" "$key" <<'PY' 2>/dev/null || true
import json, sys
path, key = sys.argv[1:3]
with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)
val = data.get(key, "")
print(val if isinstance(val, str) else "")
PY
    else
        jq -r --arg k "$key" '.[$k] | if type == "string" then . else "" end' "$META_PATH" 2>/dev/null || true
    fi
}

meta_set_value() {
    local key="$1"
    local val="$2"

    if [[ "$JSON_TOOL" == "python3" ]]; then
        python3 - "$META_PATH" "$key" "$val" <<'PY'
import json, os, sys
path, key, val = sys.argv[1:4]
data = {}
if os.path.isfile(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            data = {}
    except Exception:
        data = {}
if val:
    data[key] = val
else:
    data.pop(key, None)
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PY
    else
        local base="{}"
        if [[ -f "$META_PATH" ]]; then
            base="$(jq -c 'if type == "object" then . else {} end' "$META_PATH" 2>/dev/null || echo "{}")"
        fi
        local tmp_meta
        tmp_meta="$(mktemp)"
        if [[ -n "$val" ]]; then
            jq --arg k "$key" --arg v "$val" '.[$k] = $v' <<<"$base" > "$tmp_meta"
        else
            jq --arg k "$key" 'del(.[$k])' <<<"$base" > "$tmp_meta"
        fi
        mv -f "$tmp_meta" "$META_PATH"
    fi
}

download_file_with_verification() {
    local url="$1"
    local dest="$2"
    local expected_sha="$3"

    local -a headers=(-H "User-Agent: OpenField-LocalServer-Installer")
    if [[ -n "$GITHUB_TOKEN_VAL" ]]; then
        headers+=(-H "Authorization: Bearer $GITHUB_TOKEN_VAL")
    fi

    curl -fSL --progress-bar "${headers[@]}" -o "$dest" "$url" || {
        rm -f "$dest"
        die "Failed to download '$url'."
    }

    if [[ -n "$expected_sha" ]]; then
        local actual
        actual="$(get_local_sha256 "$dest")"
        if [[ "$actual" != "$expected_sha" ]]; then
            rm -f "$dest"
            die "SHA256 mismatch for downloaded file '$dest'. Expected: $expected_sha, Actual: $actual"
        fi
    fi
}

# Extracts archive if needed, or copies raw binary, then chmod +x
install_downloaded_binary() {
    local downloaded_file="$1"
    local asset_name="$2"
    local dest_path="$3"
    local preferred_name="$4"
    local work_dir="$5"

    local extract_dir="$work_dir/extracted"
    mkdir -p "$extract_dir"

    local source_bin=""
    case "${asset_name,,}" in
        *.tar.gz|*.tgz)
            command -v tar >/dev/null 2>&1 || die "'tar' is required to extract '$asset_name'."
            tar -xzf "$downloaded_file" -C "$extract_dir"
            ;;
        *.tar.xz)
            command -v tar >/dev/null 2>&1 || die "'tar' is required to extract '$asset_name'."
            tar -xJf "$downloaded_file" -C "$extract_dir"
            ;;
        *.zip)
            command -v unzip >/dev/null 2>&1 || die "'unzip' is required to extract '$asset_name'."
            unzip -q -o "$downloaded_file" -d "$extract_dir"
            ;;
        *)
            # Raw binary (no archive extension, e.g. OpenField-v0.5.1-linux-amd64 or ofpd-parser)
            source_bin="$downloaded_file"
            ;;
    esac

    if [[ -z "$source_bin" ]]; then
        # Find binary inside archive (works with extensionless binaries like OpenField-v0.5.1-linux-amd64)
        source_bin="$(find "$extract_dir" -type f \
            ! -iname '*.txt' ! -iname '*.md' ! -iname '*.yaml' ! -iname '*.yml' \
            ! -iname '*.json' ! -iname '*.crt' ! -iname '*.key' ! -iname '*.sha256' \
            -iname "*${preferred_name}*" | head -n 1 || true)"

        if [[ -z "$source_bin" ]]; then
            source_bin="$(find "$extract_dir" -type f -executable | head -n 1 || true)"
        fi
        if [[ -z "$source_bin" ]]; then
            source_bin="$(find "$extract_dir" -type f \
                ! -iname '*.txt' ! -iname '*.md' ! -iname '*.yaml' ! -iname '*.yml' \
                ! -iname '*.json' ! -iname '*.crt' ! -iname '*.key' ! -iname '*.sha256' \
                | head -n 1 || true)"
        fi
        [[ -n "$source_bin" ]] || die "Could not find executable binary inside '$asset_name'."
    fi

    chmod +x "$source_bin"
    mv -f "$source_bin" "$dest_path"
    chmod +x "$dest_path"
}

find_running_pids() {
    local target_path="$1"
    local exe_link pid
    for exe_link in /proc/[0-9]*/exe; do
        [[ -e "$exe_link" ]] || continue
        local resolved
        resolved="$(readlink -f "$exe_link" 2>/dev/null || true)"
        if [[ "$resolved" == "$target_path" ]]; then
            pid="${exe_link#/proc/}"
            pid="${pid%/exe}"
            echo "$pid"
        fi
    done
}

stop_running_binary() {
    local target_path="$1"
    local pids
    pids="$(find_running_pids "$target_path" || true)"
    if [[ -z "$pids" ]] && command -v pgrep >/dev/null 2>&1; then
        pids="$(pgrep -x "$(basename "$target_path")" || true)"
    fi

    if [[ -n "$pids" ]]; then
        log_warn "  [*] Stopping running $(basename "$target_path") to update in place..."
        for pid in $pids; do
            if kill "$pid" 2>/dev/null; then
                :
            elif command -v sudo >/dev/null 2>&1; then
                sudo kill "$pid" 2>/dev/null || true
            fi
        done
        local wait_i=0
        while [[ "$wait_i" -lt 10 ]]; do
            local alive=0
            for pid in $pids; do
                if kill -0 "$pid" 2>/dev/null; then
                    alive=1
                    break
                fi
            done
            [[ "$alive" -eq 0 ]] && break
            sleep 0.5
            wait_i=$((wait_i + 1))
        done
    fi
}

# Run openfield either directly (root or cap_net_bind_service) or via sudo
run_openfield_fg() {
    local bin="$1"
    if [[ "$(id -u)" -eq 0 ]]; then
        exec "$bin"
    fi

    local has_cap=0
    if command -v getcap >/dev/null 2>&1; then
        if getcap "$bin" 2>/dev/null | grep -q 'cap_net_bind_service'; then
            has_cap=1
        fi
    fi

    if [[ "$has_cap" -eq 0 ]] && command -v setcap >/dev/null 2>&1 && command -v sudo >/dev/null 2>&1; then
        log_info "  [*] Granting cap_net_bind_service to $(basename "$bin") for port 443 (requires sudo)..."
        if sudo setcap 'cap_net_bind_service=+ep' "$bin" 2>/dev/null; then
            has_cap=1
        fi
    fi

    if [[ "$has_cap" -eq 1 ]]; then
        exec "$bin"
    else
        command -v sudo >/dev/null 2>&1 || die "Root privileges, 'sudo', or 'setcap' (cap_net_bind_service) are required to bind port 443."
        log_warn "  [*] Launching $(basename "$bin") with sudo (required to bind port 443)..."
        exec sudo "$bin"
    fi
}

# ---------------------------------------------------------------------------
# Resolve repository locations
# ---------------------------------------------------------------------------
PARSER_REPO_RAW="${OFPD_PARSER_REPO_CLI:-$DEFAULT_OFPD_PARSER_REPO}"
OPENFIELD_REPO_RAW="${OPENFIELD_REPO_CLI:-$DEFAULT_OPENFIELD_REPO}"

PARSER_REPO_SLUG="$(resolve_github_repo_slug "$PARSER_REPO_RAW")"
OPENFIELD_REPO_SLUG="$(resolve_github_repo_slug "$OPENFIELD_REPO_RAW")"

# ---------------------------------------------------------------------------
# 1. Download / Update OFPD-Parser and OpenField
# ---------------------------------------------------------------------------

# --- 1A. OFPD-Parser -> ./ofpd-parser ---
printf "\n${C_CYAN}[1/6] Checking OFPD-Parser release (%s)...${C_RESET}\n" "$PARSER_REPO_SLUG"
parser_release_json="$(fetch_latest_github_release "$PARSER_REPO_SLUG")"
mapfile -t parser_info < <(parse_release_asset "$parser_release_json" "$TARGET_ARCH")
parser_tag="${parser_info[0]:-}"
parser_asset_name="${parser_info[1]:-}"
parser_asset_url="${parser_info[2]:-}"
parser_remote_sha="$(normalize_sha256_digest "${parser_info[3]:-}")"

[[ -n "$parser_asset_url" ]] || die "Could not find a Linux ($TARGET_ARCH) asset in $PARSER_REPO_SLUG release '$parser_tag'."

PARSER_TARGET="$SCRIPT_DIR/ofpd-parser"
parser_local_bin_sha="$(get_local_sha256 "$PARSER_TARGET")"
meta_parser_repo="$(meta_get ofpd_parser repo)"
meta_parser_tag="$(meta_get ofpd_parser tag)"
meta_parser_asset_sha="$(meta_get ofpd_parser asset_sha256)"
meta_parser_bin_sha="$(meta_get ofpd_parser bin_sha256)"

need_parser_update=1
if [[ -f "$PARSER_TARGET" ]]; then
    bin_intact=0
    if [[ -n "$meta_parser_bin_sha" && "$meta_parser_bin_sha" == "$parser_local_bin_sha" ]]; then
        bin_intact=1
    elif [[ -n "$parser_remote_sha" && "$parser_remote_sha" == "$parser_local_bin_sha" ]]; then
        bin_intact=1
    fi

    if [[ "$bin_intact" -eq 1 && -n "$parser_remote_sha" && "$meta_parser_asset_sha" == "$parser_remote_sha" ]]; then
        log_ok "  [OK] ofpd-parser is up to date ($parser_tag, SHA256 matched)."
        need_parser_update=0
    elif [[ "$bin_intact" -eq 1 && -z "$parser_remote_sha" && "$meta_parser_tag" == "$parser_tag" && "$meta_parser_repo" == "$PARSER_REPO_SLUG" ]]; then
        log_ok "  [OK] ofpd-parser is up to date ($parser_tag)."
        need_parser_update=0
    else
        log_warn "  [*] Update available for ofpd-parser ($parser_tag)."
    fi
else
    log_warn "  [*] ofpd-parser not found. Downloading $parser_tag..."
fi

if [[ "$need_parser_update" -eq 1 ]]; then
    work_tmp="$(mktemp -d)"
    trap 'rm -rf "$work_tmp"' EXIT
    dl_file="$work_tmp/$parser_asset_name"
    download_file_with_verification "$parser_asset_url" "$dl_file" "$parser_remote_sha"
    dl_sha="$(get_local_sha256 "$dl_file")"
    install_downloaded_binary "$dl_file" "$parser_asset_name" "$PARSER_TARGET" "ofpd-parser" "$work_tmp"
    final_bin_sha="$(get_local_sha256 "$PARSER_TARGET")"
    meta_set "ofpd_parser" "$PARSER_REPO_SLUG" "$parser_tag" "$parser_asset_name" "$dl_sha" "$final_bin_sha"
    if [[ -s "$SCRIPT_DIR/tables.ofpd" ]]; then
        meta_set_value "stale_tables_sha" "$(get_local_sha256 "$SCRIPT_DIR/tables.ofpd")"
    else
        meta_set_value "stale_tables_sha" ""
    fi
    rm -rf "$work_tmp"
    trap - EXIT
    log_ok "  [OK] Installed ofpd-parser ($parser_tag)."
fi

# --- 1B. OpenField -> ./openfield ---
printf "\n${C_CYAN}      Checking OpenField release (%s)...${C_RESET}\n" "$OPENFIELD_REPO_SLUG"
openfield_release_json="$(fetch_latest_github_release "$OPENFIELD_REPO_SLUG")"
mapfile -t openfield_info < <(parse_release_asset "$openfield_release_json" "$TARGET_ARCH")
openfield_tag="${openfield_info[0]:-}"
openfield_asset_name="${openfield_info[1]:-}"
openfield_asset_url="${openfield_info[2]:-}"
openfield_remote_sha="$(normalize_sha256_digest "${openfield_info[3]:-}")"

[[ -n "$openfield_asset_url" ]] || die "Could not find a Linux ($TARGET_ARCH) asset in $OPENFIELD_REPO_SLUG release '$openfield_tag'."

OPENFIELD_TARGET="$SCRIPT_DIR/openfield"
openfield_local_bin_sha="$(get_local_sha256 "$OPENFIELD_TARGET")"
meta_of_repo="$(meta_get openfield repo)"
meta_of_tag="$(meta_get openfield tag)"
meta_of_asset_sha="$(meta_get openfield asset_sha256)"
meta_of_bin_sha="$(meta_get openfield bin_sha256)"

need_openfield_update=1
if [[ -f "$OPENFIELD_TARGET" ]]; then
    bin_intact=0
    if [[ -n "$meta_of_bin_sha" && "$meta_of_bin_sha" == "$openfield_local_bin_sha" ]]; then
        bin_intact=1
    elif [[ -n "$openfield_remote_sha" && "$openfield_remote_sha" == "$openfield_local_bin_sha" ]]; then
        bin_intact=1
    fi

    if [[ "$bin_intact" -eq 1 && -n "$openfield_remote_sha" && "$meta_of_asset_sha" == "$openfield_remote_sha" ]]; then
        log_ok "  [OK] openfield is up to date ($openfield_tag, SHA256 matched)."
        need_openfield_update=0
    elif [[ "$bin_intact" -eq 1 && -z "$openfield_remote_sha" && "$meta_of_tag" == "$openfield_tag" && "$meta_of_repo" == "$OPENFIELD_REPO_SLUG" ]]; then
        log_ok "  [OK] openfield is up to date ($openfield_tag)."
        need_openfield_update=0
    else
        log_warn "  [*] Update available for openfield ($openfield_tag)."
    fi
else
    log_warn "  [*] openfield not found. Downloading $openfield_tag..."
fi

if [[ "$need_openfield_update" -eq 1 ]]; then
    work_tmp="$(mktemp -d)"
    trap 'rm -rf "$work_tmp"' EXIT
    dl_file="$work_tmp/$openfield_asset_name"
    download_file_with_verification "$openfield_asset_url" "$dl_file" "$openfield_remote_sha"
    dl_sha="$(get_local_sha256 "$dl_file")"

    stop_running_binary "$OPENFIELD_TARGET"
    install_downloaded_binary "$dl_file" "$openfield_asset_name" "$OPENFIELD_TARGET" "openfield" "$work_tmp"
    final_bin_sha="$(get_local_sha256 "$OPENFIELD_TARGET")"
    meta_set "openfield" "$OPENFIELD_REPO_SLUG" "$openfield_tag" "$openfield_asset_name" "$dl_sha" "$final_bin_sha"
    rm -rf "$work_tmp"
    trap - EXIT
    log_ok "  [OK] Installed openfield ($openfield_tag)."
fi

# ---------------------------------------------------------------------------
# 2. Generate tables.ofpd (if not exists)
# ---------------------------------------------------------------------------
find_overfield_path() {
    # 1. Explicit CLI argument (-o / --overfield)
    if [[ -n "$OVERFIELD_CLI" ]]; then
        if [[ -d "$OVERFIELD_CLI" ]]; then
            (cd "$OVERFIELD_CLI" && pwd)
            return 0
        fi
        die "Supplied --overfield path does not exist or is not a directory: '$OVERFIELD_CLI'"
    fi

    # 2. Auto-detect Linux Steam / Proton library paths
    local -a steam_roots=(
        "$HOME/.local/share/Steam"
        "$HOME/.steam/steam"
        "$HOME/.steam/root"
        "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam"
    )
    local -a libraries=()
    local root lib

    for root in "${steam_roots[@]}"; do
        [[ -d "$root" ]] || continue
        libraries+=("$root")
        local vdf_path="$root/steamapps/libraryfolders.vdf"
        if [[ -f "$vdf_path" ]]; then
            while IFS= read -r lib; do
                [[ -d "$lib" ]] && libraries+=("$lib")
            done < <(grep -oE '"path"[[:space:]]+"[^"]+"' "$vdf_path" | sed -E 's/^"path"[[:space:]]+"([^"]+)"$/\1/; s:\\\\:/:g' || true)
        fi
    done

    for lib in "${libraries[@]}"; do
        if [[ -d "$lib/steamapps/common/Overfield" ]]; then
            echo "$lib/steamapps/common/Overfield"
            return 0
        fi
        local steamapps_dir="$lib/steamapps"
        if [[ -d "$steamapps_dir" ]]; then
            local acf
            for acf in "$steamapps_dir"/appmanifest_*.acf; do
                [[ -f "$acf" ]] || continue
                if grep -qE '"name"[[:space:]]+"Overfield"' "$acf"; then
                    local install_dir
                    install_dir="$(grep -oE '"installdir"[[:space:]]+"[^"]+"' "$acf" | head -n 1 | sed -E 's/^"installdir"[[:space:]]+"([^"]+)"$/\1/' || true)"
                    if [[ -n "$install_dir" && -d "$steamapps_dir/common/$install_dir" ]]; then
                        echo "$steamapps_dir/common/$install_dir"
                        return 0
                    fi
                fi
            done
        fi
    done

    # 3. Environment variable OVERFIELD_PATH (or .env)
    if [[ -n "${OVERFIELD_PATH:-}" ]]; then
        if [[ -d "$OVERFIELD_PATH" ]]; then
            (cd "$OVERFIELD_PATH" && pwd)
            return 0
        fi
        die "OVERFIELD_PATH is set to '$OVERFIELD_PATH', but that directory does not exist."
    fi

    return 1
}

printf "\n${C_CYAN}[2/6] Checking tables.ofpd...${C_RESET}\n"
TABLES_PATH="$SCRIPT_DIR/tables.ofpd"
TABLES_BAK_PATH="$SCRIPT_DIR/tables.ofpd.bak"
TABLES_TMP_PATH="$SCRIPT_DIR/tables.ofpd.tmp"

tables_exists=0
if [[ -s "$TABLES_PATH" ]]; then
    tables_exists=1
fi

stale_tables_sha="$(meta_get_value "stale_tables_sha")"
need_tables_rebuild=0

if [[ "$tables_exists" -eq 1 ]]; then
    if [[ "$need_parser_update" -eq 1 ]]; then
        need_tables_rebuild=1
    elif [[ -n "$stale_tables_sha" ]]; then
        current_tables_sha="$(get_local_sha256 "$TABLES_PATH")"
        if [[ "$current_tables_sha" == "$stale_tables_sha" ]]; then
            need_tables_rebuild=1
        else
            # User replaced tables.ofpd manually (e.g. copied from another machine)
            meta_set_value "stale_tables_sha" ""
        fi
    fi
fi

if [[ "$tables_exists" -eq 1 && "$need_tables_rebuild" -eq 0 ]]; then
    log_ok "  [OK] tables.ofpd already exists. Skipping parse."
else
    if [[ "$tables_exists" -eq 1 && "$need_tables_rebuild" -eq 1 ]]; then
        log_warn "  [*] New ofpd-parser version detected. Rebuilding tables.ofpd..."
    fi

    overfield_dir="$(find_overfield_path || true)"
    if [[ -z "$overfield_dir" ]]; then
        log_err "[!] Could not locate the Overfield game folder via Steam or OVERFIELD_PATH."
        log_warn "    On a dedicated Linux server without the game installed, either:"
        log_warn "      1) Copy a newly generated 'tables.ofpd' into: $SCRIPT_DIR"
        log_warn "      2) Or pass -o /path/to/Overfield (or set OVERFIELD_PATH in .env)"
        exit 1
    fi

    log_gray "  [*] Found Overfield at: $overfield_dir"
    log_warn "  [*] Running ofpd-parser..."
    rm -f "$TABLES_TMP_PATH"
    if ! "$PARSER_TARGET" -client "$overfield_dir" -out "$TABLES_TMP_PATH"; then
        rm -f "$TABLES_TMP_PATH"
        die "ofpd-parser failed."
    fi
    if [[ ! -s "$TABLES_TMP_PATH" ]]; then
        rm -f "$TABLES_TMP_PATH"
        die "ofpd-parser did not produce a valid '$TABLES_PATH'."
    fi

    if [[ "$tables_exists" -eq 1 ]]; then
        mv -f "$TABLES_PATH" "$TABLES_BAK_PATH"
        log_warn "  [*] Backed up existing tables.ofpd to tables.ofpd.bak."
    fi

    mv -f "$TABLES_TMP_PATH" "$TABLES_PATH"
    if [[ -n "$stale_tables_sha" ]]; then
        meta_set_value "stale_tables_sha" ""
    fi
    log_ok "  [OK] Generated tables.ofpd."
fi

# ---------------------------------------------------------------------------
# 3. Write configs/config.yaml (if not exists)
# ---------------------------------------------------------------------------
printf "\n${C_CYAN}[3/6] Checking configs/config.yaml...${C_RESET}\n"
CONFIG_DIR="$SCRIPT_DIR/configs"
CONFIG_PATH="$CONFIG_DIR/config.yaml"

if [[ -f "$CONFIG_PATH" ]]; then
    log_ok "  [OK] configs/config.yaml already exists. Skipping."
else
    mkdir -p "$CONFIG_DIR"
    cat > "$CONFIG_PATH" <<EOF
dispatch:
  listen_addr: "0.0.0.0:18881"       # HTTP Dispatch (hardcoded in the client; do not change the port)
  oauth_listen_addr: "0.0.0.0:443"   # HTTPS OAuth login window (hardcoded in the client; do not change the port)
  public_gate_ip: "$PUBLIC_IP"       # IP of the machine hosting the server (use 127.0.0.1 for local play, or the actual IP for LAN/public)
  public_log_ip: "$PUBLIC_IP"        # Same as above
  tls_extra_hosts:                   # Must include the actual SDK domain accessed by the client, or connection will fail due to certificate mismatch
  - "sdkapi-of-global.inutan.com"
  oauth_callback_hosts:              # Required, otherwise the login page will return "400 untrusted redirect url"
  - "sdkapi-of-global.inutan.com"

gateway:
  listen_addr: "0.0.0.0:11001"       # Main game TCP connection
  log_listen_addr: "0.0.0.0:21001"   # Client log upload (optional)
EOF
    log_ok "  [OK] Created configs/config.yaml (public_gate_ip=$PUBLIC_IP)."
    if [[ "$LOCAL_MODE" -eq 0 && "$PUBLIC_IP" == "127.0.0.1" ]]; then
        log_warn "  [!] Server mode note: update public_gate_ip / public_log_ip in configs/config.yaml (or pass --public-ip <LAN/Public IP>) for remote clients."
    fi
fi

# ---------------------------------------------------------------------------
# 4-6. Local Client Setup (--local only) & Foreground Server Launch
# ---------------------------------------------------------------------------
CERT_PATH="$SCRIPT_DIR/data/tls/server.crt"

if [[ "$LOCAL_MODE" -eq 1 ]]; then
    SUDO_CMD=""
    if [[ "$(id -u)" -ne 0 ]]; then
        command -v sudo >/dev/null 2>&1 || die "Root privileges or 'sudo' are required for --local mode."
        SUDO_CMD="sudo"
        sudo -v || die "Failed to obtain sudo privileges for --local mode."
    fi

    printf "\n${C_CYAN}[4/6] Ensuring & installing TLS certificate (data/tls/server.crt) (--local)...${C_RESET}\n"
    if [[ ! -s "$CERT_PATH" ]]; then
        log_warn "  [*] Temporarily starting openfield to generate data/tls/server.crt..."
        tmp_pid=""
        if [[ "$(id -u)" -eq 0 ]]; then
            "$OPENFIELD_TARGET" >/dev/null 2>&1 &
            tmp_pid="$!"
        else
            if command -v setcap >/dev/null 2>&1 && sudo setcap 'cap_net_bind_service=+ep' "$OPENFIELD_TARGET" 2>/dev/null; then
                "$OPENFIELD_TARGET" >/dev/null 2>&1 &
                tmp_pid="$!"
            else
                sudo "$OPENFIELD_TARGET" >/dev/null 2>&1 &
                tmp_pid="$!"
            fi
        fi

        elapsed=0
        while [[ ! -s "$CERT_PATH" && "$elapsed" -lt 20 ]]; do
            sleep 0.5
            elapsed=$((elapsed + 1))
        done

        stop_running_binary "$OPENFIELD_TARGET"
        [[ -n "$tmp_pid" ]] && wait "$tmp_pid" 2>/dev/null || true
        [[ -s "$CERT_PATH" ]] || die "Timed out waiting for '$CERT_PATH' to be generated by openfield."
    fi
    log_ok "  [OK] Found data/tls/server.crt."

    if command -v update-ca-certificates >/dev/null 2>&1; then
        $SUDO_CMD cp -f "$CERT_PATH" /usr/local/share/ca-certificates/openfield.crt
        $SUDO_CMD update-ca-certificates >/dev/null
        log_ok "  [OK] Installed certificate via update-ca-certificates."
    elif command -v update-ca-trust >/dev/null 2>&1; then
        $SUDO_CMD cp -f "$CERT_PATH" /etc/pki/ca-trust/source/anchors/openfield.crt
        $SUDO_CMD update-ca-trust extract
        log_ok "  [OK] Installed certificate via update-ca-trust."
    else
        log_warn "  [!] Neither update-ca-certificates nor update-ca-trust found. Install '$CERT_PATH' manually."
    fi

    printf "\n${C_CYAN}[5/6] Checking /etc/hosts (--local)...${C_RESET}\n"
    HOSTS_PATH="/etc/hosts"
    missing_hosts=()
    for host in "dsp-global-of.inutan.com" "sdkapi-of-global.inutan.com"; do
        if ! grep -qiE "^[[:space:]]*127\.0\.0\.1[[:space:]]+$host([[:space:]]|$|#)" "$HOSTS_PATH" 2>/dev/null; then
            missing_hosts+=("127.0.0.1 $host")
        fi
    done

    if [[ ${#missing_hosts[@]} -eq 0 ]]; then
        log_ok "  [OK] /etc/hosts already contains all required entries."
    else
        for entry in "${missing_hosts[@]}"; do
            printf '%s\n' "$entry" | $SUDO_CMD tee -a "$HOSTS_PATH" >/dev/null
        done
        log_ok "  [OK] Appended missing entries to /etc/hosts."
        if command -v resolvectl >/dev/null 2>&1; then
            $SUDO_CMD resolvectl flush-caches 2>/dev/null || true
            log_ok "  [OK] Flushed DNS cache (resolvectl)."
        fi
    fi
else
    printf "\n${C_CYAN}[4/6] Skipping local TLS CA trust installation (Linux server mode).${C_RESET}\n"
    log_gray "  [*] If connecting from a separate client machine, install data/tls/server.crt and set hosts/DNS on that client."
    printf "\n${C_CYAN}[5/6] Skipping local /etc/hosts configuration (Linux server mode).${C_RESET}\n"
fi

# ---------------------------------------------------------------------------
# Launch openfield in foreground
# ---------------------------------------------------------------------------
printf "\n${C_CYAN}[6/6] Launching openfield in foreground...${C_RESET}\n"
existing_pids="$(find_running_pids "$OPENFIELD_TARGET" || true)"
if [[ -z "$existing_pids" ]] && command -v pgrep >/dev/null 2>&1; then
    existing_pids="$(pgrep -x "$(basename "$OPENFIELD_TARGET")" || true)"
fi
if [[ -n "$existing_pids" ]]; then
    log_warn "  [!] openfield is already running (PID: $existing_pids). Stop it first if you want an interactive foreground console here."
    exit 0
fi

log_ok "[Done] Setup complete. Starting openfield console (Ctrl+C to stop)..."
echo ""
run_openfield_fg "$OPENFIELD_TARGET"