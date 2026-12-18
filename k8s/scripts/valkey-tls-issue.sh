#!/bin/bash
# Sourced by apply-secrets.sh and rotate-valkey-tls.sh.
#   valkey_tls_issue OUTDIR NAMESPACE   -> OUTDIR/ca.crt, OUTDIR/tls.crt, OUTDIR/tls.key
# A private CA and a server certificate it signs, for every Valkey node:
# CA:FALSE, serverAuth + clientAuth (nodes are clients of each other on the cluster bus and
# for replication), SANs for the per-pod names of the headless Service valkey-nodes.
# Verifying clients (rustls in GLIDE) reject a self-signed CA certificate used as the server
# certificate (CaUsedAsEndEntity), so the two must be separate. The CA key never leaves OUTDIR,
# and callers delete it: a new certificate later means a new CA and a rotation.
valkey_tls_issue() {
  local out=$1 ns=$2 san
  san="DNS:*.valkey-nodes.$ns.svc.cluster.local,DNS:*.valkey-nodes.$ns.svc,DNS:*.valkey-nodes"
  openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=wordpress-valkey internal CA" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:0" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$out/ca.key" -out "$out/ca.crt" 2>/dev/null
  openssl req -newkey rsa:3072 -nodes -subj "/CN=valkey-nodes.$ns.svc" \
    -keyout "$out/tls.key" -out "$out/tls.csr" 2>/dev/null
  printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=%s\n' \
    "$san" > "$out/tls.ext"
  openssl x509 -req -in "$out/tls.csr" -CA "$out/ca.crt" -CAkey "$out/ca.key" -CAcreateserial \
    -days 3650 -extfile "$out/tls.ext" -out "$out/tls.crt" 2>/dev/null
  rm -f "$out/ca.key" "$out/ca.srl" "$out/tls.csr" "$out/tls.ext"
  openssl verify -CAfile "$out/ca.crt" "$out/tls.crt" >/dev/null
}
