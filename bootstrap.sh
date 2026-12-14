#!/bin/bash
# Take a fresh Mac from nothing to a working dev environment.
#
#   /bin/bash -c "$(curl -fsSL <raw url of this file>)"
#
# Re-runnable: every step checks before it acts, so running it again on a
# set-up machine only pulls repos and reconciles.
#
# What it does, in order:
#   1. Xcode Command Line Tools, Homebrew, gh
#   2. gh auth login (interactive, once) + gh as git's credential helper
#   3. clone the fleet repos into $SRC_DIR, or pull them; a dotfiles or
#      agent-packages checkout on another branch goes back to the default one
#   4. herdr (self-updating, so installed here rather than by dotfiles)
#   5. dotfiles/install.sh    layer 3: terminal tools + stowed config, and
#                             apm and PyYAML at the versions dotfiles pins
#   6. Claude Code             native installer, into ~/.local/bin
#   7. ~/.apm/apm.yml          layer 2: agent primitives via agent-packages
#   8. dotfiles/sync.sh        compile + audit, same path the daily job takes
#
# Run from a Standard (non-admin) account, it first does the few steps that
# need root in one block, after the macOS administrator dialog, and runs the
# rest as the Standard account. Apple Silicon only. See "Standard account"
# below.
#
# On a Mac that was set up before, see "Setting up a Mac that was used before"
# in the dotfiles README for what this cannot fix.
#
# This lives OUTSIDE dotfiles on purpose: dotfiles must never write the agent
# layer (~/.apm, ~/.claude), and steps 6 and 7 do. It stays public so a machine
# with no credentials can curl it; it contains no secrets, only repo names.
#
# Environment overrides:
#   SRC_DIR=~/src            where repos are cloned
#   PROFILE=desktop          dotfiles profile (desktop | server)
#   EXTRA_REPOS="a b"        more sheilagithub repos to clone alongside
#   SKIP_SYNC=1              stop after the global apm install
#   ADMIN=<short name>       admin account a Standard account su's to over SSH
#                            (default: the only admin account on the Mac)

# Everything lives in main(), called on the last line, so a truncated download
# runs nothing instead of half a script.
main() {
set -euo pipefail

GH_OWNER=sheilagithub
SRC_DIR=${SRC_DIR:-$HOME/src}
PROFILE=${PROFILE:-desktop}
CORE_REPOS="dotfiles agent-packages"
REPOS="$CORE_REPOS ${EXTRA_REPOS:-}"
STAMP=$(date +%Y%m%d-%H%M%S)

step() { printf '\n\033[36m== %s\033[0m\n' "$1"; }
ok()   { printf '   \033[90mOK      %s\033[0m\n' "$1"; }
act()  { printf '   \033[32mCHANGE  %s\033[0m\n' "$1"; }
warn() { printf '   \033[33mWARN    %s\033[0m\n' "$1"; }
die()  { printf '   \033[31mFAIL    %s\033[0m\n' "$1"; exit 1; }

[ "$(uname -s)" = Darwin ] || die "macOS only. Linux hosts: clone dotfiles and run install.sh directly."

# ---------------------------------------------------------- Standard account

# A Standard account cannot use sudo. Installing the Command Line Tools and
# creating /opt/homebrew need root once, so for such an account they run here,
# in one block, as root, after the macOS administrator dialog (su over SSH,
# where there is no screen for the dialog). Homebrew itself
# then installs and runs as this account, which owns /opt/homebrew; Homebrew's
# docs support that ("Running without sudo" in its Installation page). Apps
# from casks go to ~/Applications, because /Applications is not writable.
# An admin account skips this whole section.
ME=$(id -un)
in_group() { id -Gn "$1" | tr ' ' '\n' | grep -qx "$2"; }
NONADMIN=0
RELOGIN=0
in_group "$ME" admin || NONADMIN=1

if [ "$NONADMIN" = 1 ]; then
    step "Admin steps (Standard account $ME)"
    [ "$(uname -m)" = arm64 ] || die "a Standard account is supported on Apple Silicon only. Run this from an admin account."
    case "$ME" in *[!A-Za-z0-9._-]*) die "unexpected account name '$ME'." ;; esac
    todo=""
    xcode-select -p >/dev/null 2>&1 || todo="$todo command-line-tools"
    if [ ! -d /opt/homebrew ] || [ -n "$(find /opt/homebrew ! -user "$ME" -print -quit 2>/dev/null)" ]; then
        todo="$todo homebrew-prefix"
    fi
    in_group "$ME" _developer || { todo="$todo developer-group"; RELOGIN=1; }

    if [ -z "$todo" ]; then
        ok "nothing needs the admin account"
    else
        act "needs root:$todo"
        admin_script=$(mktemp /tmp/bootstrap-admin.XXXXXX)
        trap 'rm -f "$admin_script"' EXIT
        # Runs as root. $1 is the Standard account.
        cat > "$admin_script" <<'EOF'
