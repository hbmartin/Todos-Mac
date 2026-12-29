#!/bin/bash
# Reads Config/Release.env for scripts/release.sh, which sources this file.
# This runs under the Bash 3.2 that ships with macOS.
# scripts/test-release-env.sh tests it.
#
# load_env FILE sets each KEY=value that the environment doesn't already set.
# It reads the mode from $dry_run, $signing and $draft. On failure it returns 1
# with the line in $_env_number and the cause in $_env_reason. Neither holds any
# text from the file, so both are safe to print.

# Only fixed diagnostics may reach the caller. The input can contain credentials.
env_error() {
    local message=
    case "$_env_reason" in
        unclosed) message='a $( has no closing )' ;;
        command) message='a $(...) command failed. Run it in a terminal to see why' ;;
        unset) message='a $NAME is not set. Use single quotes for a literal $' ;;
        expansion) message='only ${NAME} is supported. Use single quotes for a literal ${' ;;
        reserved) message='the _env_ prefix is reserved' ;;
    esac
    printf 'line %s%s' "$_env_number" "${message:+: $message}"
}

# Expand references once, without evaluating the assignment or reinterpreting
# secrets returned by a substitution. Only explicit $(...) runs shell commands.
expand_value() {
    local _env_rest=$1 _env_result= _env_prefix _env_name _env_command _env_output _env_slashes
    local _env_variable='^\$([A-Za-z_][A-Za-z0-9_]*)|^\$\{([A-Za-z_][A-Za-z0-9_]*)\}'
    while :; do
        # Inspect only literal text outside substitutions. A comment may
        # contain quotes or dollars, and a command may contain literal #s.
        if [ -n "$_env_quote" ]; then
            _env_prefix=${_env_rest%%[\\\$\"]*}
        else
            _env_prefix=${_env_rest%%[\\\$]*}
            if [[ "$_env_prefix" == *[[:space:]]'#'* ]]; then
                _env_prefix=${_env_prefix%%[[:space:]]\#*}
                _env_prefix=${_env_prefix%"${_env_prefix##*[![:space:]]}"}
                _env_result+=$_env_prefix
                break
            fi
        fi
        _env_result+=$_env_prefix
        _env_rest=${_env_rest:${#_env_prefix}}
        case "$_env_rest" in
            "")
                [ -z "$_env_quote" ] || return 1
                break
                ;;
            \"*)
                _env_rest=${_env_rest#?}
                _env_rest=${_env_rest#"${_env_rest%%[![:space:]]*}"}
                [[ -z "$_env_rest" || "$_env_rest" == '#'* ]] || return 1
                break
                ;;
            '\'$'\n'*)
                _env_rest=${_env_rest:2}
                continue
                ;;
            # Bash keeps a backslash before any other character in double quotes.
            '\$'* | '\"'* | '\`'* | '\\'*)
                _env_result+=${_env_rest:1:1}
                _env_rest=${_env_rest:2}
                continue
                ;;
            \\*)
                _env_result+=\\
                _env_rest=${_env_rest#?}
                continue
                ;;
        esac
        _env_rest=${_env_rest#?}
        if [[ "$_env_rest" == '('* ]]; then
            _env_rest=${_env_rest#?}
            _env_command=
            # A quoted, escaped or nested ')' need not close the substitution.
            while :; do
                [[ "$_env_rest" == *')'* ]] || {
                    _env_reason=unclosed
                    return 1
                }
                _env_command+=${_env_rest%%)*}
                _env_rest=${_env_rest#*)}
                # bash -n accepts a trailing backslash as a line continuation.
                _env_slashes=${_env_command##*[!\\]}
                if [ $((${#_env_slashes} % 2)) -eq 0 ] && /bin/bash -n <<<"$_env_command"; then break; fi
                _env_command+=')'
            done
            # Apply Bash errexit rules to the command list. Newer Bash ignores errexit in a
            # substitution that an || list contains, but not in a pipeline's subshell.
            _env_output=$(set -e; eval "$_env_command" </dev/null | /bin/cat; exit "${PIPESTATUS[0]}") || {
                _env_reason=command
                return 1
            }
            _env_result+=$_env_output
        elif [[ \$$_env_rest =~ $_env_variable ]]; then
            _env_name=${BASH_REMATCH[1]:-${BASH_REMATCH[2]}}
            [ -n "${!_env_name+x}" ] || {
                # A password with a $ in it can look like a name. Don't print it.
                _env_reason=unset
                return 1
            }
            _env_result+=${!_env_name}
            _env_rest=${_env_rest:${#BASH_REMATCH[0]}-1}
        elif [[ "$_env_rest" == '{'* ]]; then
            # Kept as text, ${NAME:-default} would become the value unnoticed.
            _env_reason=expansion
            return 1
        else
            _env_result+='$'
        fi
    done
    _env_value=$_env_result
}

load_env() {
    local _env_file=$1 _env_line _env_key _env_value _env_quote _env_rest _env_cont _env_export _env_skip
    local _env_re='^[A-Za-z_][A-Za-z0-9_]*$'
    _env_number=0
    _env_reason=
    while IFS= read -r _env_line || [ -n "$_env_line" ]; do
        _env_number=$((_env_number + 1))
        _env_line=${_env_line%$'\r'}
        _env_line=${_env_line#"${_env_line%%[![:space:]]*}"}
        _env_export=false
        case "$_env_line" in
            "" | \#*) continue ;;
            export[[:space:]]*)
                _env_export=true
                _env_line=${_env_line#export}
                _env_line=${_env_line#"${_env_line%%[![:space:]]*}"}
                ;;
        esac
        [[ "$_env_line" == *=* ]] || return 1
        _env_key=${_env_line%%=*}
        _env_value=${_env_line#*=}
        _env_key=${_env_key%"${_env_key##*[![:space:]]}"}
        [[ $_env_key =~ $_env_re ]] || return 1
        if [[ $_env_key == _env_* ]]; then
            _env_reason=reserved
            return 1
        fi
        _env_value=${_env_value#"${_env_value%%[![:space:]]*}"}
        _env_quote=
        case "$_env_value" in
            \"* | \'*)
                _env_quote=${_env_value:0:1}
                _env_value=${_env_value#?}
                while :; do
                    _env_rest=$_env_value
                    # An escaped quote does not close the value.
                    if [ "$_env_quote" = '"' ]; then _env_rest=${_env_rest//\\?/}; fi
                    [[ "$_env_rest" != *"$_env_quote"* ]] || break
                    IFS= read -r _env_cont || [ -n "$_env_cont" ] || return 1
                    _env_number=$((_env_number + 1))
                    _env_cont=${_env_cont%$'\r'}
                    _env_value="${_env_value}"$'\n'"${_env_cont}"
                done
                if [ "$_env_quote" = "'" ]; then
                    _env_rest=${_env_value#*"$_env_quote"}
                    _env_value=${_env_value%%"$_env_quote"*}
                    _env_rest=${_env_rest#"${_env_rest%%[![:space:]]*}"}
                    [[ -z "$_env_rest" || "$_env_rest" == '#'* ]] || return 1
                fi
                ;;
            \#*) _env_value="" ;;
            *)
                _env_value=${_env_value%"${_env_value##*[![:space:]]}"}
                ;;
        esac
        # Never clobber an explicit environment setting with Config/Release.env.
        if [ -z "${!_env_key:-}" ]; then
            _env_skip=false
            case "$_env_key" in
                # Looking up a credential can fail in modes that don't need one.
                SENTRY_AUTH_TOKEN | NOTARY_*)
                    if $dry_run || ! $signing; then _env_skip=true; fi
                    ;;
                # Only a draft release uses GitHub.
                GH_TOKEN | GITHUB_TOKEN)
                    if ! $draft; then _env_skip=true; fi
                    ;;
            esac
            if $_env_skip; then
                _env_value=
            elif [ "$_env_quote" != "'" ]; then
                local _env_home='^~($|/|[[:space:]]+#)'
                if [ -z "$_env_quote" ] && [[ $_env_value =~ $_env_home ]]; then
                    _env_value=$HOME${_env_value#?}
                fi
                expand_value "$_env_value" || return 1
            fi
            printf -v "$_env_key" '%s' "$_env_value" || return 1
            _env_loaded+=" $_env_key "
        fi
        if $_env_export; then
            export "$_env_key" || return 1
            if [[ "$_env_loaded" == *" $_env_key "* ]]; then _env_exports+=" $_env_key"; fi
        fi
    done <"$_env_file"
}
