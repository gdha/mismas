#!/usr/bin/env bash
# Audit TLS chains for CA certificates whose public key is ECDSA P-256.
# Usage: chain-p256-audit.sh [-p port] [-t timeout] host [host ...]
# Or pass one hostname[:port] per line on stdin (with no host arguments).
set -u

port=443
timeout=12

usage() {
  cat <<HELP
Usage: ${0##*/} [-p port] [-t seconds] host [host ...]
       ${0##*/} [-p port] [-t seconds] < hosts.txt

Audit the TLS certificates sent by each host for CA certificates whose
public key is ECDSA P-256 (secp256r1). The leaf/server key is reported
separately. This script does not check hybrid TLS key exchange.

Options:
  -p port      TLS port to connect to (default: 443)
  -t seconds   Connection timeout per host (default: 12)
  -h, --help   Show this help and exit

Input:
  Hosts may be given as arguments, one per line on standard input, or as
  hostname:port / [IPv6-address]:port. Input lines may contain comments
  beginning with #.

Results describe the peer-supplied chain observed by this handshake.
Servers can omit roots or serve alternate chains, so a clear result should
be checked against paths built by the target browsers/platforms.
HELP
}

if [[ ${1:-} == --help || ( $# -eq 0 && -t 0 ) ]]; then
  usage
  exit 0
fi
while getopts ':p:t:h' opt; do
  case "$opt" in
    p) port=$OPTARG ;;
    t) timeout=$OPTARG ;;
    h) usage; exit 0 ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
command -v openssl >/dev/null 2>&1 || { echo 'ERROR: openssl is required' >&2; exit 2; }

if (($#)); then
  hosts=("$@")
else
  hosts=()
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%%#*}
    line=${line//[$'\t\r ']/}
    [[ -n $line ]] && hosts+=("$line")
  done
fi
((${#hosts[@]})) || usage

# Temporary files are removed even on interruption.
tmpdir=$(mktemp -d) || exit 2
trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM

for input in "${hosts[@]}"; do
  host=$input
  target_port=$port
  if [[ $input =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
    host=${BASH_REMATCH[1]}; target_port=${BASH_REMATCH[2]}
  elif [[ $input =~ ^([^:]+):([0-9]+)$ ]]; then
    host=${BASH_REMATCH[1]}; target_port=${BASH_REMATCH[2]}
  fi
  echo "=== $host:$target_port ==="
  chainfile="$tmpdir/chain.pem"
  : > "$chainfile"
  # -showcerts captures the peer-provided leaf and intermediate certificates;
  # the trusted root is often omitted by servers and should not be inferred.
  if ! timeout "$timeout" openssl s_client -connect "${host}:${target_port}" -servername "$host" -showcerts </dev/null 2>"$tmpdir/s_client.err" | awk '
    /-----BEGIN CERTIFICATE-----/ { printing=1 }
    printing { print }
    /-----END CERTIFICATE-----/ { printing=0 }
  ' > "$chainfile"; then
    echo "RESULT: HANDSHAKE_ERROR (see stderr below)"
    sed 's/^/  /' "$tmpdir/s_client.err"
    continue
  fi
  count=$(grep -c -- '-----BEGIN CERTIFICATE-----' "$chainfile" || true)
  if ((count == 0)); then
    echo "RESULT: NO_CERTIFICATES (handshake failed or server sent no chain)"
    sed 's/^/  /' "$tmpdir/s_client.err"
    continue
  fi

  # Split the PEM stream and inspect each cert. Certificate 1 is the site leaf;
  # subsequent certificates are server-supplied CA candidates (usually intermediates).
  awk -v d="$tmpdir" '
    /-----BEGIN CERTIFICATE-----/ { n++; f=sprintf("%s/cert-%03d.pem",d,n) }
    f { print > f }
    /-----END CERTIFICATE-----/ { close(f); f="" }
  ' "$chainfile"
  flagged=0
  for ((i=1; i<=count; i++)); do
    cert=$(printf '%s/cert-%03d.pem' "$tmpdir" "$i")
    subject=$(openssl x509 -in "$cert" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject=//')
    issuer=$(openssl x509 -in "$cert" -noout -issuer -nameopt RFC2253 2>/dev/null | sed 's/^issuer=//')
    keyinfo=$(openssl x509 -in "$cert" -noout -text 2>/dev/null)
    spki=$(printf '%s\n' "$keyinfo" | sed -n '/Public Key Algorithm:/p; /Public-Key:/p' | tr '\n' ' ')
    curve=$(printf '%s\n' "$keyinfo" | sed -n 's/.*ASN1 OID: //p' | head -n1)
    if ((i == 1)); then
      role=LEAF
      echo "LEAF_KEY: ${spki:-unknown}${curve:+; curve=$curve}"
      continue
    fi
    # A CA is established by Basic Constraints (CA:TRUE); do not label a
    # non-CA certificate by position alone. Key type plus curve identifies P-256.
    is_ca=$(openssl x509 -in "$cert" -noout -ext basicConstraints 2>/dev/null | grep -q 'CA:TRUE' && echo yes || echo no)
    if [[ $is_ca == yes ]]; then role=CA; else role=NON_CA_CHAIN_CERT; fi
    echo "CERT_$i [$role]: subject=${subject:-unknown}; issuer=${issuer:-unknown}; key=${spki:-unknown}${curve:+; curve=$curve}"
    if [[ $is_ca == yes && "$keyinfo" == *'id-ecPublicKey'* && ( "$keyinfo" == *'prime256v1'* || "$keyinfo" == *'secp256r1'* ) ]]; then
      echo "  FINDING: ECDSA_P256_CA_KEY"
      flagged=1
    fi
  done
  if ((flagged)); then
    echo 'RESULT: P256_CA_FOUND in peer-supplied chain'
  else
    echo 'RESULT: NO_P256_CA_FOUND in peer-supplied chain'
    echo 'NOTE: Server-supplied chain may omit a root; verify the actual path built by target browsers/platforms and any alternate chains.'
  fi
  echo 'NOTE: Server key algorithm and TLS hybrid key exchange are separate checks; this script does not assess hybrid negotiation.'
done
