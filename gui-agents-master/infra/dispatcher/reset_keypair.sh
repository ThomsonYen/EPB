#!/usr/bin/env bash
# Reset the gui-agents EC2 keypair when the local pem and the AWS-side
# public key have drifted out of sync — the failure mode that surfaces as
# "Permission denied (publickey)" from rsync/ssh in spinup.sh.
#
# What "out of sync" means in practice: the AWS keypair was deleted +
# recreated (or the local pem got replaced) at some point AFTER one or
# more instances were launched with the previous public key. AWS does not
# retain the private key for already-issued keypairs, so the old public
# key baked into ~ubuntu/.ssh/authorized_keys on those boxes can never be
# matched again. The only recovery is to terminate the orphans, replace
# the keypair, and respin each alias.
#
# Usage:
#   ./reset_keypair.sh                       # diagnose, prompt, fix
#   ./reset_keypair.sh --yes                 # skip the confirm
#   ./reset_keypair.sh --check               # diagnose only, exit 1 on drift
#
# Optional:
#   --key-name NAME    (default: from .aws_defaults)
#   --region REGION    (default: $AWS_REGION, else $AWS_DEFAULT_REGION,
#                       else .aws_defaults, else us-east-1)
#
# Effects on a real (non-check) run, when fingerprints diverge:
#   1. Terminate every gui-agents instance launched with $KEY_NAME and
#      prune them from boxes.yaml. Filter is by `key-name`, not just the
#      Project tag, so boxes you may have launched with a different key
#      under the same tag are left alone.
#   2. Delete the AWS keypair.
#   3. Move the stale local pem to ~/.ssh/$KEY_NAME.pem.stale.<unix>.
#   4. Create a fresh keypair, saving the private key to ~/.ssh/$KEY_NAME.pem.
#
# After this runs, every alias previously in boxes.yaml needs to be respun
# via spinup.sh.
set -euo pipefail

# AWS CLI v2 pipes --output table through `less` on a TTY by default,
# which would hide the interactive confirm below the pager.
export AWS_PAGER=""

DEFAULTS_FILE="$(cd "$(dirname "$0")" && pwd)/.aws_defaults"
# shellcheck disable=SC1090
[[ -f "$DEFAULTS_FILE" ]] && source "$DEFAULTS_FILE"

KEY_NAME="${GUI_AGENTS_KEY_NAME:-}"
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-${GUI_AGENTS_REGION:-us-east-1}}}"
YES="false"
CHECK_ONLY="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --key-name) KEY_NAME="$2"; shift 2 ;;
    --region)   REGION="$2"; shift 2 ;;
    --yes|-y)   YES="true"; shift ;;
    --check)    CHECK_ONLY="true"; shift ;;
    -h|--help)  awk '/^set -euo/{exit} /^#[^!]/{sub(/^# ?/,""); print}' "$0"; exit 0 ;;
    *) echo "unknown flag: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$KEY_NAME" ]]; then
  echo "missing --key-name (and no GUI_AGENTS_KEY_NAME in .aws_defaults)" >&2
  exit 2
fi

PEM_PATH="$HOME/.ssh/$KEY_NAME.pem"
BOXES_FILE="$(cd "$(dirname "$0")" && pwd)/boxes.yaml"

# ─── fingerprint comparison ─────────────────────────────────────────────────

# AWS reports two different fingerprint formulas depending on how the keypair
# got there:
#   - create-key-pair → SHA1 of PKCS8-DER private key (20 bytes / 40 hex)
#   - import-key-pair → MD5 of public-key DER          (16 bytes / 32 hex)
# Compute both and let the caller match either against the AWS-side string.
local_sha1_fingerprint() {
  openssl pkcs8 -in "$1" -nocrypt -topk8 -outform DER 2>/dev/null \
    | openssl sha1 -c 2>/dev/null \
    | awk -F'= ' '{print $2}' \
    | tr -d ' '
}

local_md5_fingerprint() {
  openssl pkey -in "$1" -pubout -outform DER 2>/dev/null \
    | openssl md5 -c 2>/dev/null \
    | awk -F'= ' '{print $2}' \
    | tr -d ' '
}