set -euo pipefail
u=$1
g=$(id -gn "$u")
if ! xcode-select -p >/dev/null 2>&1; then
    echo "   -- Command Line Tools (several minutes)"
    # This file makes softwareupdate list the Command Line Tools. Homebrew's
    # installer finds them the same way.
    placeholder=/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
    trap 'rm -f "$placeholder"' EXIT
    touch "$placeholder"
    label=$(softwareupdate -l 2>/dev/null | grep -B 1 -E 'Command Line Tools' |
        awk -F'*' '/^ *\*/ {print $2}' | sed -e 's/^ *Label: //' -e 's/^ *//' |
        sort -V | tail -n1) || true
    [ -n "$label" ] || { echo "softwareupdate does not offer the Command Line Tools"; exit 1; }
    softwareupdate -i "$label"
    xcode-select --switch /Library/Developer/CommandLineTools
fi
if [ ! -d /opt/homebrew ]; then
    echo "   -- /opt/homebrew, owned by $u"
    install -d -o "$u" -g "$g" -m 0755 /opt/homebrew
elif [ -n "$(find /opt/homebrew ! -user "$u" -print -quit)" ]; then
    echo "   -- /opt/homebrew handed to $u"
    chown -R "$u:$g" /opt/homebrew
    # An admin's install can be group-writable. Group staff holds every
    # account, so take that away, as Homebrew's installer does for a Standard
    # owner.
    chmod -R go-w /opt/homebrew
fi
if ! dseditgroup -o checkmember -m "$u" _developer >/dev/null 2>&1; then
    echo "   -- $u joins _developer"
    dseditgroup -o edit -a "$u" -t user _developer
fi
EOF
        if [ -z "${SSH_CONNECTION:-}" ]; then
            # The dialog macOS installers show. Any admin's name and password
            # work in it. osascript prints the block's output when it ends.
            printf '   A macOS dialog asks for an administrator name and password.\n'
            case "$todo" in *command-line-tools*)
                printf '   The Command Line Tools take several minutes, with no output until they finish.\n' ;;
            esac
            run_admin_block() { osascript -e "do shell script \"/bin/bash '$admin_script' '$ME'\" with administrator privileges"; }
        else
            # Over SSH nobody sees a dialog: su to an admin account, then sudo.
            if [ -z "${ADMIN:-}" ]; then
                admins=$(dscl . -read /Groups/admin GroupMembership 2>/dev/null |
                    cut -d: -f2- | tr ' ' '\n' | grep -vx -e root -e '' || true)
                [ "$(printf '%s\n' "$admins" | grep -c .)" = 1 ] ||
                    die "cannot tell which admin account to use (admin group: $(printf '%s' "$admins" | tr '\n' ' ')). Re-run with ADMIN=<admin short name>."
                ADMIN=$admins
            fi
            in_group "$ADMIN" admin 2>/dev/null || die "'$ADMIN' is not an admin account. Re-run with ADMIN=<admin short name>."
            printf '   Type the password for %s twice: su asks first, then sudo.\n' "$ADMIN"
            run_admin_block() { (cd / && su "$ADMIN" -c "/usr/bin/sudo /bin/bash '$admin_script' '$ME'"); }
        fi
        run_admin_block || die "the admin steps failed (above). Fix the cause, then re-run."
        rm -f "$admin_script"
        trap - EXIT
        xcode-select -p >/dev/null 2>&1 || die "the Command Line Tools are still missing."
    fi

    # For this run and for install.sh's casks. ~/.zprofile gets it below.
    export HOMEBREW_NO_SUDO=1
    case " ${HOMEBREW_CASK_OPTS:-} " in
        *" --appdir="*) ;;
        *) export HOMEBREW_CASK_OPTS="${HOMEBREW_CASK_OPTS:+$HOMEBREW_CASK_OPTS }--appdir=$HOME/Applications" ;;
    esac
    mkdir -p "$HOME/Applications"
