#!/bin/bash
# =========================================================
# debopty (Debian Optimizer Script) 一键安装自举脚本 (Bootstrap)
# Pure zero-dependency static-binary bootstrapper:
# detect OS/arch -> download static Rust debopty binary (with
# minimal bootstrap mirror fallback & SHA-256 verification) ->
# delegate self-install, legacy /opt/debopti migration/cleanup,
# and config/Geo-IP logic to the downloaded debopty binary.
# =========================================================
set -euo pipefail

_DEBOPTY_UA="Mozilla/5.0 (X11; Linux x86_64) debopty-bootstrap"
_DEBOPTY_LAST_FETCH_ERR=""
_DEBOPTY_LAST_FETCH_URL=""
_DEBOPTY_LAST_FETCH_ATTEMPTS=0
_DEBOPTY_LAST_SHA_ERR=""

_debopty_err_diag() {
    local stage=$1
    local summary=$2
    local detail=${3:-}
    local hint=${4:-}
    printf '\033[0;31m[错误] [stage=%s] %s\033[0m\n' "$stage" "$summary" >&2
    if [[ -n "$detail" ]]; then
        printf '  详情: %s\n' "$detail" >&2
    fi
    if [[ -n "$hint" ]]; then
        printf '  建议: %s\n' "$hint" >&2
    fi
}

# 零 curl/wget 兼容下载自举函数 (curl -> wget -> python3 -> perl -> apt-get)
_debopty_bootstrap_fetch() {
    local url=$1
    local dest=$2
    local sudo_prefix=()
    if [[ ${EUID:-$(id -u)} -ne 0 && "${DEBOPTY_NO_SUDO:-0}" != "1" ]] && command -v sudo >/dev/null 2>&1; then
        sudo_prefix=(sudo)
    fi

    local had_downloader="false"
    local need_ca_repair="false"
    local rc=0
    local err_out=""
    _DEBOPTY_LAST_FETCH_ERR=""

    rm -f "$dest"
    if command -v curl >/dev/null 2>&1; then
        had_downloader="true"
        rc=0
        err_out="$(curl -fsSL --connect-timeout 10 --max-time 120 -A "$_DEBOPTY_UA" "$url" -o "$dest" 2>&1)" || rc=$?
        if [[ "$rc" -eq 0 && -s "$dest" ]]; then
            _DEBOPTY_LAST_FETCH_ERR=""
            return 0
        fi
        rm -f "$dest"
        err_out="${err_out//$'\r'/}"
        err_out="${err_out//$'\n'/ | }"
        if [[ "$rc" -eq 0 ]]; then
            _DEBOPTY_LAST_FETCH_ERR="curl: empty response body"
        else
            _DEBOPTY_LAST_FETCH_ERR="curl(rc=${rc}): ${err_out:-request failed}"
            if [[ "$rc" -eq 22 || "$rc" -eq 37 ]]; then
                return 1
            fi
            if [[ "$rc" -eq 35 || "$rc" -eq 51 || "$rc" -eq 58 || "$rc" -eq 60 || "$rc" -eq 77 ]]; then
                need_ca_repair="true"
            fi
        fi
    fi

    if command -v wget >/dev/null 2>&1; then
        had_downloader="true"
        rc=0
        err_out="$(wget -qO "$dest" --timeout=30 --tries=2 --user-agent="$_DEBOPTY_UA" "$url" 2>&1)" || rc=$?
        if [[ "$rc" -eq 0 && -s "$dest" ]]; then
            _DEBOPTY_LAST_FETCH_ERR=""
            return 0
        fi
        rm -f "$dest"
        err_out="${err_out//$'\r'/}"
        err_out="${err_out//$'\n'/ | }"
        if [[ "$rc" -eq 0 ]]; then
            _DEBOPTY_LAST_FETCH_ERR="wget: empty response body"
        else
            _DEBOPTY_LAST_FETCH_ERR="wget(rc=${rc}): ${err_out:-request failed}"
            if [[ "$rc" -eq 8 ]]; then
                return 1
            fi
            if [[ "$rc" -eq 5 ]]; then
                need_ca_repair="true"
            fi
        fi
    fi

    if command -v python3 >/dev/null 2>&1; then
        had_downloader="true"
        rc=0
        err_out="$(python3 -c 'import shutil,socket,sys,urllib.request; socket.setdefaulttimeout(30); req=urllib.request.Request(sys.argv[1], headers={"User-Agent": sys.argv[2]}); r=urllib.request.urlopen(req, timeout=120); out=open(sys.argv[3], "wb"); shutil.copyfileobj(r, out); out.close(); r.close()' "$url" "$_DEBOPTY_UA" "$dest" 2>&1)" || rc=$?
        if [[ "$rc" -eq 0 && -s "$dest" ]]; then
            _DEBOPTY_LAST_FETCH_ERR=""
            return 0
        fi
        rm -f "$dest"
        err_out="${err_out//$'\r'/}"
        err_out="${err_out//$'\n'/ | }"
        if [[ "$rc" -eq 0 ]]; then
            _DEBOPTY_LAST_FETCH_ERR="python3: empty response body"
        else
            _DEBOPTY_LAST_FETCH_ERR="python3(rc=${rc}): ${err_out:-request failed}"
            if [[ "$err_out" == *"CERTIFICATE_VERIFY_FAILED"* ]]; then
                need_ca_repair="true"
            fi
        fi
    fi

    if command -v perl >/dev/null 2>&1; then
        had_downloader="true"
        rc=0
        err_out="$(perl -MHTTP::Tiny -e 'my $r=HTTP::Tiny->new(timeout=>30, agent=>$ARGV[0])->get($ARGV[1]); die "HTTP $r->{status} $r->{reason}\n" unless $r->{success}; open my $fh,">",$ARGV[2] or die "$!\n"; binmode $fh; print $fh $r->{content}' "$_DEBOPTY_UA" "$url" "$dest" 2>&1)" || rc=$?
        if [[ "$rc" -eq 0 && -s "$dest" ]]; then
            _DEBOPTY_LAST_FETCH_ERR=""
            return 0
        fi
        rm -f "$dest"
        err_out="${err_out//$'\r'/}"
        err_out="${err_out//$'\n'/ | }"
        if [[ "$rc" -eq 0 ]]; then
            _DEBOPTY_LAST_FETCH_ERR="perl: empty response body"
        else
            _DEBOPTY_LAST_FETCH_ERR="perl(rc=${rc}): ${err_out:-request failed}"
        fi
    fi

    if [[ "$had_downloader" == "false" || "$need_ca_repair" == "true" ]] && command -v apt-get >/dev/null 2>&1; then
        "${sudo_prefix[@]}" apt-get update -yq >/dev/null 2>&1 || true
        if ! "${sudo_prefix[@]}" apt-get install -yq ca-certificates curl >/dev/null 2>&1; then
            "${sudo_prefix[@]}" apt-get install -yq --fix-missing ca-certificates curl >/dev/null 2>&1 || true
        fi
        hash -r
        if command -v curl >/dev/null 2>&1; then
            rc=0
            err_out="$(curl -fsSL --connect-timeout 10 --max-time 120 -A "$_DEBOPTY_UA" "$url" -o "$dest" 2>&1)" || rc=$?
            if [[ "$rc" -eq 0 && -s "$dest" ]]; then
                _DEBOPTY_LAST_FETCH_ERR=""
                return 0
            fi
            rm -f "$dest"
            err_out="${err_out//$'\r'/}"
            err_out="${err_out//$'\n'/ | }"
            if [[ "$rc" -eq 0 ]]; then
                _DEBOPTY_LAST_FETCH_ERR="curl(post-apt): empty response body"
            else
                _DEBOPTY_LAST_FETCH_ERR="curl(post-apt,rc=${rc}): ${err_out:-request failed}"
            fi
        fi
    fi

    if [[ -z "$_DEBOPTY_LAST_FETCH_ERR" ]]; then
        _DEBOPTY_LAST_FETCH_ERR="no downloader available"
    fi
    rm -f "$dest"
    return 1
}