aws_fingerprint() {
  aws ec2 describe-key-pairs \
    --region "$REGION" \
    --key-names "$KEY_NAME" \
    --query 'KeyPairs[0].KeyFingerprint' \
    --output text 2>/dev/null || true
}

if [[ ! -f "$PEM_PATH" ]]; then
  AWS_FP="$(aws_fingerprint)"
  if [[ -n "$AWS_FP" && "$AWS_FP" != "None" ]]; then
    echo "AWS keypair '$KEY_NAME' exists (fingerprint=$AWS_FP) but local pem"
    echo "$PEM_PATH is missing. AWS cannot re-emit the private key — you must"
    echo "delete the keypair and create a fresh one. Re-run with the same flags"
    echo "after confirming you don't have the pem stashed elsewhere; this"
    echo "script will then take the drift path."
    exit 2
  fi
  echo "no local pem at $PEM_PATH and no AWS keypair '$KEY_NAME'."
  echo "→ run ./aws_bootstrap.sh to create the keypair from scratch."
  exit 2
fi

LOCAL_SHA1="$(local_sha1_fingerprint "$PEM_PATH")"
LOCAL_MD5="$(local_md5_fingerprint "$PEM_PATH")"
if [[ -z "$LOCAL_SHA1" && -z "$LOCAL_MD5" ]]; then
  echo "could not compute fingerprint of $PEM_PATH (openssl error)" >&2
  exit 2
fi

AWS_FP="$(aws_fingerprint)"
if [[ -z "$AWS_FP" || "$AWS_FP" == "None" ]]; then
  echo "AWS keypair '$KEY_NAME' not found in region=$REGION."
  echo "Local pem $PEM_PATH exists but has no AWS counterpart — any instance"
  echo "previously launched with this key still has the old public key in its"
  echo "authorized_keys, but no instance can be NEWLY launched against it."
  if [[ "$CHECK_ONLY" == "true" ]]; then
    exit 1
  fi
  if [[ "$YES" != "true" ]]; then
    read -rp "Move local pem aside and create a fresh AWS keypair? [y/N] " ans
    case "$ans" in [Yy]|[Yy][Ee][Ss]) ;; *) echo "aborted"; exit 0 ;; esac
  fi
  STALE="$PEM_PATH.stale.$(date +%s)"
  mv "$PEM_PATH" "$STALE"
  echo "moved local pem → $STALE"
  aws ec2 create-key-pair --region "$REGION" --key-name "$KEY_NAME" \
    --query KeyMaterial --output text > "$PEM_PATH"
  chmod 400 "$PEM_PATH"
  echo "created AWS keypair '$KEY_NAME', saved private key to $PEM_PATH"
  exit 0
fi

echo "local pem fingerprints: SHA1=$LOCAL_SHA1   MD5=$LOCAL_MD5   ($PEM_PATH)"
echo "AWS keypair fingerprint: $AWS_FP   (key-name=$KEY_NAME, region=$REGION)"
if [[ "$AWS_FP" == "$LOCAL_SHA1" || "$AWS_FP" == "$LOCAL_MD5" ]]; then
  echo "already in sync — nothing to do."
  exit 0
fi
echo "fingerprints diverge."

if [[ "$CHECK_ONLY" == "true" ]]; then
  exit 1
fi

# ─── enumerate candidate instances + probe per-instance reachability ────────

# Filter on `key-name` (the keypair the instance was launched with) AND the
# Project tag, so this never reaches across into something unrelated under
# the same key in a shared account.
#
# A fingerprint mismatch alone doesn't tell us which boxes are actually
# orphaned: instances launched BEFORE the AWS-side keypair was replaced
# still authorize the OLD public key — which the local pem may match.
# Only instances launched AFTER the replacement have an authorized_keys
# we can no longer reach. Distinguish them with an SSH probe per host.
IDS=()
ALIASES=()
DNS_LIST=()
STATES=()
while IFS=$'\t' read -r iid alias_tag state dns; do
  [[ -z "$iid" ]] && continue
  IDS+=("$iid")
  ALIASES+=("${alias_tag:-—}")
  STATES+=("$state")
  DNS_LIST+=("${dns:-—}")