fi

# ------------------------------------------------------------- prerequisites

step "Xcode Command Line Tools"
if xcode-select -p >/dev/null 2>&1; then
    ok "present"
else
    act "xcode-select --install (finish the dialog; this waits for it)"
    xcode-select --install || true
    until xcode-select -p >/dev/null 2>&1; do sleep 10; done
fi

step "Homebrew"
BREW=/opt/homebrew/bin/brew
[ "$(uname -m)" = arm64 ] || BREW=/usr/local/bin/brew
if [ -x "$BREW" ]; then
    ok "present"
elif [ "$NONADMIN" = 1 ]; then
    act "installing Homebrew into /opt/homebrew as $ME (no password)"
    NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
else
    act "installing Homebrew (asks for your password)"
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
fi
eval "$("$BREW" shellenv)"
# Login shells need brew on PATH too. dotfiles' .zshrc does not set it, and
# .zprofile is not a dotfiles-managed file, so it is seeded here, once.
SHELLENV_LINE="eval \"\$($BREW shellenv)\""
if grep -qsF "$BREW shellenv" "$HOME/.zprofile"; then
    ok "~/.zprofile loads brew"
else
    printf '%s\n' "$SHELLENV_LINE" >> "$HOME/.zprofile"
    act "added brew shellenv to ~/.zprofile"
fi
if [ "$NONADMIN" = 1 ]; then
    if grep -qs 'HOMEBREW_CASK_OPTS.*--appdir=' "$HOME/.zprofile"; then
        ok "HOMEBREW_CASK_OPTS sets --appdir in ~/.zprofile"
    else
        # Appended, so it keeps any options an earlier line set.
        printf '%s\n' "export HOMEBREW_CASK_OPTS=\"\${HOMEBREW_CASK_OPTS:+\$HOMEBREW_CASK_OPTS }--appdir=\$HOME/Applications\"" >> "$HOME/.zprofile"
        act "added HOMEBREW_CASK_OPTS to ~/.zprofile: casks install apps into ~/Applications"
    fi
fi

step "Bootstrap packages"
for p in gh git stow python; do
    if brew list --formula "$p" >/dev/null 2>&1; then ok "$p"; else act "brew install $p"; brew install "$p"; fi
done

# ---------------------------------------------------------------------- auth

step "GitHub auth"
if gh auth status >/dev/null 2>&1; then
    ok "gh authenticated"
else
    act "gh auth login"
    if [ -n "${SSH_CONNECTION:-}" ]; then
        # gh would open the browser on this Mac's own screen, which nobody at
        # the other end of SSH sees. `true` stands in for the browser; gh still
        # prints the code and waits for it.
        warn "running over SSH: press Enter at gh's prompt, then enter its one-time code at https://github.com/login/device in a browser on any device"
        export GH_BROWSER=true
    fi
    gh auth login --hostname github.com --git-protocol https --web
fi
# Needed for the clones below on a first run, before dotfiles' gitconfig (which
# carries the same helper) is in place. Skipped after that: setup-git writes
# into ~/.gitconfig, which install.sh generates, so running it every time makes
# install.sh rewrite the stub on every run.
if git config --get-all credential.https://github.com.helper 2>/dev/null | grep -q 'gh auth git-credential'; then
    ok "gh is git's credential helper"
else
    act "gh auth setup-git"
    gh auth setup-git
fi

# --------------------------------------------------------------------- repos

