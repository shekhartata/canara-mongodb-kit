#!/bin/bash
# =====================================================================
# 02  TLS certificate for this server.          Runbook "TLS certificates"
#     Run on ALL 5 SERVERS, in two passes:
#       sudo ./02-tls.sh request   -> creates the key and the CSR for the bank PKI team
#       sudo ./02-tls.sh install   -> after <fqdn>.crt and ca.pem are placed in /etc/mongodb/certs
# =====================================================================
source "$(dirname "$0")/lib/common.sh"
need_root; load_env; start_log; detect_role
[ "$ROLE" = unknown ] && die "$(this_host) is not listed in kit.env"
H=$(this_host)
mkdir -p "$CERT_DIR" && cd "$CERT_DIR" || exit 1

case "${1:-}" in
  request)
    step "Create the private key and certificate request for $H"
    SAN="DNS:${H},DNS:$(hostname -s)"
    case "$ROLE" in om-active|om-passive) SAN="${SAN},DNS:${OM_ALIAS}" ;; esac
    if [ -f "$H.key" ]; then
      warn "$CERT_DIR/$H.key already exists - keeping it (delete it to start over)"
      [ -f "$H.csr" ] || openssl req -new -key "$H.key" -out "$H.csr" -subj "/C=IN/O=Canara Bank/OU=MongoDB/CN=${H}" \
        -addext "subjectAltName=${SAN}" -addext "extendedKeyUsage=serverAuth,clientAuth"
    else
      openssl req -new -newkey rsa:3072 -nodes -keyout "$H.key" -out "$H.csr" \
        -subj "/C=IN/O=Canara Bank/OU=MongoDB/CN=${H}" \
        -addext "subjectAltName=${SAN}" -addext "extendedKeyUsage=serverAuth,clientAuth" 2>/dev/null
      chmod 600 "$H.key"
    fi
    openssl req -in "$H.csr" -noout -text | grep -A1 'Subject Alternative Name' | sed 's/^/         /'
    ok "Send $CERT_DIR/$H.csr to the bank PKI team."
    info "When $H.crt and the CA chain ca.pem come back, copy both into $CERT_DIR and run: sudo ./02-tls.sh install"
    ;;
  install)
    step "Install the signed certificate for $H"
    [ -f "$H.key" ] || die "$H.key missing - run 'request' first"
    [ -f "$H.crt" ] || die "$CERT_DIR/$H.crt missing - copy the signed certificate here"
    [ -f ca.pem ]   || die "$CERT_DIR/ca.pem missing - copy the bank CA chain here"
    openssl verify -CAfile ca.pem "$H.crt" | grep -q ': OK' || die "Certificate does not verify against ca.pem"
    [ "$(openssl x509 -noout -modulus -in "$H.crt" | md5sum)" = "$(openssl rsa -noout -modulus -in "$H.key" 2>/dev/null | md5sum)" ] \
      || die "$H.crt does not match $H.key"
    openssl x509 -in "$H.crt" -noout -ext subjectAltName | grep -q "DNS:$H" || die "$H is not in the certificate's Subject Alternative Name"
    openssl x509 -in "$H.crt" -noout -checkend 2592000 >/dev/null || warn "Certificate expires within 30 days"
    cat "$H.key" "$H.crt" > "$H.pem" && ln -sf "$H.pem" server.pem
    chmod 600 "$H.key" "$H.pem" && chmod 644 ca.pem "$H.crt"
    id mongodb >/dev/null 2>&1 && chown mongodb:mongodb "$H.pem" ca.pem
    ok "server.pem -> $H.pem; expires $(openssl x509 -in "$H.crt" -noout -enddate | cut -d= -f2)"
    case "$ROLE" in
      prod)       ok "Next: ./06-agent.sh (after Ops Manager is ready)" ;;
      om-active)  ok "Next: ./03-backing-dbs.sh" ;;
      om-passive) ok "Next: ./09-passive-om.sh build (after Steps 3 to 8 on the active host)" ;;
    esac
    ;;
  *) echo "Usage: sudo $0 request | install"; exit 1 ;;
esac
