#!/usr/bin/env bash
# =============================================================================
# GATE: test_presupuesto_a_remito_race.sh
# CHANGE: presupuesto-a-remito (20261096000001), tasks.md 2.8 —
#         rpc_convert_quote_to_delivery_note con DOS conexiones reales.
#
# Mismo guion determinista que test_presupuesto_a_venta_race.sh (portero con
# advisory lock exclusivo; A ejecuta y queda con la transacción abierta; B debe
# verse BLOQUEADA en un lock de fila antes de soltar a A).
#
# Casos:
#   (1) remito abierto vs venta del mismo presupuesto -> la venta recibe
#       quote_invalid_state;
#   (1r) venta abierta vs remito -> el remito recibe quote_invalid_state;
#   (2) remito vs remito, claves distintas -> un solo remito;
#   (3) misma clave en paralelo -> B hace replay del mismo remito;
#   (4) anulación abierta vs edición del presupuesto -> la edición espera y
#       entra sobre el presupuesto ya reabierto;
#   (5) ROUNDS rondas de dos conversiones a remito de presupuestos distintos con
#       los mismos dos productos: ningún 40P01.
#
# Uso:
#   DB_URL=postgresql://postgres:postgres@127.0.0.1:54322/postgres \
#     bash supabase/tests/test_presupuesto_a_remito_race.sh
# =============================================================================
set -uo pipefail

DB_URL="${DB_URL:-postgresql://postgres:postgres@127.0.0.1:54322/postgres}"
ADVISORY_KEY=961096001
TMP_DIR="$(mktemp -d)"
RUN="prrace$$"

q() { psql "$DB_URL" -v ON_ERROR_STOP=1 -X -q -t -A -c "$1"; }

USER_ID=""
ACCOUNT_ID=""
GATE_PID=""

cleanup() {
  [ -n "${GATE_PID:-}" ] && kill "$GATE_PID" 2>/dev/null
  psql "$DB_URL" -X -q -t -A -c "
    SELECT pg_terminate_backend(pid) FROM pg_stat_activity
    WHERE application_name LIKE '${RUN}%' AND pid <> pg_backend_pid();" >/dev/null 2>&1
  if [ -n "$ACCOUNT_ID" ]; then
    psql "$DB_URL" -X -q -t -A >/dev/null 2>&1 <<SQL
DO \$\$
DECLARE v_account uuid := '$ACCOUNT_ID'; v_user uuid := '$USER_ID'; v_table text;
BEGIN
  SET session_replication_role = replica;
  DELETE FROM public.cash_movements WHERE session_id IN (
    SELECT cs.id FROM public.cash_sessions cs JOIN public.cashboxes cb ON cb.id = cs.cashbox_id
    JOIN public.branches b ON b.id = cb.branch_id WHERE b.account_id = v_account);
  DELETE FROM public.cash_sessions WHERE cashbox_id IN (
    SELECT cb.id FROM public.cashboxes cb JOIN public.branches b ON b.id = cb.branch_id WHERE b.account_id = v_account);
  DELETE FROM public.cashboxes WHERE branch_id IN (SELECT id FROM public.branches WHERE account_id = v_account);
  FOR v_table IN
    SELECT c.table_name
    FROM   information_schema.columns c
    JOIN   information_schema.tables  t ON t.table_schema = c.table_schema AND t.table_name = c.table_name
    WHERE  c.table_schema = 'public' AND c.column_name = 'account_id'
      AND  t.table_type = 'BASE TABLE' AND c.table_name <> 'accounts'
  LOOP
    EXECUTE format('DELETE FROM public.%I WHERE account_id = \$1', v_table) USING v_account;
  END LOOP;
  DELETE FROM public.accounts              WHERE id = v_account;
  DELETE FROM public.account_members       WHERE user_id = v_user;
  DELETE FROM public.profiles              WHERE id = v_user;
  DELETE FROM public.email_logs            WHERE user_id = v_user;
  DELETE FROM public.analytics_events      WHERE user_id = v_user;
  DELETE FROM public.operation_idempotency WHERE user_id = v_user;
  DELETE FROM auth.users                   WHERE id = v_user;
  SET session_replication_role = DEFAULT;
END \$\$;
SQL
  fi
  rm -rf "$TMP_DIR"
}