# Put the checkout of core repo $1 on origin's default branch. This script runs
# the code in these repos, and a checkout left on an old branch fails the sync
# and the global apm install. Its commits stay on their branch. Uncommitted
# changes stop the run, since only their author knows if they matter.
use_default_branch() {
    local dest="$SRC_DIR/$1" current default
    git -C "$dest" fetch --quiet origin || warn "$1: fetch failed"
    git -C "$dest" remote set-head origin --auto >/dev/null 2>&1 || true
    default=$(git -C "$dest" symbolic-ref --short -q refs/remotes/origin/HEAD) || default=origin/main
    default=${default#origin/}
    current=$(git -C "$dest" symbolic-ref --short -q HEAD) ||
        current="detached HEAD $(git -C "$dest" rev-parse --short HEAD)"
    [ "$current" != "$default" ] || return 0
    if [ -n "$(git -C "$dest" status --porcelain --untracked-files=no)" ]; then
        die "$1 is on $current, not $default, and has uncommitted changes. See them: git -C $dest diff HEAD. Commit or discard them, then re-run."
    fi
    git -C "$dest" switch --quiet "$default" ||
        die "$1 is on $current and could not switch to $default (above). Fix $dest, then re-run."
    act "$1: switched from $current to $default"
}

step "Repos -> $SRC_DIR"
mkdir -p "$SRC_DIR"
for r in $REPOS; do
    dest="$SRC_DIR/$r"
    if [ -d "$dest/.git" ]; then
        case " $CORE_REPOS " in *" $r "*) use_default_branch "$r" ;; esac
        if git -C "$dest" pull --ff-only --quiet; then ok "$r (pulled)"; else warn "$r: pull failed, using what is checked out"; fi
    else
        act "clone $GH_OWNER/$r"
        gh repo clone "$GH_OWNER/$r" "$dest" -- --quiet
    fi
done
DOTFILES="$SRC_DIR/dotfiles"
AGENT_PACKAGES="$SRC_DIR/agent-packages"

# -------------------------------------------------------------- layer 3: OS

step "herdr"
export PATH="$HOME/.local/bin:$PATH"
if command -v herdr >/dev/null 2>&1; then
    ok "herdr $(herdr --version 2>/dev/null | awk '{print $2}')"
else
    act "installing herdr"
    curl -fsSL https://herdr.dev/install.sh | sh
fi

# stow refuses to link over a real file. A new machine grows some before
# dotfiles arrives (herdr writes its own config.toml on first launch), so move
# those aside once. install.sh itself leaves them alone on purpose.
step "Files stow would conflict with"
for pkg in zsh herdr hunk lazygit glow wezterm; do
    [ -d "$DOTFILES/$pkg" ] || continue
    # stow exits non-zero when it finds conflicts; those are what we want.
    { stow --no --target="$HOME" --dir="$DOTFILES" "$pkg" 2>&1 || true; } |
        sed -n 's/.*over existing target \(.*\) since neither a link nor a directory.*/\1/p' |
        while IFS= read -r rel; do
            mv "$HOME/$rel" "$HOME/$rel.pre-dotfiles-$STAMP"
            printf '   \033[32mCHANGE  moved ~/%s -> %s.pre-dotfiles-%s\033[0m\n' "$rel" "$(basename "$rel")" "$STAMP"
        done
done
ok "checked"

# install.sh puts apm on the fleet's version (dotfiles/apm-version) with apm's
# own installer, which refuses to run while Homebrew has an apm. Earlier
# versions of this script installed that one.
if brew list --formula apm >/dev/null 2>&1; then
    step "Homebrew apm"
    act "brew uninstall apm (dotfiles installs the pinned version)"
    brew uninstall apm || warn "brew uninstall apm failed (above); the apm version pin cannot move until it is gone"
fi

step "dotfiles install.sh $PROFILE"
"$DOTFILES/install.sh" "$PROFILE" || warn "install.sh reported problems (above); continuing"

# ------------------------------------------------------ layer 2: agent prims

# The native installer's copy, which updates itself. Checked by path, because
# an old npm copy elsewhere on PATH also answers to `claude`.
step "Claude Code"
CLAUDE_BIN="$HOME/.local/bin/claude"
if [ -x "$CLAUDE_BIN" ]; then
    ok "claude $("$CLAUDE_BIN" --version 2>/dev/null | awk '{print $1}')"
