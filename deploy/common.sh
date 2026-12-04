#!/usr/bin/env bash
# Shared rollout plumbing (sourced, never executed directly).
# Single home for the prod target identity plus the dry-run/confirm/health
# helpers used by every deploy/rollout-*.sh. Requires bash; callers set
# DRY=0/1 before invoking helpers (evaluated at call time).
# shellcheck disable=SC2034 # VPS/KEY/CF_ACCOUNT are consumed by callers.

# Canonical prod target (since 2026-12-02): GCP Compute Engine VM + the
# Cloudflare account. The Vultr VPS (158.247.219.159) is retired; its IP now
# answers with a different host key, so nothing here may point at it.
GCP_PROJECT="${GCP_PROJECT:-project-807cb089-58d7-4357-87e}"
GCP_ZONE="${GCP_ZONE:-asia-northeast3-a}"
GCP_INSTANCE="${GCP_INSTANCE:-avibe-prod}"
# Same login and key `gcloud compute ssh` provisions (OS user = local user).
GCP_USER="${GCP_USER:-$(id -un | tr '[:upper:]' '[:lower:]')}"
KEY="${KEY:-$HOME/.ssh/google_compute_engine}"
# Pinned host key (git-ignored). Created once through the authenticated
# gcloud channel; later runs verify strictly and stop on a mismatch.
KNOWN_HOSTS="${KNOWN_HOSTS:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.gcp_known_hosts}"
CF_ACCOUNT="${CF_ACCOUNT:-f5c363135efe9b22ca66eb39f2f8e1da}" # avibemusic.com account
VPS="$GCP_INSTANCE" # display name until remote_init resolves user@ip
SSH=()

say() { printf '\n== %s\n' "$*"; }
run() {
  if [ "$DRY" -eq 1 ]; then printf '[dry-run] %s\n' "$*"; else "$@"; fi
}

# Resolve the VM's address, pin its host key, and build the ssh command.
# Plain OpenSSH (not gcloud's plink on Windows) so binary stdin pipes work.
remote_init() {
  [ "${#SSH[@]}" -gt 0 ] && return 0
  command -v gcloud >/dev/null || { echo "gcloud CLI is required (gcloud auth login)"; exit 1; }
  [ -f "$KEY" ] || { echo "missing $KEY: run once: gcloud compute ssh $GCP_INSTANCE --zone $GCP_ZONE --project $GCP_PROJECT"; exit 1; }
  local ip
  ip=$(gcloud compute instances describe "$GCP_INSTANCE" --zone "$GCP_ZONE" --project "$GCP_PROJECT" \
    --format='value(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null | tr -d '\r')
  [ -n "$ip" ] || { echo "cannot resolve $GCP_INSTANCE ($GCP_PROJECT/$GCP_ZONE): gcloud auth login?"; exit 1; }
  if [ ! -s "$KNOWN_HOSTS" ]; then
    local hk
    hk=$(gcloud compute ssh "$GCP_INSTANCE" --zone "$GCP_ZONE" --project "$GCP_PROJECT" \
      --command 'cat /etc/ssh/ssh_host_ed25519_key.pub' 2>/dev/null | tr -d '\r' | awk '{print $1, $2}')
    [[ "$hk" == ssh-ed25519\ * ]] || { echo "could not read the VM host key through gcloud"; exit 1; }
    printf '%s %s\n' "$ip" "$hk" >"$KNOWN_HOSTS"
    echo "pinned host key: $(ssh-keygen -lf "$KNOWN_HOSTS")"
  fi
  VPS="$GCP_USER@$ip"
  SSH=(ssh -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS" -o ConnectTimeout=20 "$VPS")
}

# Run a remote shell snippet as root (the stack under /opt/avibe is partly
# root-owned). The snippet travels on stdin, so no remote quoting games.
ssh_run() {
  if [ "$DRY" -eq 1 ]; then printf '[dry-run] ssh %s (root) %s\n' "$VPS" "$*"; return 0; fi
  remote_init
  printf '%s\n' "$*" | "${SSH[@]}" 'sudo -n bash -s'
}
# Stream local stdin into a remote command run as root, e.g.
#   git show HEAD:f | ssh_pipe 'cat > /opt/avibe/f'
#   docker save img | gzip | ssh_pipe 'gunzip | docker load'
ssh_pipe() {
  if [ "$DRY" -eq 1 ]; then printf '[dry-run] <stdin> | ssh %s (root) %s\n' "$VPS" "$1"; cat >/dev/null; return 0; fi
  remote_init
  "${SSH[@]}" "sudo -n bash -c $(printf '%q' "$1")"
}

confirm() {
  # G-2: every prod mutation needs an explicit, typed confirmation per run.
  # Interactive: type YES on /dev/tty. Non-interactive (an operator or agent
  # acting on the PO's instruction for this run): PROD_CONFIRM must equal
  # the exact action label, so one approval never covers another action.
  if [ "$DRY" -eq 1 ]; then echo "[dry-run] would ask: type YES to proceed ($1)"; return 0; fi
  if [ -n "${PROD_CONFIRM:-}" ]; then
    [ "$PROD_CONFIRM" = "$1" ] || { echo "PROD_CONFIRM does not match \"$1\"; aborting"; exit 1; }
    echo "confirmed via PROD_CONFIRM: $1"
    return 0
  fi
  printf 'Type YES to proceed against PROD (%s): ' "$1" >/dev/tty || { echo "no terminal; set PROD_CONFIRM=\"$1\" to confirm this run"; exit 1; }
  read -r ans </dev/tty || { echo "no confirmation received; aborting"; exit 1; }
  [ "$ans" = "YES" ] || { echo "aborted (confirmation required)"; exit 1; }
}
wait_healthy() {
  # $1 = container, $2 = timeout seconds. Replaces blind sleep with a gate.
  say "Waiting for $1 to report healthy (up to $2s)"
  ssh_run "end=\$((\$(date +%s) + $2)); while [ \"\$(date +%s)\" -lt \"\$end\" ]; do st=\$(docker inspect --format '{{.State.Health.Status}}' '$1' 2>/dev/null || echo missing); if [ \"\$st\" = healthy ]; then echo '$1 healthy'; exit 0; fi; sleep 5; done; echo '$1 never healthy (last: \$st)'; exit 1"
}
# precheck degrades a precondition failure to a warning under --dry-run so
# the full plan always prints; real runs stop.
precheck() {
  if [ "$DRY" -eq 1 ]; then echo "WARN: $1 (real run would stop here)";
  else echo "$1"; exit 1; fi
}

# Build avibe-prod-web:<rev> (+ :latest) from the committed web/ tree only
# (no local node_modules/.output leak). $1 = rev (last commit touching web/).
build_web_image() {
  if [ "$DRY" -eq 1 ]; then
    echo "[dry-run] build avibe-prod-web:latest avibe-prod-web:$1 from committed web/ (linux/amd64)"
    return 0
  fi
  local ctx; ctx=$(mktemp -d)
  git -c core.autocrlf=false archive HEAD web | tar -x -C "$ctx" --strip-components=1
  docker build --platform linux/amd64 -t avibe-prod-web:latest -t "avibe-prod-web:$1" "$ctx"
  rm -rf "$ctx"
}