done < <(aws ec2 describe-instances \
  --region "$REGION" \
  --filters \
    "Name=tag:Project,Values=gui-agents" \
    "Name=key-name,Values=$KEY_NAME" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].[InstanceId,Tags[?Key==`alias`]|[0].Value,State.Name,PublicDnsName]' \
  --output text)

# REACHABLE   = local pem still works for ssh ubuntu@ (instance was launched
#               with the OLD AWS public key, which matches the local pem).
#               A full reset would orphan these too.
# ORPHAN      = ssh failed with "Permission denied (publickey)" — the box
#               has the now-unknown public key in authorized_keys.
# UNKNOWN     = ssh couldn't be classified (timeout, no public DNS, sshd not
#               up yet, network/SG block). Treated as orphan-eligible since
#               we can't verify reachability.
ORPHAN_IDS=()
REACHABLE_IDS=()
UNKNOWN_IDS=()
PROBE_STATUSES=()

probe_tmp="$(mktemp -t gui-agents-probe.XXXXXX)"
trap 'rm -f "$probe_tmp"' EXIT

if [[ ${#IDS[@]} -gt 0 ]]; then
  echo
  echo "Probing ${#IDS[@]} candidate(s) with ${PEM_PATH}…"
fi
for i in "${!IDS[@]}"; do
  iid="${IDS[$i]}"
  dns="${DNS_LIST[$i]}"
  state="${STATES[$i]}"
  status="UNKNOWN"
  if [[ "$state" != "running" || -z "$dns" || "$dns" == "—" ]]; then
    status="UNKNOWN"
  elif ssh \
        -i "$PEM_PATH" \
        -o BatchMode=yes \
        -o ConnectTimeout=10 \
        -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR \
        "ubuntu@$dns" true 2>"$probe_tmp"; then
    status="REACHABLE"
  elif grep -q "Permission denied (publickey)" "$probe_tmp" 2>/dev/null; then
    status="ORPHAN"
  else
    status="UNKNOWN"
  fi
  PROBE_STATUSES+=("$status")
  case "$status" in
    REACHABLE) REACHABLE_IDS+=("$iid") ;;
    ORPHAN)    ORPHAN_IDS+=("$iid") ;;
    UNKNOWN)   UNKNOWN_IDS+=("$iid") ;;
  esac
done