_debopty_detect_os() {
    local raw="${1:-$(uname -s 2>/dev/null || echo Linux)}"
    case "$raw" in
        Linux|linux) echo "linux" ;;
        *) return 1 ;;
    esac
}

_debopty_detect_arch() {
    local raw="${1:-$(uname -m)}"
    case "$raw" in
        x86_64|amd64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *) return 1 ;;
    esac
}

_debopty_is_valid_semver_tag() {
    local tag=${1:-}
    local re_sv='^v?[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
    [[ "$tag" =~ $re_sv ]]
}

_debopty_is_html_file() {
    local file=$1
    [[ -f "$file" && -s "$file" ]] || return 1
    local head_text="" line="" n=0
    while (( n < 12 )); do
        if ! IFS= read -r line; then
            [[ -n "$line" ]] && head_text+="$line"
            break
        fi
        head_text+="$line"$'\n'
        n=$((n + 1))
    done < "$file" 2>/dev/null || true

    head_text="${head_text#$'\xef\xbb\xbf'}"
    head_text="${head_text#"${head_text%%[![:space:]]*}"}"
    local lower="${head_text,,}"

    if [[ "$lower" == "<!doctype html"* || "$lower" == "<html"* || "$lower" == "<head"* || "$lower" == "<title"* || "$lower" == "<body"* ]]; then
        return 0
    fi
    if [[ "$lower" == "<!--"* ]] && [[ "$lower" == *"<!doctype html"* || "$lower" == *"<html"* ]]; then
        return 0
    fi
    return 1
}

