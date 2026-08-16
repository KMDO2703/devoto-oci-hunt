#!/usr/bin/env bash
# Bucle interno de intentos de creación de la VM devoto-secretaria.
# Corre ~5h dentro de un solo job de GitHub Actions, intentando cada 5 min.
# El concurrency del workflow encadena un job con el siguiente => cobertura continua
# sin depender de la (poco fiable) puntualidad del cron de GitHub.
set -uo pipefail
export SUPPRESS_LABEL_WARNING=True

TENANCY="ocid1.tenancy.oc1..aaaaaaaaehxzu6ygf64rpdmlhgumx66hehyo27nt3747muptmmseojtyo6iq"
SUBNET="ocid1.subnet.oc1.eu-frankfurt-1.aaaaaaaa6ni7yofxozrefxpyfnmwe5r3x3xzr5ezpngo3ocwowajdfzylk6q"
IMAGE="ocid1.image.oc1.eu-frankfurt-1.aaaaaaaa33mxho6qsnmm4yu7xo3nrnvjubiimgqpsc5ycpoakz6pb4cts2ma"
SSH_KEY_FILE="devoto_oracle.pub"
DISPLAY_NAME="devoto-secretaria"
SHAPE="VM.Standard.A1.Flex"
# Se prueban DOS tallas por zona: primero la grande y, si no hay hueco, la de
# reserva. Un host con 1 OCPU libre concede 1/6 pero rechaza 2/12, así que pedir
# solo la grande deja fuera la mitad de las oportunidades (44 días sin capacidad
# con 2/12 en exclusiva, 2026-08-16). 6 GB sobran: DEVOTO usa ~800 MB.
SHAPE_CONFIGS=( '{"ocpus":2,"memoryInGBs":12}' '{"ocpus":1,"memoryInGBs":6}' )
ADS=( "dZbC:EU-FRANKFURT-1-AD-1" "dZbC:EU-FRANKFURT-1-AD-2" "dZbC:EU-FRANKFURT-1-AD-3" )

SLEEP_BETWEEN_PASSES=300        # 5 min entre pasadas completas
RUN_SECONDS=$(( 5 * 3600 ))     # este job vive ~5h; luego lo releva el siguiente
DEADLINE=$(( $(date +%s) + RUN_SECONDS ))

log(){ echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] $*"; }

instance_exists() {
  oci compute instance list --compartment-id "$TENANCY" --display-name "$DISPLAY_NAME" --output json 2>/dev/null \
    | python3 -c "
import json,sys
try:
    d=json.load(sys.stdin); i=[x for x in d.get('data',[]) if x.get('lifecycle-state')!='TERMINATED']
    print(i[0]['id'] if i else '')
except Exception:
    print('')" 2>/dev/null
}

# --- Idempotencia inicial ---
EXISTING=$(instance_exists)
if [ -n "$EXISTING" ]; then
  log "Ya existe instancia $EXISTING. Nada que hacer."
  echo "ALREADY_EXISTS" > hunt_status.txt
  exit 0
fi

pass_num=0
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  pass_num=$((pass_num+1))
  log "=== Pasada #$pass_num ==="
  for AD in "${ADS[@]}"; do
    for CFG in "${SHAPE_CONFIGS[@]}"; do
      log "Intentando en $AD con $CFG..."
      OUT=$(oci compute instance launch \
        --compartment-id "$TENANCY" --availability-domain "$AD" \
        --shape "$SHAPE" --shape-config "$CFG" \
        --display-name "$DISPLAY_NAME" --image-id "$IMAGE" --subnet-id "$SUBNET" \
        --assign-public-ip true --ssh-authorized-keys-file "$SSH_KEY_FILE" \
        --output json 2>&1)
      ST=$?
      if [ $ST -eq 0 ]; then
        IID=$(echo "$OUT" | python3 -c "import json,sys;print(json.load(sys.stdin)['data']['id'])" 2>/dev/null)
        log "CREADA. OCID: $IID en $AD con $CFG"
        oci compute instance get --instance-id "$IID" --wait-for-state RUNNING --max-wait-seconds 240 >/dev/null 2>&1 || true
        IP=$(oci compute instance list-vnics --instance-id "$IID" --output json 2>/dev/null \
          | python3 -c "
import json,sys
try:
    d=json.load(sys.stdin); print(d['data'][0].get('public-ip') or 'desconocida')
except Exception:
    print('desconocida')" 2>/dev/null)
        log "IP publica: $IP"
        printf 'CREATED\n%s\n%s\n%s\n%s\n' "$IID" "$AD" "$IP" "$CFG" > hunt_status.txt
        exit 0
      fi
      if echo "$OUT" | grep -qiE "NotAuthenticated|AuthorizationFailed|Could not find config|Failed to load key|InvalidSignature|NotAuthorizedOrNotFound"; then
        log "ERROR de autenticacion/config: $OUT"
        echo "AUTH_ERROR" > hunt_status.txt
        exit 1
      fi
      # LimitExceeded = ya se consumió la cuota Always Free (p.ej. otra VM viva):
      # insistir con la talla grande no sirve, pero sí probar la siguiente.
      if echo "$OUT" | grep -qi "Out of host capacity"; then
        log "Sin capacidad en $AD para $CFG."
      elif echo "$OUT" | grep -qi "LimitExceeded"; then
        log "Cuota agotada para $CFG en $AD."
      else
        log "Error transitorio en $AD ($CFG): $(echo "$OUT" | tr '\n' ' ' | head -c 200)"
      fi
    done
  done
  # ¿Nos queda tiempo para otra pasada tras dormir? Si no, salimos y el siguiente job releva.
  if [ "$(( $(date +%s) + SLEEP_BETWEEN_PASSES ))" -ge "$DEADLINE" ]; then
    break
  fi
  sleep "$SLEEP_BETWEEN_PASSES"
done

log "Presupuesto de tiempo del job agotado ($pass_num pasadas). El siguiente job releva."
echo "TIME_BUDGET_EXHAUSTED" > hunt_status.txt
exit 0
