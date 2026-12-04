#!/usr/bin/env python3
"""Exercise cron recovery with fake ADB/HTTP; never contacts a real phone."""
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name('timelapse-cron.sh')
SETUP = r'''
source "$1"
ESTADO="$2/state"
BACKUP="$2/photos"
TMP="$2/tmp"
mkdir -p "$ESTADO" "$BACKUP" "$TMP"
REMOTECAM_ADB_SERIAL=10.0.1.23:45678
sleep() { :; }
timeout() { shift 3; "$@"; }
adb() {
    printf '%s\n' "$*" >> "$ESTADO/adb-calls"
    case " $* " in
        *' get-state '*) echo "${ADB_STATE:-device}" ;;
        *' force-stop '*) if [[ "${ADB_STOP_FAIL:-0}" == 1 ]]; then return 124; fi; touch "$ESTADO/restarted" ;;
    esac
}
curl() {
    local out='' url=''
    while (( $# )); do
        if [[ "$1" == http://* ]]; then url="$1"; fi
        if [[ "$1" == -o ]]; then out="$2"; shift; fi
        shift
    done
    if [[ "$url" == */health ]]; then
        if [[ "${HEALTH_TRANSPORT_FAIL:-0}" == 1 && ! -f "$ESTADO/restarted" ]]; then
            printf 000
            echo 'Connection timed out' >&2
            return 28
        fi
        if [[ "${HEALTH_ALWAYS_BAD:-0}" == 1 ||
              ( "${HEALTH_FAIL_FIRST:-0}" == 1 && ! -f "$ESTADO/restarted" ) ]]; then
            echo '{"ready":false,"busy":true}' > "$out"
        else
            echo '{"ready":true,"busy":false,"status":"ready"}' > "$out"
        fi
        printf 200
    elif [[ "$url" == */photo.jpg ]]; then
        if [[ -f "$ESTADO/restarted" ]]; then echo JPEG > "$out"; printf 200
        else echo '{"error":"timeout"}' > "$out"; printf '%s' "${CAPTURE_HTTP:-504}"; fi
    fi
}
jpeginfo() { [[ "$(cat "$2")" == JPEG ]]; }
'''


class RecoveryTests(unittest.TestCase):
    def run_case(self, body):
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run(
                ['bash', '-c', SETUP + '\n' + body, 'test', str(SCRIPT), directory],
                text=True, capture_output=True, timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            return result.stdout

    def test_healthy_phone_is_not_restarted(self):
        self.run_case('verificar_conexao\n[[ ! -f "$ESTADO/adb-calls" ]]')

    def test_health_failure_restarts_and_waits_for_ready(self):
        output = self.run_case(r'''
HEALTH_FAIL_FIRST=1
verificar_conexao
[[ "$(grep -c force-stop "$ESTADO/adb-calls")" == 1 ]]
grep -q 'am start -W -n net.elbriga.remotecam/.MainActivity' "$ESTADO/adb-calls"
[[ -f "$ESTADO/diagnosticos-adb/logcat.txt" ]]
[[ "$(head -n 1 "$ESTADO/adb-calls")" == 'connect 10.0.1.23:45678' ]]
! reiniciar_app_adb segunda_tentativa
''')
        self.assertIn('ADB_RECUPERACAO_OK', output)

    def test_failed_recovery_has_no_restart_loop(self):
        self.run_case(r'''
HEALTH_ALWAYS_BAD=1
! verificar_conexao
! reiniciar_app_adb novamente
[[ "$(grep -c force-stop "$ESTADO/adb-calls")" == 1 ]]
''')

    def test_cooldown_survives_next_execution(self):
        self.run_case(r'''
reiniciar_app_adb teste
ADB_RECUPERACAO_USADA=0
! reiniciar_app_adb proximo_cron
[[ "$(grep -c force-stop "$ESTADO/adb-calls")" == 1 ]]
''')

    def test_disconnected_adb_does_not_stop_phone(self):
        self.run_case(r'''
ADB_STATE=unauthorized
! reiniciar_app_adb teste
! grep -q force-stop "$ESTADO/adb-calls"
[[ ! -f "$ESTADO/adb-ultimo-reinicio" ]]
''')

    def test_capture_retries_after_restart_and_keeps_error_response(self):
        self.run_case(r'''
capturar_foto TL slot_teste
[[ "$(find "$BACKUP" -name '*_TL_remotecam.jpg' | wc -l)" == 1 ]]
[[ "$(find "$BACKUP" -name '*.antes-adb' | wc -l)" == 1 ]]
[[ "$(grep -c force-stop "$ESTADO/adb-calls")" == 1 ]]
''')

    def test_http_timeout_recovers(self):
        output = self.run_case('HEALTH_TRANSPORT_FAIL=1\nverificar_conexao')
        self.assertIn('http=000 curl_rc=28', output)
        self.assertIn('ADB_RECUPERACAO_OK', output)

    def test_invalid_jpeg_also_recovers(self):
        self.run_case('CAPTURE_HTTP=200\ncapturar_foto TL slot_teste\n[[ -f "$ESTADO/restarted" ]]')

    def test_stop_timeout_does_not_start_or_repeat(self):
        self.run_case(r'''
ADB_STOP_FAIL=1
! reiniciar_app_adb teste
! grep -q 'am start' "$ESTADO/adb-calls"
[[ -f "$ESTADO/adb-ultimo-reinicio" ]]
ADB_RECUPERACAO_USADA=0
! reiniciar_app_adb novamente
[[ "$(grep -c force-stop "$ESTADO/adb-calls")" == 1 ]]
''')

    def test_recovery_can_be_disabled(self):
        self.run_case(r'''
REMOTECAM_ADB_RECUPERAR=0
! reiniciar_app_adb teste
[[ ! -f "$ESTADO/adb-calls" ]]
''')


if __name__ == '__main__':
    unittest.main()
