#!/usr/bin/env bash
# Read-only UPS status report for dflake-nettop. Exit 1 if anything looks
# wrong, so it can be run from cron or by hand.
#
#   ups-check            # on dflake-nettop
#   UPS_NAME=br1000ms ups-check
set -uo pipefail

UPS="${UPS_NAME:-br1000ms}"
EXPORTER="${EXPORTER:-http://127.0.0.1:9199/ups_metrics?ups=$UPS}"
problems=0

get() { upsc "$UPS" "$1" 2>/dev/null | tr -d '\r' || true; }

problem() { printf 'PROBLEM: %s\n' "$*"; problems=$((problems + 1)); }

if ! upsc "$UPS" >/dev/null 2>&1; then
  problem "upsd is not answering for '$UPS' (is nut-server running?)"
  printf '\nservices: nut-server=%s nut-monitor=%s\n' \
    "$(systemctl is-active nut-server 2>/dev/null)" \
    "$(systemctl is-active nut-monitor 2>/dev/null)"
  exit 1
fi

status="$(get ups.status)"
charge="$(get battery.charge)"
charge_low="$(get battery.charge.low)"
runtime="$(get battery.runtime)"
runtime_low="$(get battery.runtime.low)"
load="$(get ups.load)"
nominal_w="$(get ups.realpower.nominal)"
input_v="$(get input.voltage)"
battery_v="$(get battery.voltage)"
battery_nominal_v="$(get battery.voltage.nominal)"
battery_date="$(get battery.mfr.date)"
test_result="$(get ups.test.result)"
beeper="$(get ups.beeper.status)"
serial="$(get ups.serial)"
firmware="$(get ups.firmware)"

watts=""
if [ -n "$load" ] && [ -n "$nominal_w" ]; then
  watts="$(awk -v l="$load" -v w="$nominal_w" 'BEGIN { printf "%.0f", l * w / 100 }')"
fi

printf 'UPS status report — %s (%s, firmware %s)\n\n' "$UPS" "${serial:-no serial}" "${firmware:-?}"
printf '  status          %s\n' "${status:-?}"
printf '  battery charge  %s%% (low at %s%%)\n' "${charge:-?}" "${charge_low:-?}"
printf '  runtime         %ss (low at %ss)\n' "${runtime:-?}" "${runtime_low:-?}"
printf '  load            %s%% of %s W nominal' "${load:-?}" "${nominal_w:-?}"
[ -n "$watts" ] && printf '  (~%s W)' "$watts"
printf '\n'
printf '  input voltage   %s V\n' "${input_v:-?}"
printf '  battery voltage %s V (nominal %s V)\n' "${battery_v:-?}" "${battery_nominal_v:-?}"
printf '  battery date    %s\n' "${battery_date:-?}"
printf '  last self-test  %s\n' "${test_result:-?}"
printf '  beeper          %s\n' "${beeper:-?}"
printf '\nservices\n'
printf '  nut-server      %s\n' "$(systemctl is-active nut-server 2>/dev/null)"
printf '  nut-monitor     %s\n' "$(systemctl is-active nut-monitor 2>/dev/null)"
printf '  nut-driver      %s\n' "$(systemctl is-active "nut-driver@$UPS" 2>/dev/null)"
printf '  exporter        '
if curl -fsS --max-time 5 "$EXPORTER" >/dev/null 2>&1; then
  printf 'responding on %s\n' "$EXPORTER"
else
  printf 'NOT responding on %s\n' "$EXPORTER"
  problems=$((problems + 1))
fi

printf '\nchecks\n'
if printf '%s' "$status" | grep -qw OB; then
  problem "running on battery"
fi
if printf '%s' "$status" | grep -qw LB; then
  problem "low battery"
fi
if printf '%s' "$status" | grep -qw RB; then
  problem "the UPS reports that the battery needs replacing"
fi
if printf '%s' "$status" | grep -qw OVER; then
  problem "the UPS reports an overload"
fi
if [ -n "$charge" ] && [ "$charge" -lt 50 ] 2>/dev/null; then
  problem "battery charge is ${charge}% (below 50%)"
fi
if [ -n "$runtime" ] && [ "$runtime" -lt 900 ] 2>/dev/null; then
  problem "estimated runtime is ${runtime}s (below 900s)"
fi
if [ -n "$load" ] && [ "$load" -gt 80 ] 2>/dev/null; then
  problem "load is ${load}% (above 80%)"
fi
if [ -n "$input_v" ] && { [ "$input_v" -lt 100 ] || [ "$input_v" -gt 135 ]; } 2>/dev/null; then
  problem "input voltage is ${input_v} V (outside 100-135 V)"
fi
for unit in nut-server nut-monitor "nut-driver@$UPS"; do
  if [ "$(systemctl is-active "$unit" 2>/dev/null)" != "active" ]; then
    problem "$unit is not active"
  fi
done

if [ "$problems" -eq 0 ]; then
  printf '  all checks passed\n'
  exit 0
fi
printf '\n%d problem(s)\n' "$problems"
exit 1
