# Sourced by scripts/install_app.sh and scripts/build_bundle.sh; never run.
#
# Starts the app and the desktop widget with a clean environment. `open`
# hands the application it launches the whole environment of the `open`
# command (see open(1)), so a copy opened from a terminal ran with that
# shell's variables and passed them on to every ssh, zsh and python it
# starts: session variables and tokens of the tool that ran the script,
# SDKROOT, a pyenv PATH, and PYTHONDONTWRITEBYTECODE, which silently
# switched off the collector's bytecode cache. The bundles get only what a
# launch from the Finder gives them: HOME, USER, LOGNAME, SHELL, a system
# PATH, TMPDIR, __CF_USER_TEXT_ENCODING when set, and SSH_AUTH_SOCK when
# launchd has one. Nothing the app reads is meant to come from the caller:
# it finds the checkout in its own bundle (LSEnvironment's
# HPC_PROJECT_ROOT, and the HPCProjectRoot Info.plist key).

# Runs COMMAND [ARG...] with that environment. COMMAND is looked up on the
# caller's PATH before the environment is cleared (the tests put a fake
# `open` there).
run_with_launch_env() {
    local command
    if ! command="$(command -v -- "$1")"; then
        echo "error: $1 not found" >&2
        return 127
    fi
    shift
    local user="${USER:-$(/usr/bin/id -un)}"
    # The account's own temporary folder, as launchd gives it, not the
    # caller's TMPDIR: a tool that runs this script may point TMPDIR at a
    # folder it deletes when it ends, or at a shared one, and the app keeps
    # its sign-in FIFOs there. The caller's only when the system has none.
    local temporary
    temporary="$(/usr/bin/getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
    local -a variables=(
        "USER=$user"
        "LOGNAME=${LOGNAME:-$user}"
        "SHELL=${SHELL:-/bin/zsh}"
        "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
        "TMPDIR=${temporary:-${TMPDIR:-/tmp}}"
    )
    if [[ -n "${HOME:-}" ]]; then
        variables+=("HOME=$HOME")
    fi
    if [[ -n "${__CF_USER_TEXT_ENCODING:-}" ]]; then
        variables+=("__CF_USER_TEXT_ENCODING=$__CF_USER_TEXT_ENCODING")
    fi
    local agent
    agent="$(/bin/launchctl getenv SSH_AUTH_SOCK 2>/dev/null || true)"
    if [[ -n "$agent" ]]; then
        variables+=("SSH_AUTH_SOCK=$agent")
    fi
    /usr/bin/env -i "${variables[@]}" "$command" "$@"
}