_debopty_extract_api_tag() {
    local file=$1
    [[ -f "$file" && -s "$file" ]] || return 1
    if _debopty_is_html_file "$file"; then
        return 1
    fi
    local line="" stripped="" found_first="false"
    local re_api='"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)"'
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$found_first" == "false" ]]; then
            stripped="${line#$'\xef\xbb\xbf'}"
            stripped="${stripped#"${stripped%%[![:space:]]*}"}"
            if [[ -n "$stripped" ]]; then
                found_first="true"
                if [[ "${stripped:0:1}" != "{" ]]; then
                    return 1
                fi
            fi
        fi
        if [[ "$line" =~ $re_api ]]; then
            local cand="${BASH_REMATCH[1]}"
            if _debopty_is_valid_semver_tag "$cand"; then
                printf '%s\n' "$cand"
                return 0
            fi
        fi
    done < "$file"
    return 1
}

_debopty_extract_release_page_tag() {
    local file=$1
    [[ -f "$file" && -s "$file" ]] || return 1
    local re_rel='releases/tag/([^"'\''<>[:space:]/#?]+)'
    local re_tag='tag/([^"'\''<>[:space:]/#?]+)'
    local line="" rest="" cand="" matched=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        rest="$line"
        while [[ "$rest" =~ $re_rel ]]; do
            matched="${BASH_REMATCH[0]}"
            cand="${BASH_REMATCH[1]}"
            if _debopty_is_valid_semver_tag "$cand"; then
                printf '%s\n' "$cand"
                return 0
            fi
            rest="${rest#*"$matched"}"
        done
    done < "$file"
    while IFS= read -r line || [[ -n "$line" ]]; do
        rest="$line"
        while [[ "$rest" =~ $re_tag ]]; do
            matched="${BASH_REMATCH[0]}"
            cand="${BASH_REMATCH[1]}"
            if _debopty_is_valid_semver_tag "$cand"; then
                printf '%s\n' "$cand"
                return 0
            fi
            rest="${rest#*"$matched"}"
        done
    done < "$file"
    return 1
}

_debopty_validate_sha256sums() {
    local file=$1
    local asset_name=${2:-}
    [[ -f "$file" && -s "$file" ]] || return 1
    if _debopty_is_html_file "$file"; then
        return 1
    fi
    local line="" hash="" fname=""
    local re_hex='^[0-9a-fA-F]{64}$'
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ -z "$line" ]] && continue
        hash="${line%%[[:space:]]*}"
        fname="${line#"$hash"}"
        fname="${fname#"${fname%%[![:space:]]*}"}"
        fname="${fname#\*}"
        fname="${fname#./}"
        if [[ "$hash" =~ $re_hex && -n "$fname" ]]; then
            if [[ -z "$asset_name" || "$fname" == "$asset_name" ]]; then
                return 0
            fi
        fi
    done < "$file"
    return 1
}

_debopty_validate_targz() {
    local file=$1
    [[ -f "$file" && -s "$file" ]] || return 1
    if command -v tar >/dev/null 2>&1; then
        tar -tzf "$file" >/dev/null 2>&1
        return $?
    elif command -v gzip >/dev/null 2>&1; then
        gzip -t "$file" >/dev/null 2>&1
        return $?
    fi
    return 1
}

_debopty_validate_downloaded_asset() {
    local file=$1
    local expect_kind=${2:-non_html}
    local extra=${3:-}
    case "$expect_kind" in
        any)
            if [[ ! -f "$file" || ! -s "$file" ]]; then
                _DEBOPTY_LAST_FETCH_ERR="empty downloaded asset"
                return 1
            fi
            ;;
        non_html)
            if [[ ! -f "$file" || ! -s "$file" ]] || _debopty_is_html_file "$file"; then
                _DEBOPTY_LAST_FETCH_ERR="rejected soft-200 HTML response"
                return 1
            fi
            ;;
        api_json)
            if ! _debopty_extract_api_tag "$file" >/dev/null; then
                _DEBOPTY_LAST_FETCH_ERR="rejected non-JSON/HTML or invalid tag_name response"
                return 1
            fi
            ;;
        release_page)
            if ! _debopty_extract_release_page_tag "$file" >/dev/null; then
                _DEBOPTY_LAST_FETCH_ERR="rejected release page without valid SemVer tag"
                return 1
            fi
            ;;
        sha256sums)
            if ! _debopty_validate_sha256sums "$file" "$extra"; then
                _DEBOPTY_LAST_FETCH_ERR="rejected invalid/HTML SHA256SUMS response"
                return 1
            fi
            ;;
        targz)
            if ! _debopty_validate_targz "$file"; then
                _DEBOPTY_LAST_FETCH_ERR="rejected invalid/HTML tar.gz archive"
                return 1
            fi
            ;;
        *)
            if [[ ! -f "$file" || ! -s "$file" ]] || _debopty_is_html_file "$file"; then
                _DEBOPTY_LAST_FETCH_ERR="rejected soft-200 HTML response"
                return 1
            fi
            ;;
    esac
    return 0
}