fail() {
  echo "GATE PRESUPUESTO-A-REMITO-RACE FAILED: $*" >&2
  for f in "$TMP_DIR"/*; do
    [ -f "$f" ] && { echo "--- $(basename "$f") ---" >&2; grep -v 'send_email_log_webhook' "$f" | head -20 >&2; }
  done
  cleanup
  exit 1
}

# ── Fixture: cuenta real vía handle_new_user, cliente, producto con stock ─────
EMAIL="presupuesto-a-remito-race-$RUN@test.local"
psql "$DB_URL" -v ON_ERROR_STOP=1 -X -q -t -A >/dev/null <<SQL || fail "no se pudo armar el fixture"
DO \$\$
DECLARE
  v_user    uuid := gen_random_uuid();
  v_account uuid;
  v_branch  uuid;
  v_product uuid;
  v_product2 uuid;
BEGIN
  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
  VALUES (v_user, 'authenticated', 'authenticated', '$EMAIL', now(), now(),
          jsonb_build_object('name', 'Gate PR Race', 'phone', '', 'locality', '', 'province', ''));
  SELECT account_id INTO v_account FROM public.account_members WHERE user_id = v_user ORDER BY created_at LIMIT 1;
  IF v_account IS NULL THEN RAISE EXCEPTION 'SETUP FAILED: handle_new_user no creó la cuenta'; END IF;
  SELECT id INTO v_branch FROM public.branches WHERE account_id = v_account ORDER BY created_at LIMIT 1;
  INSERT INTO public.clients (user_id, account_id, name) VALUES (v_user, v_account, 'Cliente PR Race');
  INSERT INTO public.products (user_id, account_id, name, sku, cost, price)
  VALUES (v_user, v_account, 'Producto PR Race', 'PR-RACE-1', 10, 100) RETURNING id INTO v_product;
  PERFORM public.c21_apply_branch_stock_delta(v_account, v_product, v_branch, 1000);
  INSERT INTO public.products (user_id, account_id, name, sku, cost, price)
  VALUES (v_user, v_account, 'Producto PR Race 2', 'PR-RACE-2', 10, 100) RETURNING id INTO v_product2;
  PERFORM public.c21_apply_branch_stock_delta(v_account, v_product2, v_branch, 1000);
END \$\$;
SQL
USER_ID=$(q "SELECT id FROM auth.users WHERE email = '$EMAIL';")
[ -n "$USER_ID" ] || fail "el fixture no creó el usuario"
ACCOUNT_ID=$(q "SELECT account_id FROM public.account_members WHERE user_id = '$USER_ID' ORDER BY created_at LIMIT 1;")
CLIENT_ID=$(q "SELECT id FROM public.clients WHERE account_id = '$ACCOUNT_ID' LIMIT 1;")
PRODUCT_ID=$(q "SELECT id FROM public.products WHERE account_id = '$ACCOUNT_ID' AND sku = 'PR-RACE-1';")
PRODUCT2_ID=$(q "SELECT id FROM public.products WHERE account_id = '$ACCOUNT_ID' AND sku = 'PR-RACE-2';")
BRANCH_ID=$(q "SELECT id FROM public.branches WHERE account_id = '$ACCOUNT_ID' ORDER BY created_at LIMIT 1;")
PM_CREDIT=$(q "SELECT id FROM public.payment_methods WHERE account_id = '$ACCOUNT_ID' AND kind = 'credit' AND is_active AND deleted_at IS NULL ORDER BY sort_order LIMIT 1;")
[ -n "$ACCOUNT_ID" ] && [ -n "$CLIENT_ID" ] && [ -n "$PRODUCT_ID" ] && [ -n "$PRODUCT2_ID" ] && [ -n "$PM_CREDIT" ] && [ -n "$BRANCH_ID" ] || fail "el fixture no devolvió cuenta/cliente/producto/forma de pago"

CLAIMS="SELECT set_config('request.jwt.claims', json_build_object('sub', '$USER_ID', 'role', 'authenticated')::text, true);
SELECT set_config('request.jwt.claim.sub', '$USER_ID', true);"

# Alta de un presupuesto por la RPC (enviado o no). Devuelve el id.
new_quote() {
  psql "$DB_URL" -v ON_ERROR_STOP=1 -X -q -t -A <<SQL | grep -o 'QID=[0-9a-f-]*' | sed 's/QID=//'
BEGIN;
$CLAIMS
WITH q AS (
  SELECT (public.rpc_create_quote('$CLIENT_ID'::uuid, NULL, NULL, NULL,
           jsonb_build_array(jsonb_build_object('product_id', '$PRODUCT_ID'::uuid, 'unit_id', NULL,
             'quantity', 1, 'price', 100, 'subtotal', 100, 'description', NULL)))->>'id')::uuid AS id)
SELECT 'QID=' || id FROM q;
COMMIT;
SQL
}
send_quote() {
  psql "$DB_URL" -v ON_ERROR_STOP=1 -X -q -t -A >/dev/null <<SQL
BEGIN;
$CLAIMS
SELECT public.rpc_transition_quote('$1'::uuid, 'sent', NULL);
COMMIT;
SQL
}

dn_sql() {      # $1 = clave, $2 = presupuesto
  echo "SELECT 'RES=' || public.rpc_convert_quote_to_delivery_note('$1', '$2'::uuid, 1, '$BRANCH_ID'::uuid, NULL, NULL)::text;"
}
sale_sql() {    # $1 = clave, $2 = presupuesto
  echo "SELECT 'RES=' || public.rpc_convert_quote_to_sale('$1', '$2'::uuid, 1, '$PM_CREDIT'::uuid, NULL, NULL, NULL, NULL)::text;"
}

dn_count() { q "SELECT count(*) FROM public.delivery_notes WHERE source_quote_id = '$1';"; }
quote_status() { q "SELECT status FROM public.quotes WHERE id = '$1';"; }

wait_for() {  # $1 = condición SQL (boolean), $2 = descripción
  local ok=""
  for _ in $(seq 1 400); do
    ok=$(q "SELECT ($1)::text;")
    [ "$ok" = "true" ] && return 0
    q "SELECT pg_sleep(0.05);" >/dev/null
  done
  fail "timeout esperando: $2"
}

# Corre un caso: A ejecuta $2 y queda con la transacción abierta; B ejecuta $3
# y debe bloquearse en un lock de fila/transacción antes de soltar a A.
race() {
  local name="$1" sql_a="$2" sql_b="$3"
  PGAPPNAME="${RUN}-gate" psql "$DB_URL" -X -q -t -A >/dev/null 2>&1 <<SQL &
SELECT pg_advisory_lock($ADVISORY_KEY);
SELECT pg_sleep(120);
SQL
  GATE_PID=$!
  wait_for "EXISTS (SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND objid = $ADVISORY_KEY AND granted)" "el portero de $name"

  PGAPPNAME="${RUN}-a" psql "$DB_URL" -v ON_ERROR_STOP=1 -X -q -t -A > "$TMP_DIR/$name.a" 2>&1 <<SQL &
SET statement_timeout = '60s';
BEGIN;
$CLAIMS
$sql_a
SELECT pg_advisory_xact_lock_shared($ADVISORY_KEY);
COMMIT;
SQL
  local pid_a=$!
  wait_for "EXISTS (SELECT 1 FROM pg_stat_activity WHERE application_name = '${RUN}-a' AND wait_event = 'advisory')" "que A termine su operación y retenga sus locks ($name)"

  PGAPPNAME="${RUN}-b" psql "$DB_URL" -v ON_ERROR_STOP=1 -X -q -t -A > "$TMP_DIR/$name.b" 2>&1 <<SQL &
SET statement_timeout = '60s';
BEGIN;
$CLAIMS
$sql_b
COMMIT;
SQL
  local pid_b=$!
  wait_for "EXISTS (SELECT 1 FROM pg_stat_activity WHERE application_name = '${RUN}-b' AND wait_event_type = 'Lock' AND wait_event <> 'advisory')" "que B quede bloqueada detrás de A ($name): sin bloqueo no hay carrera"

  q "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = '${RUN}-gate';" >/dev/null
  wait "$GATE_PID" 2>/dev/null
  GATE_PID=""
  wait "$pid_a" 2>/dev/null
  wait "$pid_b" 2>/dev/null
  echo "[$name] A: $(tr '\n' ' ' < "$TMP_DIR/$name.a" | cut -c1-200)"
  echo "[$name] B: $(tr '\n' ' ' < "$TMP_DIR/$name.b" | cut -c1-200)"
}

res_json() { grep -o 'RES=.*' "$1" | head -1 | sed 's/^RES=//'; }

# ── (1) remito abierto vs venta ──────────────────────────────────────────────
Q1=$(new_quote); send_quote "$Q1"
[ -n "$Q1" ] || fail "no se creó el presupuesto de (1)"
race "1" "$(dn_sql "${RUN}-1-A" "$Q1")" "$(sale_sql "${RUN}-1-B" "$Q1")"
grep -q '"replayed": false' "$TMP_DIR/1.a" || fail "(1) A no emitió el remito"
grep -q 'quote_invalid_state' "$TMP_DIR/1.b" || fail "(1) la venta debía recibir quote_invalid_state"
[ "$(dn_count "$Q1")" = "1" ] || fail "(1) se esperaba exactamente un remito"
[ "$(q "SELECT count(*) FROM public.sales_orders WHERE source_quote_id = '$Q1';")" = "0" ] || fail "(1) quedó una orden del presupuesto"
[ "$(quote_status "$Q1")" = "delivered" ] || fail "(1) el presupuesto no quedó delivered"
echo "PASS (1): remito abierto vs venta -> un remito; la venta esperó el lock del presupuesto y recibió quote_invalid_state."

# ── (1r) venta abierta vs remito ─────────────────────────────────────────────
Q2=$(new_quote); send_quote "$Q2"
race "1r" "$(sale_sql "${RUN}-1r-A" "$Q2")" "$(dn_sql "${RUN}-1r-B" "$Q2")"
grep -q '"replayed": false' "$TMP_DIR/1r.a" || fail "(1r) A no vendió"
grep -q 'quote_invalid_state' "$TMP_DIR/1r.b" || fail "(1r) el remito debía recibir quote_invalid_state"
[ "$(dn_count "$Q2")" = "0" ] || fail "(1r) quedó un remito del presupuesto vendido"
[ "$(quote_status "$Q2")" = "accepted" ] || fail "(1r) el presupuesto no quedó accepted"
echo "PASS (1r): venta abierta vs remito -> una venta; el remito recibió quote_invalid_state."

# ── (2) remito vs remito, claves distintas ───────────────────────────────────
Q3=$(new_quote); send_quote "$Q3"
race "2" "$(dn_sql "${RUN}-2-A" "$Q3")" "$(dn_sql "${RUN}-2-B" "$Q3")"
grep -q '"replayed": false' "$TMP_DIR/2.a" || fail "(2) A no emitió"
grep -q 'quote_invalid_state' "$TMP_DIR/2.b" || fail "(2) B debía recibir quote_invalid_state"
[ "$(dn_count "$Q3")" = "1" ] || fail "(2) se esperaba un solo remito"
echo "PASS (2): dos remitos simultáneos del mismo presupuesto con claves distintas -> uno solo."

# ── (3) misma clave en paralelo ──────────────────────────────────────────────
Q4=$(new_quote); send_quote "$Q4"
race "3" "$(dn_sql "${RUN}-3" "$Q4")" "$(dn_sql "${RUN}-3" "$Q4")"
grep -q '"replayed": false' "$TMP_DIR/3.a" || fail "(3) A no emitió"
grep -q '"replayed": true' "$TMP_DIR/3.b" || fail "(3) B debía recibir el replay"
A_ID=$(res_json "$TMP_DIR/3.a" | grep -o '"id": "[0-9a-f-]*"' | head -1)
B_ID=$(res_json "$TMP_DIR/3.b" | grep -o '"id": "[0-9a-f-]*"' | head -1)
[ -n "$A_ID" ] && [ "$A_ID" = "$B_ID" ] || fail "(3) el replay devolvió otro remito ($A_ID vs $B_ID)"
[ "$(dn_count "$Q4")" = "1" ] || fail "(3) se esperaba un solo remito"
echo "PASS (3): doble clic con la misma clave -> B esperó y devolvió el mismo remito con replayed = true."

# ── (4) anulación abierta vs edición del presupuesto ─────────────────────────
Q5=$(new_quote); send_quote "$Q5"
psql "$DB_URL" -v ON_ERROR_STOP=1 -X -q -t -A >/dev/null <<SQL || fail "(4) no se pudo emitir el remito"
BEGIN;
$CLAIMS
$(dn_sql "${RUN}-4" "$Q5")
COMMIT;
SQL
DN5=$(q "SELECT id FROM public.delivery_notes WHERE source_quote_id = '$Q5';")
race "4" "SELECT 'RES=' || public.rpc_cancel_delivery_note('$DN5'::uuid, 1, 'carrera')::text;" \
  "SELECT 'RES=' || public.rpc_update_quote('$Q5'::uuid, 1, '$CLIENT_ID'::uuid, NULL, current_date + 30, 'editado',
     jsonb_build_array(jsonb_build_object('product_id', '$PRODUCT_ID'::uuid, 'unit_id', NULL, 'quantity', 2,
       'price', 100, 'subtotal', 200, 'description', NULL)))::text;"
grep -q 'RES=' "$TMP_DIR/4.a" || fail "(4) la anulación falló"
grep -q '"revision": 2' "$TMP_DIR/4.b" || fail "(4) la edición debía entrar sobre el presupuesto reabierto"
[ "$(quote_status "$Q5")" = "sent" ] || fail "(4) el presupuesto no quedó sent"
echo "PASS (4): anulación abierta vs edición -> la edición esperó el lock del presupuesto y entró sobre el reabierto."

# ── (5) sin deadlock entre presupuestos distintos con los mismos productos ───
ROUNDS="${ROUNDS:-12}"
new_quote2() {
  psql "$DB_URL" -v ON_ERROR_STOP=1 -X -q -t -A <<SQL | grep -o 'QID=[0-9a-f-]*' | sed 's/QID=//'
BEGIN;
$CLAIMS
WITH q AS (
  SELECT (public.rpc_create_quote('$CLIENT_ID'::uuid, NULL, NULL, NULL,
           jsonb_build_array(
             jsonb_build_object('product_id', '$1'::uuid, 'unit_id', NULL,
               'quantity', 1, 'price', 100, 'subtotal', 100, 'description', NULL),
             jsonb_build_object('product_id', '$2'::uuid, 'unit_id', NULL,
               'quantity', 1, 'price', 100, 'subtotal', 100, 'description', NULL)))->>'id')::uuid AS id)
SELECT 'QID=' || id FROM q;
COMMIT;
SQL
}
DEADLOCKS=0
EMITTED=0
for r in $(seq 1 "$ROUNDS"); do
  QA=$(new_quote2 "$PRODUCT_ID" "$PRODUCT2_ID"); send_quote "$QA"
  QB=$(new_quote2 "$PRODUCT2_ID" "$PRODUCT_ID"); send_quote "$QB"
  [ -n "$QA" ] && [ -n "$QB" ] || fail "(5) no se crearon los presupuestos de la ronda $r"
  PGAPPNAME="${RUN}-gate" psql "$DB_URL" -X -q -t -A >/dev/null 2>&1 <<SQL &
SELECT pg_advisory_lock($ADVISORY_KEY);
SELECT pg_sleep(120);
SQL
  GATE_PID=$!
  wait_for "EXISTS (SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND objid = $ADVISORY_KEY AND granted)" "el portero de (5) ronda $r"
  for side in a b; do
    if [ "$side" = "a" ]; then QX="$QA"; else QX="$QB"; fi
    PGAPPNAME="${RUN}-5$side" psql "$DB_URL" -X -q -t -A > "$TMP_DIR/5.$r.$side" 2>&1 <<SQL &
SET statement_timeout = '60s';
BEGIN;
$CLAIMS
SELECT pg_advisory_xact_lock_shared($ADVISORY_KEY);
$(dn_sql "${RUN}-5-$r-$side" "$QX")
COMMIT;
SQL
    eval "PID_$side=$!"
  done
  wait_for "(SELECT count(*) FROM pg_stat_activity WHERE application_name IN ('${RUN}-5a', '${RUN}-5b') AND wait_event = 'advisory') = 2" "que las dos sesiones de (5) esperen la barrera (ronda $r)"
  q "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = '${RUN}-gate';" >/dev/null
  wait "$GATE_PID" 2>/dev/null
  GATE_PID=""
  wait "$PID_a" 2>/dev/null
  wait "$PID_b" 2>/dev/null
  for side in a b; do
    if grep -q '40P01\|deadlock detected' "$TMP_DIR/5.$r.$side"; then
      DEADLOCKS=$((DEADLOCKS + 1))
    elif grep -q '"replayed": false' "$TMP_DIR/5.$r.$side"; then
      EMITTED=$((EMITTED + 1))
    else
      fail "(5) ronda $r lado $side: resultado inesperado: $(tr '\n' ' ' < "$TMP_DIR/5.$r.$side" | cut -c1-200)"
    fi
  done
done
[ "$DEADLOCKS" = "0" ] || fail "(5) $DEADLOCKS conversiones terminaron en deadlock sobre $ROUNDS rondas"
[ "$EMITTED" = "$((ROUNDS * 2))" ] || fail "(5) se esperaban $((ROUNDS * 2)) remitos y hubo $EMITTED"
echo "PASS (5): $ROUNDS rondas de dos conversiones simultáneas con los mismos dos productos -> $EMITTED remitos, ningún deadlock."

cleanup
LEFT=$(q "SELECT count(*) FROM auth.users WHERE id = '$USER_ID';")
[ "$LEFT" = "0" ] || { echo "GATE PRESUPUESTO-A-REMITO-RACE FAILED: quedó el usuario del fixture" >&2; exit 1; }
echo "GATE PRESUPUESTO-A-REMITO-RACE PASSED: 5 carreras con bloqueo real verificado + el caso de deadlock (5) (residuo cero)."