else
    act "installing Claude Code"
    curl -fsSL https://claude.ai/install.sh | bash || warn "Claude Code install failed (above)"
fi
while IFS= read -r other; do
    [ -n "$other" ] && [ "$other" != "$CLAUDE_BIN" ] || continue
    warn "another Claude Code at $other can run instead. If npm installed it: npm uninstall -g @anthropic-ai/claude-code (sudo if root owns it)"
done <<<"$(type -aP claude | sort -u)"

step "apm"
command -v apm >/dev/null 2>&1 || die "apm is missing: install.sh did not install it. Run: sh $DOTFILES/scripts/apm-pin.sh, then re-run."
ok "$(apm --version 2>/dev/null | head -n1)"

# A manifest from an earlier setup can install agent-packages from a local
# folder, or only dry-run the residual deploy. Move one like that aside. The
# lockfile stays: it records which files apm deployed, and apm install updates
# it.
manifest_current() {
    grep -Eq "^[[:space:]]*-[[:space:]]*[\"']?$GH_OWNER/agent-packages/user#" "$1" &&
        grep -Eq '^[^#]*deploy_host_residual\.py[^#]*--apply' "$1"
}

step "Global apm manifest"
mkdir -p "$HOME/.apm"
if [ -f "$HOME/.apm/apm.yml" ] && ! manifest_current "$HOME/.apm/apm.yml"; then
    mv "$HOME/.apm/apm.yml" "$HOME/.apm/apm.yml.pre-bootstrap-$STAMP"
    act "moved an old ~/.apm/apm.yml -> apm.yml.pre-bootstrap-$STAMP"
fi
if [ -f "$HOME/.apm/apm.yml" ]; then
    ok "~/.apm/apm.yml (left alone)"
else
    cp "$AGENT_PACKAGES/user/examples/user-scope-apm.example.yml" "$HOME/.apm/apm.yml"
    act "seeded ~/.apm/apm.yml from agent-packages/user/examples"
fi

step "dotfiles sync.local.sh"
if [ -f "$DOTFILES/sync.local.sh" ]; then
    ok "present (left alone)"
else
    cat > "$DOTFILES/sync.local.sh" <<EOF
# Per-host sync.sh settings for $(scutil --get LocalHostName 2>/dev/null || hostname).
# Seeded by bootstrap.sh; gitignored, never overwritten.
SYNC_PROFILE=$PROFILE
SYNC_REPOS="$AGENT_PACKAGES"
SYNC_APM_TARGETS=claude,codex,copilot
EOF
    act "seeded sync.local.sh"
fi

step "apm install --global"
# apm >= 0.31 skips lifecycle scripts until the manifest is trusted, and the
# trust is pinned to the manifest's hash. This manifest is our own template,
# so trusting it here is what makes post-install (the residual deploy) run.
# Edit ~/.apm/apm.yml later and apm will ask for trust again.
(cd "$HOME/.apm" && apm lifecycle trust >/dev/null)
(cd "$HOME/.apm" && apm install --global) ||
    warn "apm install --global failed (above). On a Mac that was set up before, see 'Setting up a Mac that was used before' in $DOTFILES/README.md"

if [ "${SKIP_SYNC:-0}" != 1 ]; then
    step "dotfiles sync.sh (compile + audit)"
    SKIP_PULL=1 "$DOTFILES/sync.sh" || warn "sync reported failures; see $DOTFILES/logs/"
fi

# ------------------------------------------------------------------- done

step "Done"
cat <<EOF
   Repos:     $SRC_DIR
   Open a new terminal (or: exec zsh -l) to pick up .zshrc and brew.

   Optional, once:
     cd $DOTFILES && just schedule      daily sync at 08:30 via launchd
EOF
if [ "$NONADMIN" = 1 ]; then
    printf '   Standard account: apps from casks are in ~/Applications.\n'
    [ "$RELOGIN" = 0 ] || printf '   Log out and back in once so the _developer group applies.\n'
fi
}

main "$@"