_debopty_verify_sha256() {
    local file=$1
    local sums_file=$2
    local asset_name=$3
    _DEBOPTY_LAST_SHA_ERR=""
    if [[ ! -f "$file" || ! -s "$file" || ! -f "$sums_file" || ! -s "$sums_file" || -z "$asset_name" ]]; then
        _DEBOPTY_LAST_SHA_ERR="校验输入文件或 SHA256SUMS 缺失"
        return 1
    fi

    local expected="" line hash fname
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ -z "$line" ]] && continue
        hash="${line%%[[:space:]]*}"
        fname="${line#"$hash"}"
        fname="${fname#"${fname%%[![:space:]]*}"}"
        fname="${fname#\*}"
        fname="${fname#./}"
        if [[ "$fname" == "$asset_name" && "$hash" =~ ^[0-9a-fA-F]{64}$ ]]; then
            expected="${hash,,}"
            break
        fi
    done < "$sums_file"

    if [[ -z "$expected" ]]; then
        _DEBOPTY_LAST_SHA_ERR="SHA256SUMS 中缺少 ${asset_name} 的有效 64 位摘要"
        return 1
    fi

    local actual="" out=""
    if command -v sha256sum >/dev/null 2>&1; then
        out="$(sha256sum "$file" 2>/dev/null || true)"
        actual="${out%%[[:space:]]*}"
    elif command -v openssl >/dev/null 2>&1; then
        out="$(openssl dgst -sha256 "$file" 2>/dev/null || true)"
        actual="${out##* }"
    elif command -v python3 >/dev/null 2>&1; then
        actual="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$file" 2>/dev/null || true)"
    else
        _DEBOPTY_LAST_SHA_ERR="未找到 sha256sum / openssl / python3 摘要校验工具"
        return 1
    fi

    actual="${actual,,}"
    if [[ -n "$actual" && "$actual" == "$expected" ]]; then
        _DEBOPTY_LAST_SHA_ERR=""
        return 0
    fi
    _DEBOPTY_LAST_SHA_ERR="expected=${expected} actual=${actual:-<empty>}"
    return 1
}

