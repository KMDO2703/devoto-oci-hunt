#!/usr/bin/env bash
# Un solo pase de intento de creación de la VM devoto-secretaria.
# El cron de GitHub Actions lo re-invoca cada ~10 min. Idempotente.
set -uo pipefail
export SUPPRESS_LABEL_WARNING=True

TENANCY="ocid1.tenancy.oc1..aaaaaaaaehxzu6ygf64rpdmlhgumx66hehyo27nt3747muptmmseojtyo6iq"
SUBNET="ocid1.subnet.oc1.eu-frankfurt-1.aaaaaaaa6ni7yofxozrefxpyfnmwe5r3x3xzr5ezpngo3ocwowajdfzylk6q"
IMAGE="ocid1.image.oc1.eu-frankfurt-1.aaaaaaaa33mxho6qsnmm4yu7xo3nrnvjubiimgqpsc5ycpoakz6pb4cts2ma"
SSH_KEY_FILE="devoto_oracle.pub"
DISPLAY_NAME="devoto-secretaria"
SHAPE="VM.Standard.A1.Flex"
ADS=( "dZbC:EU-FRANKFURT-1-AD-1" "dZbC:EU-FRANKFURT-1-AD-2" "dZbC:EU-FRANKFURT-1-AD-3" )

log(){ echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] $*"; }

# --- Idempotencia: si ya existe una instancia no terminada, no crear otra ---
EXISTING=$(oci compute instance list --compartment-id "$TENANCY" --display-name "$DISPLAY_NAME" --output json 2>/dev/null \
  | python3 -c "
import json,sys
try:
    d=json.load(sys.stdin); i=[x for x in d.get('data',[]) if x.get('lifecycle-state')!='TERMINATED']
    print(i[0]['id'] if i else '')
except Exception:
    print('')" 2>/dev/null)

if [ -n "$EXISTING" ]; then
  log "Ya existe instancia $EXISTING. Nada que hacer."
  echo "ALREADY_EXISTS" > hunt_status.txt
  exit 0
fi

for AD in "${ADS[@]}"; do
  log "Intentando en $AD..."
  OUT=$(oci compute instance launch \
    --compartment-id "$TENANCY" --availability-domain "$AD" \
    --shape "$SHAPE" --shape-config '{"ocpus":2,"memoryInGBs":12}' \
    --display-name "$DISPLAY_NAME" --image-id "$IMAGE" --subnet-id "$SUBNET" \
    --assign-public-ip true --ssh-authorized-keys-file "$SSH_KEY_FILE" \
    --output json 2>&1)
  ST=$?
  if [ $ST -eq 0 ]; then
    IID=$(echo "$OUT" | python3 -c "import json,sys;print(json.load(sys.stdin)['data']['id'])" 2>/dev/null)
    log "CREADA. OCID: $IID en $AD"
    oci compute instance get --instance-id "$IID" --wait-for-state RUNNING --max-wait-seconds 240 >/dev/null 2>&1 || true
    IP=$(oci compute instance list-vnics --instance-id "$IID" --output json 2>/dev/null \
      | python3 -c "
import json,sys
try:
    d=json.load(sys.stdin); print(d['data'][0].get('public-ip') or 'desconocida')
except Exception:
    print('desconocida')" 2>/dev/null)
    log "IP publica: $IP"
    printf 'CREATED\n%s\n%s\n%s\n' "$IID" "$AD" "$IP" > hunt_status.txt
    exit 0
  fi
  if echo "$OUT" | grep -qiE "NotAuthenticated|AuthorizationFailed|Could not find config|Failed to load key|InvalidSignature|NotAuthorizedOrNotFound"; then
    log "ERROR de autenticacion/config: $OUT"
    echo "AUTH_ERROR" > hunt_status.txt
    exit 1
  fi
  if echo "$OUT" | grep -qi "Out of host capacity"; then
    log "Sin capacidad en $AD."
  else
    log "Error transitorio en $AD: $(echo "$OUT" | tr '\n' ' ' | head -c 200)"
  fi
done

log "Pase completo sin capacidad. El cron reintentara."
echo "NO_CAPACITY" > hunt_status.txt
exit 0