if [[ ${#IDS[@]} -gt 0 ]]; then
  echo
  printf "  %-12s %-22s %-10s %-50s %s\n" "ALIAS" "INSTANCE-ID" "STATE" "PUBLIC-DNS" "PROBE"
  printf "  %-12s %-22s %-10s %-50s %s\n" "-----" "-----------" "-----" "----------" "-----"
  for i in "${!IDS[@]}"; do
    printf "  %-12s %-22s %-10s %-50s %s\n" \
      "${ALIASES[$i]}" "${IDS[$i]}" "${STATES[$i]}" "${DNS_LIST[$i]}" "${PROBE_STATUSES[$i]}"
  done
  echo
  echo "  REACHABLE = ${#REACHABLE_IDS[@]}   ORPHAN = ${#ORPHAN_IDS[@]}   UNKNOWN = ${#UNKNOWN_IDS[@]}"
else
  echo
  echo "No live instances launched with key '$KEY_NAME' — only the keypair needs replacing."
fi

# Targets to terminate: orphans (definitely broken) + unknowns (unverifiable,
# can't be reached now and definitely won't be reachable after the keypair
# rotates either). Reachables are NOT in the target list — full reset would
# break them, so we refuse to proceed if any exist.
#
# Build the target array via guarded appends. macOS bash 3.2 treats empty
# initialized arrays as unset for `[@]` expansion under `set -u`, which
# would otherwise error here.
TARGET_IDS=()
[[ ${#ORPHAN_IDS[@]} -gt 0 ]] && TARGET_IDS+=("${ORPHAN_IDS[@]}")
[[ ${#UNKNOWN_IDS[@]} -gt 0 ]] && TARGET_IDS+=("${UNKNOWN_IDS[@]}")

if [[ ${#REACHABLE_IDS[@]} -gt 0 ]]; then
  echo
  echo "${#REACHABLE_IDS[@]} reachable instance(s) still authorize the local pem."
  echo "A full reset (deleting the AWS keypair + regenerating) would also orphan them,"
  echo "because their authorized_keys would no longer match the new pem."
  echo
  echo "Recommended: terminate the orphan/unknown box(es) above with"
  echo "  ./teardown.sh --alias <name>"
  echo "for each one, then sort out the keypair separately. This script will not"
  echo "do a destructive full reset while reachable boxes exist."
  exit 1
fi

if [[ ${#TARGET_IDS[@]} -eq 0 ]]; then
  echo
  echo "Nothing to terminate. Proceeding to keypair replacement."
fi

if [[ "$YES" != "true" ]]; then
  echo
  echo "This will: (1) terminate ${#TARGET_IDS[@]} instance(s) above, (2) delete the"
  echo "AWS keypair, (3) move local pem aside, (4) create a fresh keypair."
  echo "Every alias listed will need to be respun via spinup.sh."
  read -rp "Proceed? [y/N] " ans
  case "$ans" in [Yy]|[Yy][Ee][Ss]) ;; *) echo "aborted"; exit 0 ;; esac
fi

# ─── terminate orphans + prune boxes.yaml ───────────────────────────────────

if [[ ${#TARGET_IDS[@]} -gt 0 ]]; then
  aws ec2 terminate-instances \
    --region "$REGION" \
    --instance-ids "${TARGET_IDS[@]}" >/dev/null
  echo "Termination requested for ${#TARGET_IDS[@]} instance(s). Waiting…"
  aws ec2 wait instance-terminated \
    --region "$REGION" \
    --instance-ids "${ORPHAN_IDS[@]}"
  echo "Terminated."

  # Prune blocks whose instance_id matches one we just terminated. Mirrors
  # teardown.sh's awk block — match on instance_id (authoritative key) and
  # preserve everything else verbatim.
  if [[ -s "$BOXES_FILE" ]]; then
    ids_csv="$(IFS=,; echo "${ORPHAN_IDS[*]}")"
    tmp_boxes="$(mktemp -t gui-agents-boxes.XXXXXX)"
    awk -v ids="$ids_csv" '
      BEGIN {
        n = split(ids, arr, ",")
        for (i=1; i<=n; i++) want[arr[i]] = 1
        block = ""; in_block = 0; block_iid = ""
      }
      function flush() {
        if (!in_block) return
        if (!(block_iid in want)) printf "%s", block
        block = ""; in_block = 0; block_iid = ""
      }
      /^[[:space:]]*-[[:space:]]*alias:/ {
        flush()
        block = $0 "\n"; in_block = 1
        next
      }
      in_block && /^[[:space:]]*instance_id:/ {
        v = $0
        sub(/^[[:space:]]*instance_id:[[:space:]]*/, "", v)
        sub(/[[:space:]]*$/, "", v)
        block_iid = v
        block = block $0 "\n"
        next
      }
      in_block { block = block $0 "\n"; next }
      { print }
      END { flush() }
    ' "$BOXES_FILE" > "$tmp_boxes"
    before="$(wc -l < "$BOXES_FILE" | tr -d ' ')"
    after="$(wc -l < "$tmp_boxes" | tr -d ' ')"
    mv "$tmp_boxes" "$BOXES_FILE"
    echo "Pruned $BOXES_FILE (lines: $before → $after)"
  fi
fi

# ─── replace keypair ────────────────────────────────────────────────────────

echo
echo "── replacing keypair '$KEY_NAME' ──"
aws ec2 delete-key-pair --region "$REGION" --key-name "$KEY_NAME"
echo "deleted AWS keypair."

STALE="$PEM_PATH.stale.$(date +%s)"
mv "$PEM_PATH" "$STALE"
echo "moved local pem → $STALE"

aws ec2 create-key-pair \
  --region "$REGION" \
  --key-name "$KEY_NAME" \
  --query KeyMaterial \
  --output text > "$PEM_PATH"
chmod 400 "$PEM_PATH"
echo "created fresh keypair, saved private key to $PEM_PATH"

echo
echo "Done. Respin each alias with:"
echo "  ./infra/dispatcher/spinup.sh --alias <name> --config-template <file>"