_debopty_fetch_release_asset() {
    local is_cn=$1
    local url=$2
    local dest=$3
    local expect_kind=${4:-non_html}
    local extra=${5:-}

    _DEBOPTY_LAST_FETCH_ERR=""
    _DEBOPTY_LAST_FETCH_URL=""
    _DEBOPTY_LAST_FETCH_ATTEMPTS=0

    local re_gh_host='^https?://([^/@]+@)?([^/:]+\.)?(github\.com|githubusercontent\.com)(:|/|$)'
    if [[ "$url" =~ $re_gh_host ]]; then
        local mirrors=()
        if [[ "$is_cn" == "true" ]]; then
            if [[ "$expect_kind" == "api_json" || "$expect_kind" == "release_page" ]]; then
                mirrors=(
                    "prefix|https://gh-proxy.com"
                    "prefix|https://edgeone.gh-proxy.org"
                    "prefix|https://gh-proxy.org"
                    "prefix|https://cdn.gh-proxy.org"
                    "prefix|https://git.yylx.win"
                    "prefix|https://wget.la"
                    "direct|"
                )
            else
                mirrors=(
                    "prefix|https://gh-proxy.com"
                    "prefix|https://cdn.gh-proxy.org"
                    "prefix|https://edgeone.gh-proxy.org"
                    "prefix|https://git.yylx.win"
                    "prefix|https://gh-proxy.org"
                    "prefix|https://ghfast.top"
                    "prefix|https://wget.la"
                    "direct|"
                )
            fi
        else
            # Direct GitHub first, with minimal bootstrap mirror fallback if direct fails
            mirrors=(
                "direct|"
                "prefix|https://gh-proxy.com"
                "prefix|https://gh-proxy.org"
                "prefix|https://wget.la"
            )
        fi

        local mirror_conf mode rest dl_url
        for mirror_conf in "${mirrors[@]}"; do
            mode="${mirror_conf%%|*}"
            rest="${mirror_conf#*|}"
            dl_url=""
            if [[ "$mode" == "prefix" ]]; then
                if [[ "$rest" == "https://ghfast.top" ]] && [[ "$url" =~ api\.github\.com|/releases/latest([?#].*)?$ ]]; then
                    continue
                fi
                dl_url="${rest}/${url}"
            elif [[ "$mode" == "direct" ]]; then
                dl_url="$url"
            fi

            _DEBOPTY_LAST_FETCH_ATTEMPTS=$((_DEBOPTY_LAST_FETCH_ATTEMPTS + 1))
            _DEBOPTY_LAST_FETCH_URL="$dl_url"
            if _debopty_bootstrap_fetch "$dl_url" "$dest"; then
                if _debopty_validate_downloaded_asset "$dest" "$expect_kind" "$extra"; then
                    _DEBOPTY_LAST_FETCH_ERR=""
                    return 0
                fi
                rm -f "$dest"
                _DEBOPTY_LAST_FETCH_ERR="${_DEBOPTY_LAST_FETCH_ERR} (${dl_url})"
            fi
        done
        return 1
    fi

    _DEBOPTY_LAST_FETCH_ATTEMPTS=1
    _DEBOPTY_LAST_FETCH_URL="$url"
    if _debopty_bootstrap_fetch "$url" "$dest"; then
        if _debopty_validate_downloaded_asset "$dest" "$expect_kind" "$extra"; then
            _DEBOPTY_LAST_FETCH_ERR=""
            return 0
        fi
        rm -f "$dest"
        _DEBOPTY_LAST_FETCH_ERR="${_DEBOPTY_LAST_FETCH_ERR} (${url})"
    fi
    return 1
}

_debopty_prepare_rust_binary() {
    local install_dir=$1
    local is_cn=${2:-false}
    local tag=${3:-${DEBOPTY_RELEASE_TAG:-}}
    local mode="${DEBOPTY_INSTALL_BINARY:-auto}"

    if [[ "$mode" == "0" || "$mode" == "false" ]]; then
        return 0
    fi

    local raw_arch arch
    raw_arch="$(uname -m 2>/dev/null || true)"
    if ! arch="$(_debopty_detect_arch "$raw_arch")"; then
        _debopty_err_diag "arch" "不支持的系统架构: ${raw_arch:-unknown}" \
            "仅支持 amd64 (x86_64) 与 arm64 (aarch64)"
        return 1
    fi

    local raw_os
    raw_os="$(uname -s 2>/dev/null || echo Linux)"
    if ! _debopty_detect_os "$raw_os" >/dev/null; then
        _debopty_err_diag "os" "不支持的操作系统: ${raw_os:-unknown}" \
            "仅支持 Linux (Debian/Ubuntu 等)"
        return 1
    fi

    local repo="${DEBOPTY_REPO:-G3arB0xX/Debopty}"
    local tmp_dir
    if ! tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/debopty-bin.XXXXXX")"; then
        _debopty_err_diag "mktemp" "无法创建临时工作目录" "TMPDIR=${TMPDIR:-/tmp}"
        return 1
    fi

    local tag_candidates=()
    local api_err="" page_err="" version_status="missing"
    if [[ -n "$tag" ]]; then
        local norm_tag="${tag#v}"
        if [[ "$norm_tag" =~ ^[0-9] ]]; then
            norm_tag="v${norm_tag}"
        else
            norm_tag="$tag"
        fi
        tag_candidates=("${norm_tag}|explicit")
    else
        local version_tag=""
        if [[ -f "${install_dir}/VERSION" ]]; then
            version_status="invalid"
            local vline="" raw_sv=""
            local re_ver='^DEBOPTI_SEMVER=["'\'']?([^"'\'']+)["'\'']?'
            while IFS= read -r vline || [[ -n "$vline" ]]; do
                vline="${vline%$'\r'}"
                if [[ "$vline" =~ $re_ver ]]; then
                    raw_sv="${BASH_REMATCH[1]#v}"
                    if _debopty_is_valid_semver_tag "v${raw_sv}"; then
                        version_tag="v${raw_sv}"
                        version_status="ok(${version_tag})"
                        break
                    fi
                fi
            done < "${install_dir}/VERSION"
        fi

        if [[ -z "${DEBOPTY_RELEASE_BASE_URL:-}" ]]; then
            local remote_tag="" remote_src=""
            local latest_json="${tmp_dir}/latest.json"
            if _debopty_fetch_release_asset "$is_cn" "https://api.github.com/repos/${repo}/releases/latest" "$latest_json" "api_json"; then
                remote_tag="$(_debopty_extract_api_tag "$latest_json" || true)"
                remote_src="github-api"
            else
                api_err="${_DEBOPTY_LAST_FETCH_ERR:-fetch failed}"
            fi

            if [[ -z "$remote_tag" ]]; then
                local latest_html="${tmp_dir}/latest.html"
                if _debopty_fetch_release_asset "$is_cn" "https://github.com/${repo}/releases/latest" "$latest_html" "release_page"; then
                    remote_tag="$(_debopty_extract_release_page_tag "$latest_html" || true)"
                    remote_src="github-releases-page"
                else
                    page_err="${_DEBOPTY_LAST_FETCH_ERR:-fetch failed}"
                fi
            fi

            if [[ -n "$remote_tag" ]]; then
                local norm_remote="${remote_tag#v}"
                if [[ "$norm_remote" =~ ^[0-9] ]]; then
                    remote_tag="v${norm_remote}"
                fi
                tag_candidates+=("${remote_tag}|${remote_src}")
            fi
            if [[ -n "$version_tag" && "$version_tag" != "$remote_tag" ]]; then
                tag_candidates+=("${version_tag}|VERSION-file")
            fi
        elif [[ -n "$version_tag" ]]; then
            tag_candidates+=("${version_tag}|VERSION-file")
        fi
    fi

    if [[ "${#tag_candidates[@]}" -eq 0 ]]; then
        _debopty_err_diag "tag" "无法解析有效的 SemVer Release 标签" \
            "api=${api_err:-skipped}; releases_page=${page_err:-skipped}; VERSION=${version_status}" \
            "请检查网络连接，或通过 DEBOPTY_RELEASE_TAG=vX.Y.Z 显式指定版本。"
        rm -rf "$tmp_dir"
        return 1
    fi

    local idx=0
    local total="${#tag_candidates[@]}"
    local entry cand_tag cand_src asset_name base_url sums_file archive_file
    for entry in "${tag_candidates[@]}"; do
        cand_tag="${entry%%|*}"
        cand_src="${entry#*|}"
        local versionless_asset="debopty-linux-${arch}.tar.gz"
        local versioned_asset="debopty-${cand_tag}-linux-${arch}.tar.gz"
        asset_name="$versionless_asset"
        if [[ -n "${DEBOPTY_RELEASE_BASE_URL:-}" ]]; then
            base_url="${DEBOPTY_RELEASE_BASE_URL%/}"
        else
            base_url="https://github.com/${repo}/releases/download/${cand_tag}"
        fi

        sums_file="${tmp_dir}/SHA256SUMS"
        rm -rf "$sums_file" "${tmp_dir}/${versionless_asset}" "${tmp_dir}/${versioned_asset}" "${tmp_dir}/extract"

        if ! _debopty_fetch_release_asset "$is_cn" "${base_url}/SHA256SUMS" "$sums_file" "sha256sums"; then
            _debopty_err_diag "sha256sums" "下载或校验 SHA256SUMS 失败" \
                "tag=${cand_tag} source=${cand_src} arch=${arch} attempts=${_DEBOPTY_LAST_FETCH_ATTEMPTS} url=${_DEBOPTY_LAST_FETCH_URL} err=${_DEBOPTY_LAST_FETCH_ERR}" \
                "请检查网络/镜像连通性，或通过 DEBOPTY_RELEASE_TAG 指定可用版本。"
            if (( idx + 1 < total )); then
                printf '\033[1;33m[提示] 标签 %s 不可用，正在尝试下一候选标签...\033[0m\n' "$cand_tag" >&2
                idx=$((idx + 1))
                continue
            fi
            break
        fi

        if _debopty_validate_sha256sums "$sums_file" "$versionless_asset"; then
            asset_name="$versionless_asset"
        elif _debopty_validate_sha256sums "$sums_file" "$versioned_asset"; then
            asset_name="$versioned_asset"
        else
            _debopty_err_diag "sha256sums-entry" "SHA256SUMS 中缺少目标架构资产条目" \
                "tag=${cand_tag} source=${cand_src} arch=${arch} asset=${versionless_asset}/${versioned_asset}" \
                "该 Release 可能未发布当前架构 (${arch}) 的预编译包，可尝试其他版本。"
            if (( idx + 1 < total )); then
                printf '\033[1;33m[提示] 标签 %s 缺少 %s，正在尝试下一候选标签...\033[0m\n' "$cand_tag" "$versionless_asset" >&2
                idx=$((idx + 1))
                continue
            fi
            break
        fi
        archive_file="${tmp_dir}/${asset_name}"

        if ! _debopty_fetch_release_asset "$is_cn" "${base_url}/${asset_name}" "$archive_file" "targz"; then
            _debopty_err_diag "archive" "下载或校验二进制归档失败" \
                "tag=${cand_tag} source=${cand_src} arch=${arch} attempts=${_DEBOPTY_LAST_FETCH_ATTEMPTS} url=${_DEBOPTY_LAST_FETCH_URL} err=${_DEBOPTY_LAST_FETCH_ERR}" \
                "请检查网络连接与镜像节点，或重试安装。"
            if (( idx + 1 < total )); then
                printf '\033[1;33m[提示] 标签 %s 归档下载失败，正在尝试下一候选标签...\033[0m\n' "$cand_tag" >&2
                idx=$((idx + 1))
                continue
            fi
            break
        fi

        if ! _debopty_verify_sha256 "$archive_file" "$sums_file" "$asset_name"; then
            _debopty_err_diag "sha256" "二进制归档 SHA-256 摘要校验失败（已安全中止）" \
                "tag=${cand_tag} source=${cand_src} asset=${asset_name} ${_DEBOPTY_LAST_SHA_ERR}" \
                "下载文件可能损坏或被篡改，请更换网络环境后重试。"
            rm -rf "$tmp_dir"
            return 1
        fi

        mkdir -p "${tmp_dir}/extract"
        local tar_err=""
        if ! tar_err="$(tar -xzf "$archive_file" -C "${tmp_dir}/extract" 2>&1)"; then
            tar_err="${tar_err//$'\r'/}"
            tar_err="${tar_err//$'\n'/ | }"
            _debopty_err_diag "extract" "解压二进制归档失败" \
                "tag=${cand_tag} asset=${asset_name} err=${tar_err:-tar failed}"
            rm -rf "$tmp_dir"
            return 1
        fi

        if [[ ! -f "${tmp_dir}/extract/debopty" || ! -s "${tmp_dir}/extract/debopty" ]]; then
            _debopty_err_diag "binary" "归档中缺少有效的 debopty 可执行文件" \
                "tag=${cand_tag} asset=${asset_name}"
            rm -rf "$tmp_dir"
            return 1
        fi

        mkdir -p "${install_dir}/bin"
        # BE-P1-15: stage sibling file + chmod + atomic mv to prevent ETXTBSY when upgrading a running binary
        local staged_bin="${install_dir}/bin/.debopty.new.$$"
        cp "${tmp_dir}/extract/debopty" "$staged_bin"
        chmod 0755 "$staged_bin"
        mv -f "$staged_bin" "${install_dir}/bin/debopty"

        rm -rf "$tmp_dir"
        return 0
    done

    rm -rf "$tmp_dir"
    return 1
}

# 将安装后的符号链接、旧版 /opt/debopti 迁移清理、Shell 模板渲染与默认工具全部委托给原生 Rust debopty self-install
_debopty_delegate_self_install() {
    local install_dir=$1
    local bin_path="${install_dir}/bin/debopty"
    local -a self_args=(self-install --source-bin "$bin_path" --install-dir "$install_dir")

    [[ -n "${DEBOPTY_ROOT:-}" ]] && self_args+=(--root "$DEBOPTY_ROOT")
    [[ "${DEBOPTY_NO_SYS:-0}" == "1" ]] && self_args+=(--no-sys)
    [[ "${DEBOPTY_SKIP_AGENT_WORKSPACE:-0}" == "1" ]] && self_args+=(--skip-agent-workspace)
    [[ -n "${DEBOPTY_AGENT_WORKSPACE:-}" ]] && self_args+=(--agent-workspace-dir "$DEBOPTY_AGENT_WORKSPACE")
    [[ "${DEBOPTY_SKIP_DEFAULT_TOOLS:-0}" == "1" ]] && self_args+=(--skip-default-tools)
    [[ "${DEBOPTY_SKIP_RETENTION:-0}" == "1" ]] && self_args+=(--skip-retention)

    "$bin_path" "${self_args[@]}"
}

_debopty_install_rust_binary() {
    local install_dir=$1
    local is_cn=${2:-false}
    local tag=${3:-${DEBOPTY_RELEASE_TAG:-}}
    local mode="${DEBOPTY_INSTALL_BINARY:-auto}"

    if [[ "$mode" == "0" || "$mode" == "false" ]]; then
        return 0
    fi

    if ! _debopty_prepare_rust_binary "$install_dir" "$is_cn" "$tag"; then
        return 1
    fi
    _debopty_delegate_self_install "$install_dir"
}

_debopty_resolve_repo() {
    printf '%s\n' "${DEBOPTY_REPO:-G3arB0xX/Debopty}"
}

_debopty_resolve_install_url() {
    local repo
    repo="$(_debopty_resolve_repo)"
    printf '%s\n' "${DEBOPTY_INSTALL_URL:-https://raw.githubusercontent.com/${repo}/main/install.sh}"
}

# BE-P1-18: symlink-safe temporary DNS fallback (handles systemd-resolved/dangling symlinks)
_debopty_write_temp_dns() {
    local resolv_path="${1:-/etc/resolv.conf}"
    local parent_dir
    parent_dir="$(dirname "$resolv_path")"
    mkdir -p "$parent_dir"

    if [[ -L "$resolv_path" ]]; then
        if [[ ! -f "${resolv_path}.debopti.symlink.bak" ]]; then
            readlink "$resolv_path" > "${resolv_path}.debopti.symlink.bak" 2>/dev/null || true
        fi
        rm -f "$resolv_path"
    elif [[ -f "$resolv_path" && ! -f "${resolv_path}.debopti.bak" ]]; then
        cp "$resolv_path" "${resolv_path}.debopti.bak"
    fi

    local tmp_resolv="${resolv_path}.debopty.tmp.$$"
    cat > "$tmp_resolv" << 'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF
    chmod 0644 "$tmp_resolv" 2>/dev/null || true
    mv -f "$tmp_resolv" "$resolv_path"
}

main() {
    local repo install_url
    repo="$(_debopty_resolve_repo)"
    install_url="$(_debopty_resolve_install_url)"

    # 1. 权限拦截与自动提权
    if [[ $EUID -ne 0 ]]; then
        if command -v sudo >/dev/null 2>&1; then
            echo -e "\033[1;33m⚠️  当前非 root 权限，正在尝试通过 sudo 自动提权...\033[0m"
            if [[ -f "$0" ]]; then
                exec sudo bash "$0" "$@"
            else
                local tmp_script
                tmp_script="$(mktemp /tmp/debopty-install.XXXXXX.sh)"
                if _debopty_bootstrap_fetch "$install_url" "$tmp_script"; then
                    chmod +x "$tmp_script"
                    exec sudo bash "$tmp_script" "$@"
                else
                    rm -f "$tmp_script"
                    echo -e "\033[0;31m[错误] 权限不足且无法下载自举脚本，请使用 root 用户手动执行。\033[0m"
                    exit 1
                fi
            fi
        else
            echo -e "\033[0;31m[错误] 权限不足，且系统未安装 sudo。\033[0m"
            echo -e "\033[1;32m请使用以下方法之一运行：\033[0m"
            echo -e "  1. 切换到 root 用户运行（零依赖一键命令，支持无 curl/wget）："
            echo -e "     \033[1;36msu - -c 'u=\"${install_url}\"; f=\$(mktemp); trap \"rm -f \\\"\$f\\\"\" EXIT; curl -fsSL \"\$u\" -o \"\$f\" 2>/dev/null || wget -qO \"\$f\" \"\$u\" 2>/dev/null || python3 -c \"import socket,sys,urllib.request;socket.setdefaulttimeout(30);urllib.request.urlretrieve(sys.argv[1],sys.argv[2])\" \"\$u\" \"\$f\" 2>/dev/null || { apt-get update -yq && apt-get install -yq ca-certificates curl && curl -fsSL \"\$u\" -o \"\$f\"; }; bash \"\$f\"'\033[0m"
            echo -e "  2. 安装 sudo 并将当前用户加入 sudoers 组后再试。"
            exit 1
        fi
    fi

    # 2. 临时 DNS 修复（若无法解析 GitHub 域名）
    if ! getent hosts raw.githubusercontent.com >/dev/null 2>&1 && ! getent hosts github.com >/dev/null 2>&1; then
        echo -e "\033[1;33m⚠️  检测到 DNS 解析故障，正在写入临时公共 DNS (1.1.1.1/8.8.8.8) 恢复连接...\033[0m"
        _debopty_write_temp_dns /etc/resolv.conf
    fi

    # 3. 下载并校验静态 Rust 二进制，随后委托 debopty self-install 完成安装与旧版迁移
    local INSTALL_DIR="${DEBOPTY_INSTALL_DIR:-/opt/debopty}"
    local IS_CN="false"
    if [[ "${DEBOPTY_CN:-0}" == "1" || "${IS_CN_REGION:-false}" == "true" ]]; then
        IS_CN="true"
    fi

    echo -e "\033[0;32m[1/2] 正在下载并校验原生静态 Rust 引擎 (${repo})...\033[0m"
    echo -e "\033[0;32m[2/2] 正在委托 debopty self-install 完成部署与旧版迁移...\033[0m"
    if ! _debopty_install_rust_binary "$INSTALL_DIR" "$IS_CN"; then
        echo -e "\033[0;31m[错误] 安装或升级失败，请查看上方阶段诊断信息后重试（可通过 DEBOPTY_RELEASE_TAG 指定版本）。\033[0m" >&2
        exit 1
    fi

    # 4. 移交控制权 (Pure Rust 二进制默认入口)
    cd "$INSTALL_DIR"
    if [[ -z "${HOME:-}" ]]; then
        export HOME="/root"
    fi

    exec "${INSTALL_DIR}/bin/debopty" "$@"
}

if [[ "${DEBOPTY_INSTALL_LIB_ONLY:-0}" != "1" ]] && { [[ "${BASH_SOURCE[0]:-}" == "${0:-}" ]] || [[ -z "${BASH_SOURCE[0]:-}" ]]; }; then
    main "$@"
fi
